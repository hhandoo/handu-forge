//! Small steps on files that hold after a power cut.

use std::fs::{self, File};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde::Serialize;

use crate::error::{RelocateError, Result, at};

/// How long another program may hold a file that is needed. On Windows a
/// virus scanner or the search index opens new files for a moment.
const PATIENCE: Duration = Duration::from_secs(if cfg!(windows) { 10 } else { 0 });
/// Windows: access denied, a sharing violation, a lock violation.
const HELD: [i32; 3] = [5, 32, 33];
/// The same for removing a folder, and "not empty": a file that another
/// program has open can keep its name until that closes it.
const HELD_FOLDER: [i32; 4] = [5, 32, 33, 145];

/// Do `step` again while it fails with one of the errors in `passing`, for
/// as long as `patience`.
pub(crate) fn retry<T>(
    passing: &[i32],
    patience: Duration,
    mut step: impl FnMut() -> io::Result<T>,
) -> io::Result<T> {
    let started = Instant::now();
    loop {
        match step() {
            Err(e)
                if e.raw_os_error().is_some_and(|c| passing.contains(&c))
                    && started.elapsed() < patience =>
            {
                std::thread::sleep(Duration::from_millis(50));
            }
            done => return done,
        }
    }
}

/// Do `step`, and give other programs on Windows time to let go of the
/// file.
pub(crate) fn patiently<T>(step: impl FnMut() -> io::Result<T>) -> io::Result<T> {
    retry(&HELD, PATIENCE, step)
}

/// `path` as people write it: on Windows without the `\\?\` that
/// `canonicalize` puts before it.
pub(crate) fn plain(path: &Path) -> PathBuf {
    match path.to_str() {
        Some(text) if cfg!(windows) => crate::map::plain(text).into(),
        _ => path.to_path_buf(),
    }
}

/// `path` for other programs and libraries, not all of which take
/// `\\?\`. A long path keeps it, because Windows needs it there.
pub(crate) fn for_programs(path: &Path) -> PathBuf {
    const LONG: usize = 240;
    let short = plain(path);
    if short.as_os_str().len() < LONG {
        short
    } else {
        path.to_path_buf()
    }
}

/// `base` with `rel` below it; `base` itself for an empty `rel`.
pub(crate) fn below(base: &Path, rel: &Path) -> PathBuf {
    if rel.as_os_str().is_empty() {
        base.to_path_buf()
    } else {
        base.join(rel)
    }
}

/// Whether something has this name, also a link that leads nowhere.
pub(crate) fn exists(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok()
}

/// The deepest folder of `path` that is there.
pub(crate) fn existing_part(path: &Path) -> &Path {
    path.ancestors()
        .find(|p| p.is_dir())
        .unwrap_or(Path::new("."))
}

/// `path` with every link followed. What is not there yet is kept as it is
/// written.
pub(crate) fn real(path: &Path) -> Result<PathBuf> {
    let there = existing_part(path);
    let real = fs::canonicalize(there).map_err(at(there))?;
    Ok(below(&real, path.strip_prefix(there).unwrap_or(path)))
}

/// Make `dir` and what is missing above it, for the user alone. Folders
/// that are there keep their permissions.
pub(crate) fn make_dirs(dir: &Path) -> std::io::Result<()> {
    let mut builder = fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(dir)
}

/// Make the names in `dir` last. Windows does this by itself.
pub(crate) fn sync_dir(dir: &Path) -> Result<()> {
    if cfg!(unix) {
        File::open(dir)
            .and_then(|f| f.sync_all())
            .map_err(at(dir))?;
    }
    Ok(())
}

/// Write `value` as JSON to `path` in one step, for the user alone.
pub(crate) fn write_json(path: &Path, value: &impl Serialize) -> Result<()> {
    let text = serde_json::to_string_pretty(value).map_err(|e| RelocateError::about(path, e))?;
    let dir = path.parent().unwrap_or(Path::new("."));
    let mut file = tempfile::NamedTempFile::new_in(dir).map_err(at(dir))?;
    file.write_all(text.as_bytes())
        .and_then(|()| file.as_file().sync_all())
        .map_err(at(path))?;
    clear_read_only(path);
    let mut waiting = Some(file);
    patiently(|| match waiting.take().map(|f| f.persist(path)) {
        Some(Err(e)) => {
            waiting = Some(e.file);
            Err(e.error)
        }
        _ => Ok(()),
    })
    .map_err(at(path))?;
    sync_dir(dir)
}

/// Rename, and make it last. Windows renames no folder while a file in it
/// is open.
pub(crate) fn rename(from: &Path, to: &Path) -> Result<()> {
    patiently(|| fs::rename(from, to)).map_err(at(to))?;
    for dir in [to.parent(), from.parent()].into_iter().flatten() {
        sync_dir(dir)?;
    }
    Ok(())
}

/// Windows neither removes nor replaces a file marked read-only. Never
/// through a link: that leads to a file of the user's.
fn clear_read_only(path: &Path) {
    #[cfg(windows)]
    if let Ok(m) = fs::symlink_metadata(path)
        && m.is_file()
        && m.permissions().readonly()
    {
        let mut p = m.permissions();
        #[expect(clippy::permissions_set_readonly_false, reason = "Windows only")]
        p.set_readonly(false);
        let _ = fs::set_permissions(path, p);
    }
    #[cfg(not(windows))]
    let _ = path;
}

/// Remove a file or link, also one marked read-only. Of a link only the
/// link itself.
pub(crate) fn remove_file(path: &Path) -> Result<()> {
    clear_read_only(path);
    // Windows removes a link to a folder as a folder.
    #[cfg(windows)]
    if let Ok(m) = fs::symlink_metadata(path) {
        use std::os::windows::fs::FileTypeExt;
        if m.file_type().is_symlink_dir() {
            return patiently(|| fs::remove_dir(path)).map_err(at(path));
        }
    }
    patiently(|| fs::remove_file(path)).map_err(at(path))
}

/// Remove a folder that was emptied.
pub(crate) fn remove_folder(path: &Path) -> Result<()> {
    retry(&HELD_FOLDER, PATIENCE, || fs::remove_dir(path)).map_err(at(path))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_file_held_for_a_moment_is_waited_for() {
        let mut left = 3;
        let mut held = |code: i32| {
            left -= 1;
            match left {
                0 => Ok("done"),
                _ => Err(io::Error::from_raw_os_error(code)),
            }
        };
        let long = Duration::from_secs(60);
        assert_eq!(retry(&HELD, long, || held(32)).expect("passes"), "done");

        // Another error, and one that does not pass, are reported.
        let mut times = 0;
        let mut fails = |code: i32| {
            times += 1;
            Err::<(), _>(io::Error::from_raw_os_error(code))
        };
        let e = retry(&HELD, long, || fails(2)).expect_err("not there");
        assert_eq!(e.raw_os_error(), Some(2));
        let e = retry(&HELD, Duration::ZERO, || fails(5)).expect_err("denied");
        assert_eq!(e.raw_os_error(), Some(5));
        assert_eq!(times, 2);
    }
}
