//! Whether anything uses the old folder. Earlier versions know nothing of a
//! move, so what is looked at are the locks they hold anyway.

use std::fs::{File, OpenOptions, TryLockError};
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::time::Duration;

use hds_core::AppPaths;
use hds_service::RuntimeDir;

use crate::error::{Blocked, RelocateError, Result, at};
use crate::files::{make_dirs, retry};

/// How long to look again at what seems to be in use. Windows can take a
/// moment to give back the locks of a process that ended, and a virus
/// scanner reads a file for as long. Elsewhere a program that another thread
/// is starting carries our open files, and so a lock given back just now,
/// until it runs its own code.
const A_MOMENT: Duration = Duration::from_millis(if cfg!(windows) { 1000 } else { 500 });
/// Windows: a sharing violation, a lock violation.
const IN_USE: [i32; 2] = [32, 33];

/// Take a lock with `lock`. False when another process still holds it after
/// a moment.
fn taken(lock: impl Fn() -> std::result::Result<(), TryLockError>) -> std::io::Result<bool> {
    let held = || std::io::Error::from_raw_os_error(IN_USE[1]);
    let done = retry(&IN_USE, A_MOMENT, || match lock() {
        Ok(()) => Ok(()),
        Err(TryLockError::WouldBlock) => Err(held()),
        Err(TryLockError::Error(e)) => Err(e),
    });
    match done {
        Ok(()) => Ok(true),
        Err(e) if e.raw_os_error() == held().raw_os_error() => Ok(false),
        Err(e) => Err(e),
    }
}

/// Whether another process holds the lock of `file`. One that is taken here
/// is given back when the file closes.
fn is_locked(file: &File) -> bool {
    !matches!(taken(|| file.try_lock()), Ok(true))
}

/// A lock file of ours in the state folder.
pub(crate) struct StateLock(#[expect(dead_code, reason = "held, not read")] File);

fn state_lock(to: &AppPaths, name: &str, shared: bool) -> Result<Option<StateLock>> {
    make_dirs(&to.state_dir).map_err(at(&to.state_dir))?;
    let path = to.state_dir.join(name);
    let file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(&path)
        .map_err(at(&path))?;
    let ours = taken(|| match shared {
        true => file.try_lock_shared(),
        false => file.try_lock(),
    });
    Ok(ours.map_err(at(&path))?.then(|| StateLock(file)))
}

/// Held by the process that moves the data. `None`: another one does.
pub(crate) fn moving(to: &AppPaths) -> Result<Option<StateLock>> {
    state_lock(to, "relocation.lock", false)
}

/// Held by every window that uses the old folder, together.
pub(crate) fn old_folder(to: &AppPaths, shared: bool) -> Result<Option<StateLock>> {
    state_lock(to, "old-folder-in-use.lock", shared)
}

fn app_open(pid: Option<u32>) -> RelocateError {
    RelocateError::Blocked(Blocked::AppOpen { pid })
}

/// Look for a process that uses the data in `old`: first the lock each run
/// host holds, then the databases themselves, because the app opens
/// `app.sqlite` well before it becomes a run host. `databases` are the
/// others to look at.
pub(crate) fn nobody_uses(old: &Path, databases: &[PathBuf], runtime_too: bool) -> Result<()> {
    nobody_hosts_runs(old, runtime_too)?;
    let own = ["app.sqlite", "runtime.sqlite"].map(|n| old.join(n));
    for db in own.iter().chain(databases) {
        // Whoever uses a database on Windows has its file open from the
        // first moment, before the shared memory.
        #[cfg(windows)]
        if let Some(pid) = connected(db).map_err(at(db))? {
            return Err(app_open(pid));
        }
        let mut shm = db.clone().into_os_string();
        shm.push("-shm");
        let shm = PathBuf::from(shm);
        if let Some(pid) = connected(&shm).map_err(at(&shm))? {
            return Err(app_open(pid));
        }
    }
    Ok(())
}

/// Look for a process that holds the lock of a run host. The background
/// runtime is one too.
pub(crate) fn nobody_hosts_runs(old: &Path, runtime_too: bool) -> Result<()> {
    let hosts = old.join("hosts");
    let entries = match std::fs::read_dir(&hosts) {
        Ok(e) => e.collect::<std::io::Result<Vec<_>>>().map_err(at(&hosts))?,
        Err(e) if e.kind() == ErrorKind::NotFound => Vec::new(),
        Err(e) => return Err(RelocateError::io(&hosts, e)),
    };
    for path in entries.iter().map(std::fs::DirEntry::path) {
        if path.extension().is_none_or(|e| e != "lock") {
            continue;
        }
        let name = path.file_stem().unwrap_or_default().to_string_lossy();
        let mut parts = name.split('-');
        if parts.next() == Some("runtime") && !runtime_too {
            continue;
        }
        let held = match OpenOptions::new().read(true).write(true).open(&path) {
            Ok(f) => is_locked(&f),
            Err(e) if e.kind() == ErrorKind::NotFound => false,
            // What cannot be checked counts as held.
            Err(_) => true,
        };
        if held {
            return Err(app_open(parts.next().and_then(|p| p.parse().ok())));
        }
    }
    Ok(())
}

/// Whether another process has the database of the shared memory file `shm`
/// open, and which. Every connection in WAL mode holds a lock on byte 128
/// (`UNIX_SHM_DMS`) as long as it is open; the lock of a process that died
/// is gone. Connections of this process are not seen, so the caller has
/// none.
#[cfg(unix)]
fn connected(shm: &Path) -> std::io::Result<Option<Option<u32>>> {
    use rustix::process::{Flock, FlockOffsetType, FlockType, fcntl_getlk};
    let file = match File::open(shm) {
        Ok(f) => f,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e),
    };
    let wanted = Flock {
        start: 128,
        length: 1,
        pid: None,
        typ: FlockType::WriteLock,
        offset_type: FlockOffsetType::Set,
    };
    let holder = fcntl_getlk(&file, &wanted)?;
    Ok(holder.filter(|l| l.typ != FlockType::Unlocked).map(|l| {
        l.pid
            .and_then(|p| u32::try_from(p.as_raw_nonzero().get()).ok())
    }))
}

