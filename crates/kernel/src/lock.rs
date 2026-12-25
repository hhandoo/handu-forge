//! Who works with an environment. A kernel holds a shared lock on its
//! environment for as long as it runs, in the app and in `hds-runtime`
//! alike; a change holds the only one. Nobody waits for a lock: a change of
//! an environment in use is refused.
//!
//! The lock files are in `python-envs/.locks`, outside the environments,
//! because an environment's folder itself moves. They are empty and never
//! deleted: two processes could otherwise lock different files of one name.
//! The locks are advisory: a terminal's pip does not ask for them.

use std::fs::{self, File, OpenOptions, TryLockError};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::thread;
use std::time::Duration;

use parking_lot::Mutex;

use crate::error::{KernelError, KernelResult};

/// The folder of the lock files, below the environments' own.
pub(crate) const LOCKS: &str = ".locks";

/// A look at a lock ([`state`]) holds it for a moment. An attempt is made
/// again for this long before it counts as refused.
const TRIES: u32 = 10;
const PAUSE: Duration = Duration::from_millis(20);

/// A lock on one environment, held until it is dropped.
#[derive(Debug)]
pub struct EnvLock {
    file: File,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum LockState {
    Free,
    /// Kernels use it.
    Shared,
    /// It is being changed.
    Exclusive,
}

impl EnvLock {
    /// For a kernel.
    pub(crate) fn shared(root: &Path, name: &str) -> KernelResult<Self> {
        let (file, path) = open(root, name)?;
        match retry(|| file.try_lock_shared()) {
            Ok(()) => Ok(Self { file }),
            Err(TryLockError::WouldBlock) => Err(being_changed(name)),
            Err(TryLockError::Error(e)) => Err(KernelError::io(path, e)),
        }
    }

    /// For a change.
    pub(crate) fn exclusive(root: &Path, name: &str) -> KernelResult<Self> {
        let (file, path) = open(root, name)?;
        match retry(|| file.try_lock()) {
            Ok(()) => Ok(Self { file }),
            Err(TryLockError::WouldBlock) => Err(match state(root, name) {
                LockState::Exclusive => being_changed(name),
                LockState::Shared | LockState::Free => KernelError::Busy(format!(
                    "{name:?} is in use by a running kernel or a scheduled run. Stop it and try \
                     again."
                )),
            }),
            // A folder on a network drive may not support locks: without
            // one a change could pull files from under a running kernel.
            Err(TryLockError::Error(e)) => Err(KernelError::Unsupported(format!(
                "{name:?} cannot be changed: its folder does not support file locks ({e}, {})",
                path.display()
            ))),
        }
    }

