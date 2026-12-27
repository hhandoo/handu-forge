//! Running Python helper commands: with a time limit, a way to stop them,
//! and their output line by line. A command runs in a process group of its
//! own, so that stopping it also stops what it started.

use std::collections::VecDeque;
use std::io::Read;
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::thread;
use std::time::{Duration, Instant};

use crate::error::{KernelError, KernelResult};

/// Asks a long operation to stop. Clones share one state.
#[derive(Debug, Clone, Default)]
pub struct CancelToken(Arc<AtomicBool>);

impl CancelToken {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn cancel(&self) {
        self.0.store(true, Ordering::SeqCst);
    }

    pub fn is_cancelled(&self) -> bool {
        self.0.load(Ordering::SeqCst)
    }
}

pub struct Output {
    pub status: Option<i32>,
    pub stdout: String,
    pub stderr: String,
}

impl Output {
    pub fn success(&self) -> bool {
        self.status == Some(0)
    }

    /// The last lines of stderr (or stdout), for an error message.
    pub fn tail(&self) -> String {
        let text = if self.stderr.trim().is_empty() {
            &self.stdout
        } else {
            &self.stderr
        };
        let lines: Vec<&str> = text.trim_end().lines().collect();
        let start = lines.len().saturating_sub(12);
        lines[start..].join("\n")
    }
}

/// One line a running command printed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Line {
    Out(String),
    Err(String),
}

/// Longer lines are cut.
const MAX_LINE: usize = 4 * 1024;
/// The last lines of each stream that [`run_streaming`] keeps.
const MAX_LINES: usize = 2000;
/// How often a running command is looked at.
const TICK: Duration = Duration::from_millis(20);
/// How often `keep_going` is asked.
const ASK: Duration = Duration::from_millis(200);
/// How long a command may take to end after it was asked to.
#[cfg(unix)]
const GRACE: Duration = Duration::from_secs(5);
/// How long the output is read after the command has ended: something it
/// started may still hold the pipes.
const DRAIN: Duration = Duration::from_secs(2);

#[derive(Debug, Clone, Copy)]
enum Pipe {
    Out,
    Err,
}

/// Run `cmd` to completion, stopping it after `timeout`.
pub fn run(cmd: Command, timeout: Duration, what: &str) -> KernelResult<Output> {
    run_cancellable(cmd, timeout, what, &CancelToken::new())
}

/// [`run`], also stopped by `cancel`.
pub(crate) fn run_cancellable(
    cmd: Command,
    timeout: Duration,
    what: &str,
    cancel: &CancelToken,
) -> KernelResult<Output> {
    let (mut out, mut err) = (Vec::new(), Vec::new());
    let status = drive(
        cmd,
        Stdio::null(),
        timeout,
        what,
        cancel,
        &|| Ok(()),
        &mut |pipe, bytes| match pipe {
            Pipe::Out => out.extend_from_slice(bytes),
            Pipe::Err => err.extend_from_slice(bytes),
        },
    )?;
    Ok(Output {
        status,
        stdout: String::from_utf8_lossy(&out).into_owned(),
        stderr: String::from_utf8_lossy(&err).into_owned(),
    })
}

/// Run `cmd` and hand over each line it prints. It is stopped, with
/// everything it started, after `timeout`, when `cancel` is set, or when
/// `keep_going` says why it may not go on. `stdin` is what the command gets
/// as its input. Of the output the last lines are returned.
pub(crate) fn run_streaming(
    cmd: Command,
    stdin: Stdio,
    timeout: Duration,
    what: &str,
    cancel: &CancelToken,
    keep_going: &dyn Fn() -> Result<(), String>,
    on_line: &mut dyn FnMut(Line),
) -> KernelResult<Output> {
    let (mut out, mut err) = (Lines::default(), Lines::default());
    let status = drive(
        cmd,
        stdin,
        timeout,
        what,
        cancel,
        keep_going,
        &mut |pipe, bytes| match pipe {
            Pipe::Out => out.push(bytes, &mut |l| on_line(Line::Out(l))),
            Pipe::Err => err.push(bytes, &mut |l| on_line(Line::Err(l))),
        },
    )?;
    Ok(Output {
        status,
        stdout: out.finish(&mut |l| on_line(Line::Out(l))),
        stderr: err.finish(&mut |l| on_line(Line::Err(l))),
    })
}

