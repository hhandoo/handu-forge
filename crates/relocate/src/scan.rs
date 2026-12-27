//! What is in the old folder, and what of it is copied. Nothing here opens
//! a file.

use std::ffi::{OsStr, OsString};
use std::fs::Metadata;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::UNIX_EPOCH;

use walkdir::WalkDir;

use crate::error::{RelocateError, Result, at};
use crate::files::exists;

/// Folders directly in the old one that are not copied: logs, and what
/// processes keep while they run or can make again.
const TOP: [&str; 7] = [
    "logs",
    "kernels",
    "hosts",
    "runtime",
    "python-sdk",
    "spark",
    "bin",
];
/// Others that are not copied: removed things, which stay in the old
/// folder, and locks.
const DEEPER: [&str; 4] = [
    "python-envs/.deleted",
    "warehouses/.deleted",
    "python-envs/.locks",
    COPY_LOCKS,
];
/// The private copies of Python, and the folder of their locks: a kernel
/// locks the copy it runs on.
const COPIES: &str = "runtimes/python";
const COPY_LOCKS: &str = "runtimes/python/.locks";
/// Files this crate writes itself.
const OWN: [&str; 3] = [
    crate::state::RECEIPT,
    crate::state::REST,
    crate::copy::JOURNAL,
];
pub(crate) const PROJECTS: &str = "projects";

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Kind {
    Dir,
    File {
        size: u64,
        modified: std::time::SystemTime,
        /// Changes whenever the file or its times do (Unix).
        changed: Option<(i64, i64)>,
    },
    Link(PathBuf),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Entry {
    /// Below the root of its tree; empty for the root itself.
    pub(crate) rel: PathBuf,
    pub(crate) kind: Kind,
    /// Unix permissions.
    pub(crate) mode: u32,
}

impl Entry {
    pub(crate) fn size(&self) -> u64 {
        match self.kind {
            Kind::File { size, .. } => size,
            _ => 0,
        }
    }

    /// All that tells a file from a changed one without reading it.
    pub(crate) fn stamp(&self) -> String {
        match &self.kind {
            Kind::File {
                size,
                modified,
                changed,
            } => {
                let (secs, nanos) = match modified.duration_since(UNIX_EPOCH) {
                    Ok(d) => (i128::from(d.as_secs()), d.subsec_nanos()),
                    Err(e) => (
                        -i128::from(e.duration().as_secs()),
                        e.duration().subsec_nanos(),
                    ),
                };
                format!("{size}/{secs}.{nanos}/{changed:?}")
            }
            Kind::Dir => "folder".into(),
            Kind::Link(to) => format!("link {}", to.display()),
        }
    }
}

/// The old folder at one moment.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Source {
    /// Everything but the projects.
    pub(crate) data: Vec<Entry>,
    /// What is directly in the projects folder, by name.
    pub(crate) items: Vec<(OsString, Vec<Entry>)>,
    /// What is not copied.
    pub(crate) left: Vec<String>,
}

impl Source {
    /// Something that is not the same in `other`.
    pub(crate) fn difference(&self, other: &Source) -> Option<PathBuf> {
        let differs = |a: &[Entry], b: &[Entry], below: &Path| {
            if a == b {
                return None;
            }
            // Both are in the order of the names.
            let odd = a
                .iter()
                .zip(b)
                .find(|(x, y)| x != y)
                .map(|(x, y)| if a.len() < b.len() { y } else { x });
            let odd = odd.or(a.get(b.len())).or(b.get(a.len()));
            Some(odd.map_or(below.to_path_buf(), |e| below.join(&e.rel)))
        };
        let projects = Path::new(PROJECTS);
        if let Some(p) = differs(&self.data, &other.data, Path::new("")) {
            return Some(p);
        }
        for (name, entries) in &self.items {
            let there = other.items.iter().find(|(n, _)| n == name);
            let Some((_, others)) = there else {
                return Some(projects.join(name));
            };
            if let Some(p) = differs(entries, others, &projects.join(name)) {
                return Some(p);
            }
        }
        other
            .items
            .iter()
            .find(|(n, _)| !self.items.iter().any(|(m, _)| m == n))
            .map(|(n, _)| projects.join(n))
    }
}

/// Read the names and times of everything below `old`, which is a folder
/// and no link.
pub(crate) fn source(old: &Path, cancel: &AtomicBool) -> Result<Source> {
    let mut out = Source::default();
    let projects = old.join(PROJECTS);
    // A projects folder that is a link stays where it is, like any link.
    let has_projects = std::fs::symlink_metadata(&projects).is_ok_and(|m| m.is_dir());
    let mut left = Vec::new();
    out.data = tree(old, cancel, &mut left, &|rel: &Path| {
        let text = rel.to_str().unwrap_or_default().replace('\\', "/");
        let skipped = TOP.contains(&text.as_str()) || DEEPER.contains(&text.as_str());
        if skipped {
            Skip::Say
        } else if OWN.contains(&text.as_str()) || (has_projects && text == PROJECTS) {
            Skip::Quietly
        } else {
            Skip::No
        }
    })?;
    out.data.retain(|e| !e.rel.as_os_str().is_empty());
    if has_projects {
        let mut names: Vec<OsString> = std::fs::read_dir(&projects)
            .and_then(|d| d.map(|e| e.map(|e| e.file_name())).collect())
            .map_err(at(&projects))?;
        names.sort();
        for name in names {
            let mut inside = Vec::new();
            let entries = tree(&projects.join(&name), cancel, &mut inside, &|_| Skip::No)?;
            let shown = Path::new(PROJECTS).join(&name);
            left.extend(inside.iter().map(|l| shown.join(l).display().to_string()));
            if !entries.is_empty() {
                out.items.push((name, entries));
            }
        }
    }
    out.left = left;
    Ok(out)
}