/// SQLite holds the file open; asking for it alone is then refused. So it
/// is while a virus scanner reads it, which is over in a moment.
#[cfg(windows)]
fn connected(file: &Path) -> std::io::Result<Option<Option<u32>>> {
    use std::os::windows::fs::OpenOptionsExt;
    let alone = retry(&IN_USE, A_MOMENT, || {
        OpenOptions::new().read(true).share_mode(0).open(file)
    });
    match alone {
        Ok(_) => Ok(None),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) if e.raw_os_error() == Some(IN_USE[0]) => Ok(Some(None)),
        Err(e) => Err(e),
    }
}

/// The lock a background runtime holds on its data folder.
pub(crate) enum RuntimeLock {
    /// No runtime ever ran here. The file is not made.
    Never,
    /// Taken: a runtime started now stops before it touches the data.
    Ours(#[expect(dead_code, reason = "held, not read")] File),
    Held,
}

pub(crate) fn runtime_lock(old: &Path) -> Result<RuntimeLock> {
    let path = RuntimeDir::new(old).lock();
    let file = match OpenOptions::new().read(true).write(true).open(&path) {
        Ok(f) => f,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(RuntimeLock::Never),
        Err(e) => return Err(RelocateError::io(&path, e)),
    };
    match file.try_lock() {
        Ok(()) => Ok(RuntimeLock::Ours(file)),
        Err(TryLockError::WouldBlock) => Ok(RuntimeLock::Held),
        Err(TryLockError::Error(e)) => Err(RelocateError::io(&path, e)),
    }
}

#[cfg(all(test, unix))]
mod tests {
    use std::process::{Command, Stdio};

    use super::*;

    /// A lock given back stays held for as long as a program that is being
    /// started has the file. Here that is a program that ends soon.
    #[test]
    fn a_lock_that_a_starting_program_still_carries_is_waited_for() {
        let dir = tempfile::tempdir().expect("tmp");
        let to = AppPaths::rooted_at(dir.path());
        drop(moving(&to).expect("lock").expect("free"));
        let file = File::open(to.state_dir.join("relocation.lock")).expect("file");
        file.try_lock().expect("free");
        let mut carries = Command::new("sleep")
            .arg("0.1")
            .stdin(Stdio::from(file))
            .spawn()
            .expect("sleep");
        assert!(moving(&to).expect("lock").is_some(), "nobody moves data");
        carries.wait().expect("wait");

        // One that is really held stays held.
        let _held = moving(&to).expect("lock").expect("free");
        assert!(moving(&to).expect("lock").is_none());
    }
}