    /// The lock as the input of a command that makes the change. The
    /// command shares the lock: should the app be ended first, the
    /// environment stays locked until the command has ended too.
    pub(crate) fn as_stdin(&self) -> Stdio {
        self.file
            .try_clone()
            .map_or_else(|_| Stdio::null(), Stdio::from)
    }
}

impl Drop for EnvLock {
    fn drop(&mut self) {
        // Closing the file would do, but a process that is just being
        // started may hold a copy of it for a moment.
        let _ = self.file.unlock();
    }
}

fn being_changed(name: &str) -> KernelError {
    KernelError::Busy(format!(
        "{name:?} is being changed; try again when that has finished."
    ))
}

fn retry(attempt: impl Fn() -> Result<(), TryLockError>) -> Result<(), TryLockError> {
    for _ in 1..TRIES {
        match attempt() {
            Err(TryLockError::WouldBlock) => thread::sleep(PAUSE),
            other => return other,
        }
    }
    attempt()
}

fn lock_file(root: &Path, name: &str) -> PathBuf {
    root.join(LOCKS).join(format!("{name}.lock"))
}

fn open(root: &Path, name: &str) -> KernelResult<(File, PathBuf)> {
    let path = lock_file(root, name);
    prepare(root)?;
    let mut options = OpenOptions::new();
    // Written to by nobody: some systems lock only files open for writing.
    options.read(true).write(true).create(true).truncate(false);
    let file = options.open(&path).map_err(|e| KernelError::io(&path, e))?;
    Ok((file, path))
}

/// Make the folder of the lock files: it tells kernels that this folder's
/// environments are locked.
pub(crate) fn prepare(root: &Path) -> KernelResult<()> {
    let dir = root.join(LOCKS);
    fs::create_dir_all(&dir).map_err(|e| KernelError::io(&dir, e))
}

/// Whether someone holds the lock, without making a file. What cannot be
/// found out counts as free.
pub(crate) fn state(root: &Path, name: &str) -> LockState {
    // One look at a time: another one would be taken for a kernel.
    static LOOKING: Mutex<()> = Mutex::new(());
    let _one = LOOKING.lock();
    let path = lock_file(root, name);
    let Ok(file) = OpenOptions::new().read(true).write(true).open(path) else {
        return LockState::Free;
    };
    let found = match file.try_lock() {
        Err(TryLockError::WouldBlock) => match retry(|| file.try_lock_shared()) {
            Err(TryLockError::WouldBlock) => LockState::Exclusive,
            _ => LockState::Shared,
        },
        _ => LockState::Free,
    };
    let _ = file.unlock();
    found
}

/// Refuse while the environment is being changed. For reading: no lock is
/// held, so that looking at an environment never refuses someone's change.
pub(crate) fn check_not_changing(root: &Path, name: &str) -> KernelResult<()> {
    match state(root, name) {
        LockState::Exclusive => Err(being_changed(name)),
        LockState::Free | LockState::Shared => Ok(()),
    }
}

/// The lock a kernel on `python` holds, when `python` belongs to one of the
/// app's environments or is a private copy of the bundled Python (its
/// folder's neighbour is `.locks`). Taken where kernels start, so that no
/// caller can forget it.
pub(crate) fn for_kernel(python: &Path) -> KernelResult<Option<EnvLock>> {
    let folder = match crate::target::venv_config(python) {
        Some(config) => config.parent().map(Path::to_path_buf),
        None => python.ancestors().nth(2).map(Path::to_path_buf),
    };
    let Some(env) = folder else {
        return Ok(None);
    };
    let (Some(root), Some(name)) = (env.parent(), env.file_name().and_then(|n| n.to_str())) else {
        return Ok(None);
    };
    if !root.join(LOCKS).is_dir() {
        return Ok(None);
    }
    match EnvLock::shared(root, name) {
        Ok(lock) => Ok(Some(lock)),
        Err(e @ KernelError::Busy(_)) => Err(e),
        // Work goes on where locks are not supported; changes are refused.
        Err(e) => {
            tracing::warn!("the kernel runs without a lock on its environment: {e}");
            Ok(None)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn kernels_share_and_changes_do_not() {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = dir.path();
        assert_eq!(state(root, "etl"), LockState::Free);
        assert!(!root.join(LOCKS).exists(), "looking makes nothing");
        let first = EnvLock::shared(root, "etl").expect("a kernel");
        let second = EnvLock::shared(root, "etl").expect("another");
        assert_eq!(state(root, "etl"), LockState::Shared);
        let e = EnvLock::exclusive(root, "etl").expect_err("in use");
        assert!(e.to_string().contains("in use by a running kernel"), "{e}");
        check_not_changing(root, "etl").expect("reading is fine");
        let _other = EnvLock::exclusive(root, "other").expect("another environment");
        drop(first);
        EnvLock::exclusive(root, "etl").expect_err("still in use");
        drop(second);
        let change = EnvLock::exclusive(root, "etl").expect("free");
        assert_eq!(state(root, "etl"), LockState::Exclusive);
        for e in [
            EnvLock::shared(root, "etl").expect_err("a kernel"),
            EnvLock::exclusive(root, "etl").expect_err("a change"),
            check_not_changing(root, "etl").expect_err("reading"),
        ] {
            assert!(e.to_string().contains("is being changed"), "{e}");
        }
        drop(change);
        assert_eq!(state(root, "etl"), LockState::Free);
        assert!(lock_file(root, "etl").is_file(), "the file stays");
    }

    /// Two looks at the same time do not take each other for a kernel.
    #[test]
    fn looking_is_not_using() {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = dir.path();
        drop(EnvLock::exclusive(root, "etl").expect("lock"));
        thread::scope(|s| {
            for _ in 0..4 {
                s.spawn(|| {
                    for _ in 0..500 {
                        assert_eq!(state(root, "etl"), LockState::Free);
                    }
                });
            }
        });
    }

    /// pip goes on when the app is ended, and so does the lock.
    #[cfg(unix)]
    #[test]
    fn a_command_keeps_the_lock_it_was_given() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut lock = EnvLock::exclusive(dir.path(), "etl").expect("lock");
        let mut child = std::process::Command::new("sleep")
            .arg("60")
            .stdin(lock.as_stdin())
            .spawn()
            .expect("sleep");
        // As when the app is ended: its file is closed, and not unlocked.
        let other = File::open("/dev/null").expect("null");
        drop(std::mem::replace(&mut lock.file, other));
        assert_eq!(state(dir.path(), "etl"), LockState::Exclusive);
        child.kill().expect("kill");
        child.wait().expect("wait");
        assert_eq!(state(dir.path(), "etl"), LockState::Free);
    }
}
