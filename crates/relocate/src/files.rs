//! Small steps on files that hold after a power cut.

use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};

use serde::Serialize;

use crate::error::{RelocateError, Result, at};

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
    file.persist(path).map_err(|e| at(path)(e.error))?;
    sync_dir(dir)
}

/// Rename, and make it last. A virus scanner on Windows can hold a new
/// file for a moment.
pub(crate) fn rename(from: &Path, to: &Path) -> Result<()> {
    let started = std::time::Instant::now();
    loop {
        match fs::rename(from, to) {
            Ok(()) => break,
            // Access denied, or a sharing or lock violation.
            Err(e)
                if cfg!(windows)
                    && matches!(e.raw_os_error(), Some(5 | 32 | 33))
                    && started.elapsed().as_secs() < 10 =>
            {
                std::thread::sleep(std::time::Duration::from_millis(200));
            }
            Err(e) => return Err(RelocateError::io(to, e)),
        }
    }
    for dir in [to.parent(), from.parent()].into_iter().flatten() {
        sync_dir(dir)?;
    }
    Ok(())
}

/// Remove a file or link of a staging folder, also one marked read-only.
pub(crate) fn remove_file(path: &Path) -> Result<()> {
    #[cfg(windows)]
    if let Ok(m) = fs::symlink_metadata(path) {
        let mut p = m.permissions();
        #[allow(clippy::permissions_set_readonly_false)]
        p.set_readonly(false);
        let _ = fs::set_permissions(path, p);
        if m.is_symlink() && fs::remove_dir(path).is_ok() {
            return Ok(());
        }
    }
    fs::remove_file(path).map_err(at(path))
}
