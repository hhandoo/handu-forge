//! Everything here happens in made-up folders. Data is written by the
//! app's own stores in a process that is then killed, so that as much as
//! possible is only in the write-ahead logs, as after a crash.
//!
//! The same moves are tested on Linux, Windows and macOS. What is `cfg` for
//! one of them says why.

mod damage;
mod fixture;
mod kills;
mod python;
mod relocation;
mod runtime;
/// Its socket and `systemctl` are not on Windows.
#[cfg(unix)]
mod systemd;
/// Files that other programs have open, and paths, as only Windows has them.
#[cfg(windows)]
mod windows;

use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Read};
use std::path::{MAIN_SEPARATOR_STR, Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::AtomicBool;
use std::time::Duration;

use hds_core::AppPaths;
#[cfg(windows)]
use hds_core::paths::LEGACY_ORGANISATION;
use hds_core::paths::{LEGACY_DATA_FOLDER_NAME, LegacyInstall, LegacyKind, Resolved, choose};
use hds_service::UnitState;
use parking::Mutex;
use sha2::{Digest, Sha256};

use crate::fail::KILL_AT;
use crate::files::plain;
use crate::mover::{self, Limits};
use crate::{Plan, Receipt, Result, Running, RuntimeControl};

/// The standard mutex without its poisoning.
mod parking {
    pub(super) struct Mutex<T>(std::sync::Mutex<T>);

    impl<T> Mutex<T> {
        pub(super) fn new(value: T) -> Self {
            Self(std::sync::Mutex::new(value))
        }

        pub(super) fn lock(&self) -> std::sync::MutexGuard<'_, T> {
            self.0.lock().unwrap_or_else(|e| e.into_inner())
        }
    }
}

/// The one approval key of all tests: a process has only one.
const KEY: [u8; 32] = *b"an approval key for these tests!";

const _: () = assert!(KEY.len() == 32);

/// A made-up user.
struct World {
    dir: tempfile::TempDir,
    home: PathBuf,
}

impl World {
    fn empty() -> Self {
        // The usual place on macOS is too long for the path of a socket.
        let dir = match cfg!(target_os = "macos") {
            true => tempfile::tempdir_in("/tmp"),
            false => tempfile::tempdir(),
        }
        .expect("tmp");
        // As the system names it: without the `\\?\` of Windows.
        let home = plain(&dir.path().canonicalize().expect("real")).join("home");
        std::fs::create_dir(&home).expect("home");
        Self { dir, home }
    }