/// Splits a stream into lines and keeps the last ones.
#[derive(Default)]
struct Lines {
    open: Vec<u8>,
    kept: VecDeque<String>,
}

impl Lines {
    fn push(&mut self, bytes: &[u8], on_line: &mut dyn FnMut(String)) {
        for part in bytes.split_inclusive(|b| *b == b'\n') {
            let (text, ends) = match part.strip_suffix(b"\n") {
                Some(t) => (t, true),
                None => (part, false),
            };
            let room = MAX_LINE.saturating_sub(self.open.len());
            self.open.extend_from_slice(&text[..text.len().min(room)]);
            if ends {
                self.close(on_line);
            }
        }
    }

    fn close(&mut self, on_line: &mut dyn FnMut(String)) {
        let line = String::from_utf8_lossy(&self.open)
            .trim_end_matches('\r')
            .to_string();
        self.open.clear();
        if self.kept.len() == MAX_LINES {
            self.kept.pop_front();
        }
        self.kept.push_back(line.clone());
        on_line(line);
    }

    fn finish(mut self, on_line: &mut dyn FnMut(String)) -> String {
        if !self.open.is_empty() {
            self.close(on_line);
        }
        let mut text = String::new();
        for line in &self.kept {
            text.push_str(line);
            text.push('\n');
        }
        text
    }
}