enum Skip {
    No,
    Say,
    Quietly,
}

fn tree(
    root: &Path,
    cancel: &AtomicBool,
    left: &mut Vec<String>,
    skip: &dyn Fn(&Path) -> Skip,
) -> Result<Vec<Entry>> {
    let mut out = Vec::new();
    let mut walk = WalkDir::new(root)
        .follow_links(false)
        .follow_root_links(false)
        .sort_by_file_name()
        .into_iter();
    while let Some(entry) = walk.next() {
        if cancel.load(Ordering::Relaxed) {
            return Err(RelocateError::Cancelled);
        }
        let entry = entry.map_err(|e| {
            let path = e.path().unwrap_or(root).to_path_buf();
            RelocateError::io(path, e.into())
        })?;
        let path = entry.path();
        let rel = path.strip_prefix(root).unwrap_or(path).to_path_buf();
        let kind = entry.file_type();
        match skip(&rel) {
            Skip::No => {}
            answer => {
                if matches!(answer, Skip::Say) {
                    left.push(rel.display().to_string());
                }
                if kind.is_dir() {
                    walk.skip_current_dir();
                }
                continue;
            }
        }
        let meta = std::fs::symlink_metadata(path).map_err(at(path))?;
        let kind = if meta.is_symlink() {
            Kind::Link(std::fs::read_link(path).map_err(at(path))?)
        } else if meta.is_dir() {
            Kind::Dir
        } else if !meta.is_file() {
            // Sockets, pipes and devices hold no data.
            left.push(rel.display().to_string());
            continue;
        } else if is_shared_memory(path) {
            continue;
        } else {
            Kind::File {
                size: meta.len(),
                modified: meta.modified().map_err(at(path))?,
                changed: changed(&meta),
            }
        };
        out.push(Entry {
            rel,
            kind,
            mode: mode(&meta),
        });
    }
    Ok(out)
}

/// The `-shm` file of a SQLite database: an index of its `-wal`, made anew
/// by whoever opens the database.
fn is_shared_memory(path: &Path) -> bool {
    path.file_name()
        .and_then(OsStr::to_str)
        .and_then(|n| n.strip_suffix("-shm"))
        .is_some_and(|db| !db.is_empty() && path.with_file_name(db).is_file())
}

#[cfg(unix)]
fn changed(meta: &Metadata) -> Option<(i64, i64)> {
    use std::os::unix::fs::MetadataExt;
    Some((meta.ctime(), meta.ctime_nsec()))
}

#[cfg(not(unix))]
fn changed(_: &Metadata) -> Option<(i64, i64)> {
    None
}

#[cfg(unix)]
fn mode(meta: &Metadata) -> u32 {
    use std::os::unix::fs::PermissionsExt;
    meta.permissions().mode() & 0o7777
}

#[cfg(not(unix))]
fn mode(meta: &Metadata) -> u32 {
    // The read-only mark, as the owner's write permission.
    if meta.permissions().readonly() {
        0o400
    } else {
        0o600
    }
}

/// The folder for the locks of private copies of Python, when there are
/// copies. A folder of copies that is a link stays where it is.
pub(crate) fn copy_locks(entries: &[Entry]) -> Option<&'static Path> {
    entries
        .iter()
        .any(|e| e.kind == Kind::Dir && e.rel.parent() == Some(Path::new(COPIES)))
        .then_some(Path::new(COPY_LOCKS))
}

/// Folders that hold a project: `project.json` beside `metadata.sqlite`.
pub(crate) fn project_folders(entries: &[Entry]) -> Vec<PathBuf> {
    let is_file = |rel: PathBuf| {
        entries
            .iter()
            .any(|e| e.rel == rel && matches!(e.kind, Kind::File { .. }))
    };
    entries
        .iter()
        .filter(|e| e.rel.file_name() == Some(OsStr::new("metadata.sqlite")))
        .filter_map(|e| e.rel.parent().map(Path::to_path_buf))
        .filter(|dir| is_file(dir.join("metadata.sqlite")) && is_file(dir.join("project.json")))
        .collect()
}

/// A name in `dir` that nothing has, and that is not in `taken`:
/// `Sales.hdw`, `Sales (2).hdw`, …
pub(crate) fn free_name(dir: &Path, name: &OsStr, taken: &[OsString]) -> OsString {
    let path = Path::new(name);
    let (stem, extension) = match (path.file_stem(), path.extension()) {
        (Some(s), Some(e)) => (s, Some(e)),
        _ => (name, None),
    };
    let same = |a: &OsStr, b: &OsStr| a.eq_ignore_ascii_case(b);
    let mut candidate = name.to_os_string();
    let mut n = 2;
    while exists(&dir.join(&candidate)) || taken.iter().any(|t| same(t, &candidate)) {
        candidate = stem.to_os_string();
        candidate.push(format!(" ({n})"));
        if let Some(e) = extension {
            candidate.push(".");
            candidate.push(e);
        }
        n += 1;
    }
    candidate
}