    /// With the data of an earlier version, whose process was killed.
    fn new() -> Self {
        let world = Self::empty();
        let mut child = world.child("fixture");
        let out = child.output().expect("run");
        assert!(
            String::from_utf8_lossy(&out.stdout).contains("fixture is ready"),
            "{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        world
    }

    fn old(&self) -> PathBuf {
        self.paths().0.data_dir
    }

    fn paths(&self) -> (AppPaths, AppPaths) {
        paths(&self.home)
    }

    fn to(&self) -> AppPaths {
        self.paths().1
    }

    fn resolved(&self) -> Resolved {
        resolved(&self.home)
    }

    /// This test program again, as another process of the app.
    fn child(&self, role: &str) -> Command {
        let mut c = Command::new(std::env::current_exe().expect("exe"));
        c.args(["--exact", "tests::another_process", "--nocapture"])
            .env(ROLE, role)
            .env("HOME", &self.home)
            .env("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent/bus")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        c
    }

    /// Start a process that does `role` until it is killed.
    fn holder(&self, role: &str) -> Holder {
        self.holder_with(role, |_| {})
    }

    fn holder_with(&self, role: &str, more: impl FnOnce(&mut Command)) -> Holder {
        let mut child = self.child(role);
        more(&mut child);
        let mut child = child.spawn().expect("spawn");
        let out = child.stdout.take().expect("stdout");
        let ready = BufReader::new(out)
            .lines()
            .map_while(std::result::Result::ok)
            .any(|l| l.contains("is ready"));
        if !ready {
            let mut why = String::new();
            let _ = child
                .stderr
                .take()
                .expect("stderr")
                .read_to_string(&mut why);
            panic!("{role} did not start: {why}");
        }
        Holder(child)
    }

    fn plan_with(&self, host: &dyn RuntimeControl, limits: &Limits) -> Plan {
        let r = self.resolved();
        mover::plan(
            r.pending.expect("data to move"),
            r.target,
            host,
            &AtomicBool::new(false),
            limits,
        )
        .expect("plan")
    }

    fn plan(&self, host: &dyn RuntimeControl) -> Plan {
        self.plan_with(host, &limits())
    }

    fn run_with(&self, host: &dyn RuntimeControl, limits: &Limits) -> Result<Receipt> {
        mover::run(
            self.plan_with(host, limits),
            host,
            &AtomicBool::new(false),
            &mut |_| {},
            limits,
        )
    }

    fn run(&self) -> Result<Receipt> {
        self.run_with(&Host::none(), &limits())
    }

    /// Staging folders that are there.
    fn staging(&self) -> Vec<PathBuf> {
        let to = self.to();
        [to.data_dir.parent().expect("parent"), &to.projects_dir]
            .into_iter()
            .filter_map(|d| std::fs::read_dir(d).ok())
            .flatten()
            .flatten()
            .filter(|e| {
                e.file_name()
                    .to_string_lossy()
                    .starts_with(crate::copy::STAGING)
            })
            .map(|e| e.path())
            .collect()
    }

    /// The copy of a file of the data, before the switch.
    fn staged(&self, rel: &str) -> PathBuf {
        let mut dirs = self.staging().into_iter();
        let dir = dirs.find(|d| d.join(crate::copy::JOURNAL).is_file());
        dir.expect("staging").join(rel)
    }
}

struct Holder(Child);

impl Holder {
    /// The process, where the system says which one has a file open.
    /// Windows only says that one has.
    fn pid(&self) -> Option<u32> {
        cfg!(unix).then(|| self.0.id())
    }
}

impl Drop for Holder {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn limits() -> Limits {
    Limits {
        poll: Duration::from_millis(5),
        stop: Duration::from_millis(300),
        ..Limits::default()
    }
}

/// The old name of the folders, as Linux has it.
#[cfg(unix)]
fn old_name() -> String {
    LEGACY_DATA_FOLDER_NAME.to_lowercase().replace(' ', "")
}

/// The part of the old folder's path that the new one does not have.
#[cfg(windows)]
fn old_name() -> String {
    Path::new(LEGACY_ORGANISATION)
        .join(LEGACY_DATA_FOLDER_NAME)
        .display()
        .to_string()
}

/// `rel` below `base`, as the system writes it.
fn at(base: &Path, rel: &str) -> String {
    let rel = rel.replace('/', MAIN_SEPARATOR_STR);
    base.join(rel).display().to_string()
}

/// A path in a text, with `/`.
fn slashes(text: &str) -> String {
    text.replace(MAIN_SEPARATOR_STR, "/")
}

/// The address of a file or folder.
fn file_url(path: &str) -> String {
    match cfg!(windows) {
        true => format!("file:///{}", slashes(path)),
        false => format!("file://{path}"),
    }
}

/// Make the link `from` to `to`, which can be relative and is written with
/// `/`.
fn link(to: impl AsRef<Path>, from: impl AsRef<Path>) {
    let (to, from) = (to.as_ref(), from.as_ref());
    #[cfg(unix)]
    std::os::unix::fs::symlink(to, from).expect("link");
    #[cfg(windows)]
    {
        use std::os::windows::fs::{symlink_dir, symlink_file};
        // Windows follows no relative link that is written with `/`.
        let to = to.components().collect::<PathBuf>();
        let folder = from.parent().expect("parent").join(&to).is_dir();
        let made = match folder {
            true => symlink_dir(&to, from),
            false => symlink_file(&to, from),
        };
        made.expect("link");
    }
}

/// Whether links can be made here. Windows wants a privilege for them, or
/// its developer mode.
fn links_allowed() -> bool {
    #[cfg(unix)]
    return true;
    #[cfg(windows)]
    {
        let dir = tempfile::tempdir().expect("tmp");
        std::os::windows::fs::symlink_file("nowhere", dir.path().join("link")).is_ok()
    }
}

/// [`links_allowed`] for a test of nothing but links, which says that it
/// was skipped.
fn can_test_links(test: &str) -> bool {
    let can = links_allowed();
    if !can {
        eprintln!("skipped: {test}: Windows does not let this user make links");
    }
    can
}

/// The folders of 0.1 and of now, as on Windows.
#[cfg(windows)]
fn paths(home: &Path) -> (AppPaths, AppPaths) {
    let (roaming, local) = (
        home.join("AppData").join("Roaming"),
        home.join("AppData").join("Local"),
    );
    let name = Path::new(LEGACY_ORGANISATION).join(LEGACY_DATA_FOLDER_NAME);
    let (old, root) = (roaming.join(&name).join("data"), local.join("handuFORGE"));
    let old = AppPaths {
        config_dir: root.join("config"),
        state_dir: old.clone(),
        log_dir: local.join(&name).join("data").join("logs"),
        cache_dir: local.join(&name).join("cache"),
        projects_dir: old.join("projects"),
        data_dir: old,
    };
    let new = AppPaths {
        config_dir: root.join("config"),
        data_dir: root.join("data"),
        state_dir: root.join("state"),
        log_dir: root.join("logs"),
        cache_dir: root.join("cache"),
        projects_dir: home.join("handuFORGE"),
    };
    (old, new)
}

/// The folders of 0.1 and of now, as on Linux. Also on macOS, whose own
/// ones are too long for a socket in a temporary folder.
#[cfg(unix)]
fn paths(home: &Path) -> (AppPaths, AppPaths) {
    let data = home.join(".local/share");
    let state = home.join(".local/state/handuforge");
    let config_dir = home.join(".config/handuforge");
    let old = data.join(old_name());
    let old = AppPaths {
        config_dir: config_dir.clone(),
        state_dir: old.clone(),
        log_dir: old.join("logs"),
        cache_dir: home.join(".cache").join(old_name()),
        projects_dir: old.join("projects"),
        data_dir: old,
    };
    let new = AppPaths {
        config_dir,
        data_dir: data.join("handuforge"),
        log_dir: state.join("logs"),
        state_dir: state,
        cache_dir: home.join(".cache/handuforge"),
        projects_dir: home.join("handuFORGE"),
    };
    (old, new)
}

fn resolved(home: &Path) -> Resolved {
    let (old, new) = paths(home);
    let kind = LegacyKind::OldName;
    choose(new, vec![LegacyInstall { kind, paths: old }])
}

/// A stand-in for the background runtime and systemd.
struct Host {
    runs: Mutex<Vec<u32>>,
    entry: UnitState,
    /// What was asked for.
    calls: Mutex<Vec<String>>,
    refuse_rewrite: AtomicBool,
}

impl Host {
    fn none() -> Self {
        Self::with(Vec::new(), UnitState::Absent)
    }