fn read_pipe(mut from: impl Read, pipe: Pipe, to: &mpsc::SyncSender<(Pipe, Vec<u8>)>) {
    let mut buf = vec![0u8; 16 * 1024];
    loop {
        match from.read(&mut buf) {
            Ok(0) => return,
            Ok(n) => {
                // Nobody listens any more: the command was given up.
                if to.send((pipe, buf[..n].to_vec())).is_err() {
                    return;
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            // What was read stays; the exit status reports a failure.
            Err(_) => return,
        }
    }
}

/// Returns the exit code (`None`: ended by a signal).
fn drive(
    mut cmd: Command,
    stdin: Stdio,
    timeout: Duration,
    what: &str,
    cancel: &CancelToken,
    keep_going: &dyn Fn() -> Result<(), String>,
    sink: &mut dyn FnMut(Pipe, &[u8]),
) -> KernelResult<Option<i32>> {
    if cancel.is_cancelled() {
        return Err(KernelError::Cancelled);
    }
    cmd.stdin(stdin)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    on_its_own(&mut cmd);
    let mut child = cmd
        .spawn()
        .map_err(|e| KernelError::Python(format!("could not run {what}: {e}")))?;
    // Bounded: a command that prints faster than its lines are handled
    // waits, instead of filling the memory.
    let (tx, rx) = mpsc::sync_channel(64);
    if let Some(out) = child.stdout.take() {
        let tx = tx.clone();
        thread::spawn(move || read_pipe(out, Pipe::Out, &tx));
    }
    if let Some(err) = child.stderr.take() {
        thread::spawn(move || read_pipe(err, Pipe::Err, &tx));
    } else {
        drop(tx);
    }

    let deadline = Instant::now() + timeout;
    let mut asked = Instant::now();
    let mut ended: Option<(Option<i32>, Instant)> = None;
    loop {
        let open = match rx.recv_timeout(TICK) {
            Ok((pipe, bytes)) => {
                sink(pipe, &bytes);
                true
            }
            Err(RecvTimeoutError::Timeout) => true,
            Err(RecvTimeoutError::Disconnected) => {
                if ended.is_none() {
                    thread::sleep(TICK);
                }
                false
            }
        };
        if let Some((status, at)) = ended {
            if !open || at.elapsed() >= DRAIN {
                return Ok(status);
            }
            continue;
        }
        match child.try_wait() {
            Ok(Some(st)) => {
                ended = Some((st.code(), Instant::now()));
                continue;
            }
            Ok(None) => {}
            Err(e) => {
                stop(&mut child);
                return Err(KernelError::Python(format!("{what}: {e}")));
            }
        }
        if cancel.is_cancelled() {
            stop(&mut child);
            return Err(KernelError::Cancelled);
        }
        if Instant::now() >= deadline {
            stop(&mut child);
            return Err(KernelError::Timeout(format!(
                "after {} s running {what}",
                timeout.as_secs()
            )));
        }
        if asked.elapsed() >= ASK {
            asked = Instant::now();
            if let Err(why) = keep_going() {
                stop(&mut child);
                return Err(KernelError::Python(format!("{what} was stopped: {why}")));
            }
        }
    }
}

#[cfg(unix)]
fn on_its_own(cmd: &mut Command) {
    use std::os::unix::process::CommandExt;
    cmd.process_group(0);
}

#[cfg(windows)]
pub(crate) const CREATE_NO_WINDOW: u32 = 0x0800_0000;

#[cfg(windows)]
fn on_its_own(cmd: &mut Command) {
    use std::os::windows::process::CommandExt;
    cmd.creation_flags(CREATE_NO_WINDOW);
}

/// End the command and everything it started: asked first, then forced.
#[cfg(unix)]
fn stop(child: &mut Child) {
    use rustix::process::{Pid, Signal, kill_process_group, test_kill_process_group};
    let Some(group) = Pid::from_raw(child.id().cast_signed()) else {
        return;
    };
    // The group keeps its number for as long as any process is in it, so it
    // is never someone else's. Errors here mean that it is gone already.
    let _ = kill_process_group(group, Signal::TERM);
    let forced = Instant::now() + GRACE;
    while Instant::now() < forced {
        let ended = !matches!(child.try_wait(), Ok(None));
        if ended && test_kill_process_group(group).is_err() {
            return;
        }
        thread::sleep(TICK);
    }
    let _ = kill_process_group(group, Signal::KILL);
    let _ = child.wait();
}

#[cfg(windows)]
fn stop(child: &mut Child) {
    let system = std::env::var_os("SystemRoot").unwrap_or_else(|| r"C:\Windows".into());
    let mut kill = Command::new(std::path::Path::new(&system).join(r"System32\taskkill.exe"));
    kill.args(["/T", "/F", "/PID", &child.id().to_string()])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    on_its_own(&mut kill);
    // Whether or not taskkill worked, the command itself is ended.
    let _ = kill.status();
    let _ = child.kill();
    let _ = child.wait();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn long_lines_are_cut_and_the_last_ones_are_kept() {
        let mut lines = Lines::default();
        let mut seen = Vec::new();
        lines.push(b"one\r\ntw", &mut |l| seen.push(l));
        lines.push(b"o\n", &mut |l| seen.push(l));
        lines.push(&vec![b'x'; MAX_LINE + 10], &mut |l| seen.push(l));
        lines.push(b"yy\n", &mut |l| seen.push(l));
        for _ in 0..MAX_LINES - 2 {
            lines.push(b"z\n", &mut |_| {});
        }
        lines.push(b"last", &mut |l| seen.push(l));
        assert_eq!(&seen[..2], ["one", "two"]);
        assert_eq!(seen[2].len(), MAX_LINE);
        let text = lines.finish(&mut |l| seen.push(l));
        assert_eq!(seen.last().map(String::as_str), Some("last"));
        assert_eq!(text.lines().count(), MAX_LINES);
        assert!(!text.contains("two") && text.ends_with("z\nlast\n"));
    }

    #[cfg(unix)]
    mod unix {
        use super::super::*;

        fn sh(script: &str) -> Command {
            let mut c = Command::new("/bin/sh");
            c.args(["-c", script]);
            c
        }

        fn is_running(pid: &str) -> bool {
            let pid = pid.trim().parse().expect("a process id");
            let pid = rustix::process::Pid::from_raw(pid).expect("a process id");
            rustix::process::test_kill_process(pid).is_ok()
        }

        fn gone_soon(pid: &str) -> bool {
            for _ in 0..100 {
                if !is_running(pid) {
                    return true;
                }
                thread::sleep(TICK);
            }
            false
        }

        /// A helper pip started goes on when only pip itself is ended.
        #[test]
        fn cancel_kills_grandchildren() {
            let dir = tempfile::tempdir().expect("tempdir");
            let file = dir.path().join("pid");
            // The grandchild does not listen to a polite request.
            let script = format!(
                "/bin/sh -c 'trap \"\" TERM; echo $$ > {0}.part; mv {0}.part {0}; \
                 while :; do sleep 0.1; done' & wait",
                file.display()
            );
            let cancel = CancelToken::new();
            let (token, seen) = (cancel.clone(), file.clone());
            let watcher = thread::spawn(move || {
                while !seen.is_file() {
                    thread::sleep(TICK);
                }
                token.cancel();
            });
            let started = Instant::now();
            let e = run_cancellable(sh(&script), Duration::from_secs(60), "it", &cancel)
                .err()
                .expect("cancelled");
            watcher.join().expect("watcher");
            assert!(matches!(e, KernelError::Cancelled), "{e:?}");
            assert!(started.elapsed() < Duration::from_secs(30));
            let pid = std::fs::read_to_string(&file).expect("pid");
            assert!(gone_soon(&pid), "the grandchild still runs");
        }

        #[test]
        fn a_timeout_ends_the_whole_group() {
            let dir = tempfile::tempdir().expect("tempdir");
            let file = dir.path().join("pid");
            let script = format!("sleep 60 & echo $! > {}; wait", file.display());
            let e = run(sh(&script), Duration::from_secs(1), "it")
                .err()
                .expect("timeout");
            assert!(matches!(e, KernelError::Timeout(_)), "{e:?}");
            assert!(gone_soon(&std::fs::read_to_string(&file).expect("pid")));
        }

        /// A process left behind holds the pipes; the answer comes anyway.
        #[test]
        fn a_stray_process_does_not_hold_up_the_answer() {
            let started = Instant::now();
            let out = run(
                sh("sleep 20 & echo $!; echo done"),
                Duration::from_secs(60),
                "it",
            )
            .expect("run");
            assert!(started.elapsed() < Duration::from_secs(10));
            assert!(out.success() && out.stdout.ends_with("done\n"));
            let pid = out
                .stdout
                .lines()
                .next()
                .expect("pid")
                .parse()
                .expect("pid");
            let pid = rustix::process::Pid::from_raw(pid).expect("pid");
            let _ = rustix::process::kill_process(pid, rustix::process::Signal::KILL);
        }

        #[test]
        fn lines_arrive_as_they_are_printed_and_a_refusal_stops_the_command() {
            let mut seen = Vec::new();
            let out = run_streaming(
                sh("echo a; echo b >&2; printf c; exit 3"),
                Stdio::null(),
                Duration::from_secs(30),
                "it",
                &CancelToken::new(),
                &|| Ok(()),
                &mut |l| seen.push(l),
            )
            .expect("run");
            assert_eq!((out.status, out.stdout.as_str()), (Some(3), "a\nc\n"));
            assert!(seen.contains(&Line::Err("b".into())));
            assert_eq!(seen.last(), Some(&Line::Out("c".into())));
            let e = run_streaming(
                sh("sleep 60"),
                Stdio::null(),
                Duration::from_secs(60),
                "it",
                &CancelToken::new(),
                &|| Err("offline mode is enabled".into()),
                &mut |_| {},
            )
            .err()
            .expect("stopped");
            assert_eq!(e.to_string(), "it was stopped: offline mode is enabled");
        }

        /// Megabytes in one line, as a long package list is.
        #[test]
        fn a_whole_answer_is_kept() {
            let out = run(
                sh("head -c 3000000 /dev/zero | tr '\\0' x"),
                Duration::from_secs(30),
                "it",
            )
            .expect("run");
            assert_eq!(out.stdout.len(), 3_000_000);
        }
    }
}