    /// A runtime that answers with each of `runs`, and then is gone once it
    /// was asked to stop.
    fn with(runs: Vec<u32>, entry: UnitState) -> Self {
        Self {
            runs: Mutex::new(runs),
            entry,
            calls: Mutex::new(Vec::new()),
            refuse_rewrite: AtomicBool::new(false),
        }
    }

    fn calls(&self) -> Vec<String> {
        self.calls.lock().clone()
    }

    fn note(&self, what: impl Into<String>) {
        self.calls.lock().push(what.into());
    }
}

impl RuntimeControl for Host {
    fn running(&self, _: &AppPaths) -> std::result::Result<Option<Running>, String> {
        let mut runs = self.runs.lock();
        let now = runs.first().copied();
        if runs.len() > 1 {
            runs.remove(0);
        }
        Ok(now.map(|runs| Running {
            pid: Some(4711),
            runs,
        }))
    }

    fn drain(&self, _: &AppPaths) -> std::result::Result<(), String> {
        self.runs.lock().clear();
        self.note("drain");
        Ok(())
    }

    fn entry(&self) -> std::result::Result<UnitState, String> {
        Ok(self.entry)
    }

    fn start_entry(&self) -> std::result::Result<(), String> {
        self.note("start");
        Ok(())
    }

    fn rewrite_entry(&self, _: &AppPaths, was: UnitState) -> std::result::Result<(), String> {
        self.note(format!("rewrite {was:?}"));
        if self
            .refuse_rewrite
            .load(std::sync::atomic::Ordering::Relaxed)
        {
            Err("systemd does not answer".into())
        } else {
            Ok(())
        }
    }
}

const ROLE: &str = "HDS_RELOCATE_ROLE";

/// What [`World::child`] runs; nothing in an ordinary test run.
#[test]
fn another_process() {
    let Ok(role) = std::env::var(ROLE) else {
        return;
    };
    let home = PathBuf::from(std::env::var_os("HOME").expect("home"));
    let (old, new) = paths(&home);
    let wait = |held: &dyn std::any::Any| {
        println!("it is ready");
        let mut end = String::new();
        let _ = std::io::stdin().read_line(&mut end);
        let _ = held;
    };
    match role.as_str() {
        "fixture" => fixture::write(&home, &old),
        // The app in the seconds before it becomes a run host, or 0.2.1.
        "app" => {
            let app = hds_metadata::AppStore::open(&old.app_database(), &old.backups_dir());
            wait(&app.expect("app"));
        }
        "project" => {
            let project = hds_project::Project::open(&old.projects_dir.join("Sales.hdw"));
            wait(&project.expect("project"));
        }
        #[cfg(windows)]
        "file" => wait(&windows::hold()),
        "move" => {
            let r = resolved(&home);
            let host = Host::with(
                vec![0],
                UnitState::Ours {
                    enabled: true,
                    active: true,
                },
            );
            let cancel = AtomicBool::new(false);
            let plan = mover::plan(
                r.pending.expect("data"),
                r.target.clone(),
                &host,
                &cancel,
                &limits(),
            )
            .expect("plan");
            match mover::run(plan, &host, &cancel, &mut |_| {}, &limits()) {
                Ok(_) => println!("moved"),
                Err(e) => println!("not moved: {e}"),
            }
        }
        "finish" => {
            let host = Host::none();
            println!("{:?}", crate::finish(&new, &host).map(|r| r.is_some()));
        }
        other => panic!("{other}"),
    }
}

#[cfg(unix)]
fn mode_and_time(_: &Path, m: &std::fs::Metadata) -> String {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    let mode = m.permissions().mode();
    format!("{mode:o} {}.{}", m.mtime(), m.mtime_nsec())
}

#[cfg(windows)]
fn mode_and_time(rel: &Path, m: &std::fs::Metadata) -> String {
    use std::os::windows::fs::MetadataExt;
    let mode = match m.permissions().readonly() {
        true => "read-only",
        false => "writable",
    };
    // Processes write to this one through memory, and Windows may note the
    // time of that only later.
    let time = match rel.to_string_lossy().ends_with("-shm") {
        true => 0,
        false => m.last_write_time(),
    };
    format!("{mode} {time}")
}

/// Every name below `root`, with its kind, permissions, time and content.
fn snapshot(root: &Path) -> BTreeMap<PathBuf, String> {
    walkdir::WalkDir::new(root)
        .into_iter()
        .map(|e| {
            let e = e.expect("walk");
            let m = std::fs::symlink_metadata(e.path()).expect("meta");
            let what = if m.is_symlink() {
                format!("{:?}", std::fs::read_link(e.path()).expect("link"))
            } else if m.is_file() {
                let bytes = std::fs::read(e.path()).expect("read");
                format!("{} {}", bytes.len(), hex::encode(Sha256::digest(bytes)))
            } else {
                String::new()
            };
            let rel = e.path().strip_prefix(root).expect("below").to_path_buf();
            let line = format!("{} {what}", mode_and_time(&rel, &m));
            (rel, line)
        })
        .collect()
}

#[track_caller]
fn same(before: &BTreeMap<PathBuf, String>, after: &BTreeMap<PathBuf, String>) {
    let differ: Vec<_> = before
        .iter()
        .filter(|(p, v)| after.get(*p) != Some(v))
        .map(|(p, v)| (p, Some(v), after.get(p)))
        .chain(
            after
                .iter()
                .filter(|(p, _)| !before.contains_key(*p))
                .map(|(p, v)| (p, None, Some(v))),
        )
        .collect();
    assert!(differ.is_empty(), "{differ:#?}");
}

/// Every row of a SQLite database.
fn dump(db: &Path) -> Vec<String> {
    let db = rusqlite::Connection::open_with_flags(db, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
        .expect("open");
    let tables: Vec<String> = db
        .prepare(
            "SELECT name FROM sqlite_master WHERE type = 'table'
             AND name NOT IN ('audit_log', 'sqlite_sequence') ORDER BY name",
        )
        .expect("sql")
        .query_map([], |r| r.get(0))
        .expect("tables")
        .collect::<std::result::Result<_, _>>()
        .expect("tables");
    let mut out = Vec::new();
    for table in tables {
        let mut rows = db
            .prepare(&format!("SELECT * FROM \"{table}\""))
            .expect("sql");
        let names: Vec<String> = rows.column_names().map(|n| n.to_string()).collect();
        let mut rows = rows.query([]).expect("rows");
        let mut lines = Vec::new();
        while let Some(row) = rows.next().expect("row") {
            let cells: Vec<String> = names
                .iter()
                .enumerate()
                // When the schedule was paused.
                .filter(|(_, n)| !["at", "updated_at"].contains(&n.as_str()))
                .map(|(i, n)| format!("{n}={:?}", row.get_ref(i).expect("cell")))
                .collect();
            lines.push(format!("{table}: {}", cells.join(" ")));
        }
        lines.sort();
        out.extend(lines);
    }
    out
}

/// The new folders, in a form that does not depend on when they were made.
fn result(home: &Path) -> BTreeMap<String, String> {
    let (_, to) = paths(home);
    let mut out = BTreeMap::new();
    for root in [&to.data_dir, &to.projects_dir] {
        for (rel, line) in snapshot(root) {
            let path = root.join(&rel);
            let name = rel.file_name().unwrap_or_default().to_string_lossy();
            let shown = path.strip_prefix(home).expect("home").display().to_string();
            let mode = line.split(' ').next().unwrap_or_default().to_string();
            let value = if path.is_dir() && !path.is_symlink() || name == crate::state::RECEIPT {
                mode
            } else if ["app.sqlite", "runtime.sqlite", "metadata.sqlite"].contains(&&*name) {
                format!("{mode} {:#?}", dump(&path))
            } else if let Ok(target) = std::fs::read_link(&path) {
                // Its time is when it was made.
                format!("{mode} {target:?}")
            } else if name.ends_with("-shm") || name.ends_with("-wal") {
                continue;
            } else if name == "trusted-notebooks.json" || name == "bindings.json" {
                format!("{mode} {}", std::fs::read_to_string(&path).expect("json"))
            } else {
                line
            };
            out.insert(shown, value);
        }
    }
    out
}

fn killed_at(world: &World, role: &str, place: &str) -> std::process::Output {
    world.child(role).env(KILL_AT, place).output().expect("run")
}
