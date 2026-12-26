//! Copying to a staging folder beside the new place, with a journal, so
//! that an interrupted copy goes on where it stopped, and checking the
//! copy against the original.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

use hds_core::fs_guard;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::error::{RelocateError, Result, at};
use crate::fail;
use crate::files::{
    below, exists, for_programs, patiently, plain, remove_file, remove_folder, rename, sync_dir,
};
use crate::map::PathMap;
use crate::scan::{Entry, Kind, Source};
use crate::state::FORMAT;
use crate::{Phase, Progress};

pub(crate) const JOURNAL: &str = ".relocation.json";
pub(crate) const STAGING: &str = ".handuforge-incoming-";
/// The journal is made to last after this many files or bytes.
const SYNC_FILES: u32 = 200;
const SYNC_BYTES: u64 = 64 * 1024 * 1024;

/// One line of the journal.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "is", rename_all = "snake_case")]
enum Line {
    Start {
        format: u32,
        id: String,
        from: String,
        to: String,
    },
    /// A file that was copied and written to the disk.
    File {
        tree: String,
        path: String,
        stamp: String,
        sha256: String,
    },
    /// The copy of `tree` goes to `to` next, or is there.
    Placed {
        tree: String,
        to: PathBuf,
        state: String,
    },
    /// The copy of `tree` is in the staging folder again.
    Withdrawn { tree: String },
    /// Something at the new place is renamed to this next, or was.
    SetAside { to: PathBuf },
}

/// A project (or other item) that an earlier attempt already put in its
/// place.
#[derive(Debug, Clone)]
pub(crate) struct Placed {
    pub(crate) to: PathBuf,
    /// [`state_of`] the original at that time.
    pub(crate) state: String,
}

/// The staging folder of the data, with its journal.
pub(crate) struct Staging {
    pub(crate) id: String,
    pub(crate) dir: PathBuf,
    /// By tree and path: (stamp, SHA-256).
    files: HashMap<(String, String), (String, String)>,
    pub(crate) placed: BTreeMap<String, Placed>,
    pub(crate) set_aside: Vec<PathBuf>,
    /// Opened when something is written.
    journal: Option<File>,
    unsynced: (u32, u64),
}

impl Staging {
    /// The staging folder of an earlier attempt to move `from` to `to` in
    /// `parent`, if there is one.
    pub(crate) fn find(parent: &Path, from: &str, to: &str) -> Option<PathBuf> {
        let mut found: Vec<PathBuf> = fs::read_dir(parent)
            .ok()?
            .flatten()
            .filter(|e| e.file_name().to_string_lossy().starts_with(STAGING))
            .filter(|e| e.file_type().is_ok_and(|t| t.is_dir()))
            .map(|e| e.path())
            .filter(|dir| {
                read_journal(dir).first().is_some_and(|line| {
                    matches!(line, Line::Start { format: FORMAT, from: f, to: t, id }
                        if f == from && t == to && dir.ends_with(format!("{STAGING}{id}")))
                })
            })
            .collect();
        found.sort();
        found.into_iter().next()
    }

    /// Go on in the staging folder `dir`, or begin a new one in `parent`.
    pub(crate) fn open(parent: &Path, dir: Option<PathBuf>, from: &str, to: &str) -> Result<Self> {
        let lines = dir.as_deref().map(read_journal).unwrap_or_default();
        let (id, dir) = match (lines.first(), dir) {
            (Some(Line::Start { id, .. }), Some(dir)) => (id.clone(), dir),
            _ => {
                let id = uuid::Uuid::new_v4().simple().to_string();
                let dir = parent.join(format!("{STAGING}{id}"));
                make_dir(&dir).map_err(at(&dir))?;
                (id, dir)
            }
        };
        let mut files = HashMap::new();
        let mut placed = BTreeMap::new();
        let mut set_aside = Vec::new();
        for line in lines.iter().skip(1).cloned() {
            match line {
                Line::File {
                    tree,
                    path,
                    stamp,
                    sha256,
                } => {
                    files.insert((tree, path), (stamp, sha256));
                }
                Line::Placed { tree, to, state } => {
                    placed.insert(tree, Placed { to, state });
                }
                Line::Withdrawn { tree } => {
                    placed.remove(&tree);
                }
                Line::SetAside { to } => set_aside.push(to),
                Line::Start { .. } => {}
            }
        }
        // Written anew without the piece of a line a crash may have left.
        let start = Line::Start {
            format: FORMAT,
            id: id.clone(),
            from: from.into(),
            to: to.into(),
        };
        let path = dir.join(JOURNAL);
        let new = dir.join(format!("{JOURNAL}.new"));
        let write = || -> std::io::Result<File> {
            let mut out = std::io::BufWriter::new(patiently(|| File::create(&new))?);
            for line in std::iter::once(&start).chain(lines.iter().skip(1)) {
                serde_json::to_writer(&mut out, line)?;
                out.write_all(b"\n")?;
            }
            let file = out
                .into_inner()
                .map_err(std::io::IntoInnerError::into_error)?;
            file.sync_all()?;
            Ok(file)
        };
        drop(write().map_err(at(&new))?);
        rename(&new, &path)?;
        Ok(Self {
            id,
            dir,
            files,
            placed,
            set_aside,
            journal: None,
            unsynced: (0, 0),
        })
    }

    fn write(&mut self, line: &Line) -> Result<()> {
        let path = self.dir.join(JOURNAL);
        let mut text = serde_json::to_vec(line).map_err(|e| RelocateError::about(&path, e))?;
        text.push(b'\n');
        let journal = match &mut self.journal {
            Some(file) => file,
            none => none.insert(
                patiently(|| OpenOptions::new().append(true).open(&path)).map_err(at(&path))?,
            ),
        };
        journal.write_all(&text).map_err(at(&path))
    }

    pub(crate) fn sync(&mut self) -> Result<()> {
        self.unsynced = (0, 0);
        match &self.journal {
            Some(file) => file.sync_all().map_err(at(&self.dir.join(JOURNAL))),
            None => Ok(()),
        }
    }

    /// Close the journal until something is written again. Windows renames
    /// no folder while a file in it is open.
    pub(crate) fn close(&mut self) -> Result<()> {
        self.sync()?;
        self.journal = None;
        Ok(())
    }

    fn copied(&mut self, tree: &str, entry: &Entry, sha256: String) -> Result<()> {
        // A name that is no text is copied again by the next attempt.
        let Some(path) = entry.rel.to_str() else {
            return Ok(());
        };
        let line = Line::File {
            tree: tree.into(),
            path: path.into(),
            stamp: entry.stamp(),
            sha256: sha256.clone(),
        };
        self.write(&line)?;
        self.files
            .insert((tree.into(), path.into()), (entry.stamp(), sha256));
        self.unsynced.0 += 1;
        self.unsynced.1 += entry.size();
        if self.unsynced.0 >= SYNC_FILES || self.unsynced.1 >= SYNC_BYTES {
            self.sync()?;
        }
        Ok(())
    }

    /// Say where the copy of `tree` goes, before it goes there.
    pub(crate) fn placing(&mut self, tree: &str, to: &Path, state: String) -> Result<()> {
        // A name that is no text cannot be written down.
        if to.to_str().is_some() {
            self.write(&Line::Placed {
                tree: tree.into(),
                to: to.into(),
                state: state.clone(),
            })?;
            self.sync()?;
        }
        self.placed.insert(
            tree.into(),
            Placed {
                to: to.into(),
                state,
            },
        );
        Ok(())
    }

    pub(crate) fn withdrawn(&mut self, tree: &str) -> Result<()> {
        self.placed.remove(tree);
        self.write(&Line::Withdrawn { tree: tree.into() })?;
        self.sync()
    }

    pub(crate) fn setting_aside(&mut self, to: &Path) -> Result<()> {
        self.write(&Line::SetAside { to: to.into() })?;
        self.sync()?;
        if !self.set_aside.iter().any(|p| p == to) {
            self.set_aside.push(to.into());
        }
        Ok(())
    }
}

/// The lines of the journal in `dir`, up to one that is not whole.
fn read_journal(dir: &Path) -> Vec<Line> {
    // Not read is not found: the copy so far would be left behind.
    let journal = dir.join(JOURNAL);
    let Ok(text) = patiently(|| fs::read(&journal)) else {
        return Vec::new();
    };
    text.split(|b| *b == b'\n')
        .map_while(|line| serde_json::from_slice(line).ok())
        .collect()
}

/// Remove the staging folders of attempts to move `from` to `to`: only
/// folders with this crate's journal for that move. `items` is the folder
/// the projects go to.
pub(crate) fn discard(parent: &Path, items: &Path, from: &str, to: &str) -> Result<()> {
    while let Some(dir) = Staging::find(parent, from, to) {
        let name = dir.file_name().unwrap_or_default().to_os_string();
        let items = items.join(name);
        if exists(&items) {
            remove_tree(&items)?;
        }
        // The journal goes last: without it the rest would not be found.
        prune(&dir, &HashSet::from([PathBuf::from(JOURNAL)]))?;
        remove_tree(&dir)?;
    }
    Ok(())
}

/// What the journal in `dir` says was put in its place, by tree.
pub(crate) fn placed_in(dir: &Path) -> BTreeMap<String, PathBuf> {
    let mut placed = BTreeMap::new();
    for line in read_journal(dir) {
        match line {
            Line::Placed { tree, to, .. } => {
                placed.insert(tree, to);
            }
            Line::Withdrawn { tree } => {
                placed.remove(&tree);
            }
            _ => {}
        }
    }
    placed
}

/// Remove what is in the staging folder `items` and not to be kept.
pub(crate) fn keep_items(items: &Path, keep: impl Fn(&std::ffi::OsStr) -> bool) -> Result<()> {
    if !exists(items) {
        return Ok(());
    }
    for entry in fs::read_dir(items).map_err(at(items))? {
        let entry = entry.map_err(at(items))?;
        let path = entry.path();
        if keep(&entry.file_name()) {
            continue;
        }
        if entry.file_type().map_err(at(&path))?.is_dir() {
            remove_tree(&path)?;
        } else {
            remove_file(&path)?;
        }
    }
    Ok(())
}

fn is_folder(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok_and(|m| m.is_dir())
}

/// Remove a folder of a staging folder. A link in its place goes itself,
/// not what it leads to.
fn remove_tree(dir: &Path) -> Result<()> {
    if !is_folder(dir) {
        return remove_file(dir);
    }
    prune(dir, &HashSet::new())?;
    remove_folder(dir)
}

/// A part of the old folder that is renamed to its place as a whole: the
/// data, or one item of the projects folder.
#[derive(Debug, Clone)]
pub(crate) struct Tree {
    /// `data`, or `projects/<name>`.
    pub(crate) key: String,
    /// Where it is, with every link followed.
    pub(crate) old: PathBuf,
    /// Where it will be, as the app writes it.
    pub(crate) new: PathBuf,
    /// `new` with every link followed.
    pub(crate) real_new: PathBuf,
    /// Where the copy is until then. For an item that an earlier attempt
    /// put in place: `new`.
    pub(crate) stage: PathBuf,
    pub(crate) entries: Vec<Entry>,
    pub(crate) in_place: bool,
}

impl Tree {
    pub(crate) fn bytes(&self) -> u64 {
        self.entries.iter().map(Entry::size).sum()
    }

    pub(crate) fn has_file(&self, rel: &Path) -> bool {
        self.entries
            .iter()
            .any(|e| e.rel == rel && matches!(e.kind, Kind::File { .. }))
    }

    /// One text for everything the scan knows about the tree.
    pub(crate) fn state(&self) -> String {
        let mut h = Sha256::new();
        for e in &self.entries {
            h.update(e.rel.as_os_str().as_encoded_bytes());
            h.update([0]);
            h.update(e.stamp());
            h.update([0]);
        }
        hex::encode(h.finalize())
    }
}

/// Counts bytes for the progress bar, and stops when asked to.
pub(crate) struct Meter<'a> {
    pub(crate) cancel: &'a AtomicBool,
    pub(crate) report: &'a mut dyn FnMut(Progress),
    phase: Phase,
    done: u64,
    total: u64,
    item: String,
    said: u64,
}

impl<'a> Meter<'a> {
    pub(crate) fn new(cancel: &'a AtomicBool, report: &'a mut dyn FnMut(Progress)) -> Self {
        Self {
            cancel,
            report,
            phase: Phase::Checking,
            done: 0,
            total: 0,
            item: String::new(),
            said: 0,
        }
    }

    pub(crate) fn begin(&mut self, phase: Phase, total: u64) {
        (self.phase, self.done, self.total, self.said) = (phase, 0, total, 0);
        self.item.clear();
        self.say();
    }

    pub(crate) fn item(&mut self, item: impl Into<String>) {
        self.item = item.into();
        self.say();
    }

    fn add(&mut self, bytes: u64) {
        const STEP: u64 = 4 * 1024 * 1024;
        self.done += bytes;
        if self.done - self.said >= STEP {
            self.say();
        }
    }

    fn say(&mut self) {
        self.said = self.done;
        (self.report)(Progress {
            phase: self.phase,
            done_bytes: self.done.min(self.total),
            total_bytes: self.total,
            item: self.item.clone(),
        });
    }

    pub(crate) fn check(&self) -> Result<()> {
        if self.cancel.load(Ordering::Relaxed) {
            Err(RelocateError::Cancelled)
        } else {
            Ok(())
        }
    }
}

/// Bring the staging folders in line with the trees. What the journal says
/// was copied, and is still the same on both sides, is kept.
pub(crate) fn copy(
    trees: &[Tree],
    staging: &mut Staging,
    map: &PathMap,
    meter: &mut Meter<'_>,
) -> Result<()> {
    let waiting = || trees.iter().filter(|t| !t.in_place);
    meter.begin(Phase::Copying, waiting().map(Tree::bytes).sum());
    for tree in waiting() {
        let outcome = copy_tree(tree, staging, map, meter);
        if outcome.is_err() {
            // What is there helps the next attempt.
            let _ = staging.sync();
        }
        outcome?;
    }
    staging.sync()
}

fn copy_tree(
    tree: &Tree,
    staging: &mut Staging,
    map: &PathMap,
    meter: &mut Meter<'_>,
) -> Result<()> {
    let mut wanted: HashSet<PathBuf> = tree
        .entries
        .iter()
        .filter(|e| !matches!(e.kind, Kind::Link(_)))
        .map(|e| e.rel.clone())
        .collect();
    if tree.stage == staging.dir {
        wanted.insert(JOURNAL.into());
    }
    // Never through a link: the stage of a project that is one leads to the
    // user's own files.
    if is_folder(&tree.stage) {
        prune(&tree.stage, &wanted)?;
    }
    let shown = if tree.key == "data" { "" } else { &tree.key };
    for entry in &tree.entries {
        meter.check()?;
        let to = below(&tree.stage, &entry.rel);
        // Of another kind than in the last attempt.
        if let Ok(there) = fs::symlink_metadata(&to) {
            let is_dir = matches!(entry.kind, Kind::Dir);
            if there.is_dir() && !is_dir {
                remove_tree(&to)?;
            } else if !there.is_dir() && (is_dir || !there.is_file()) {
                remove_file(&to)?;
            }
        }
        match &entry.kind {
            Kind::Dir => {
                if !to.is_dir() {
                    make_dir(&to).map_err(at(&to))?;
                }
                set_dir_mode(&to, entry.mode, entry.rel.as_os_str().is_empty())?;
            }
            Kind::Link(target) => {
                let from = below(&tree.old, &entry.rel);
                make_link(tree, &from, target, &to, map)?;
            }
            Kind::File { size, .. } => {
                meter.item(below(Path::new(shown), &entry.rel).display().to_string());
                if is_kept(tree, entry, &to, staging, meter.cancel)? {
                    meter.add(*size);
                } else {
                    if exists(&to) {
                        remove_file(&to)?;
                    }
                    let from = below(&tree.old, &entry.rel);
                    let sha256 = copy_file(&from, &to, entry, meter)?;
                    staging.copied(&tree.key, entry, sha256)?;
                    fail::point("copied")?;
                }
            }
        }
    }
    Ok(())
}

/// Remove what is in a staging folder and not `wanted`.
fn prune(stage: &Path, wanted: &HashSet<PathBuf>) -> Result<()> {
    let walk = walkdir::WalkDir::new(stage)
        .min_depth(1)
        .follow_links(false)
        .follow_root_links(false)
        .contents_first(true);
    for entry in walk {
        let entry = entry.map_err(|e| RelocateError::io(stage, e.into()))?;
        let path = entry.path();
        if wanted.contains(path.strip_prefix(stage).unwrap_or(path)) {
            continue;
        }
        if entry.file_type().is_dir() {
            remove_folder(path)?;
        } else {
            remove_file(path)?;
        }
    }
    Ok(())
}

/// Whether the file was copied before: its original has not changed since,
/// and the copy is whole.
fn is_kept(
    tree: &Tree,
    entry: &Entry,
    copy: &Path,
    staging: &Staging,
    cancel: &AtomicBool,
) -> Result<bool> {
    let Some((stamp, sha256)) = recorded(staging, tree, entry) else {
        return Ok(false);
    };
    if *stamp != entry.stamp() || !fs::symlink_metadata(copy).is_ok_and(|m| m.is_file()) {
        return Ok(false);
    }
    Ok(hash(copy, cancel, &mut |_| {})? == *sha256 && has_times(copy, entry)?)
}

fn recorded<'a>(staging: &'a Staging, tree: &Tree, entry: &Entry) -> Option<&'a (String, String)> {
    let path = entry.rel.to_str()?;
    staging.files.get(&(tree.key.clone(), path.to_string()))
}

fn make_dir(dir: &Path) -> std::io::Result<()> {
    let builder = fs::DirBuilder::new();
    #[cfg(unix)]
    let builder = {
        use std::os::unix::fs::DirBuilderExt;
        let mut b = builder;
        b.mode(0o700);
        b
    };
    builder.create(dir)
}

/// The folder's own permissions, except that the user can always work in
/// it. The top of a tree is for the user alone: it was in a folder nobody
/// else could open.
fn set_dir_mode(dir: &Path, mode: u32, top: bool) -> Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = if top { 0o700 } else { mode | 0o700 };
        fs::set_permissions(dir, fs::Permissions::from_mode(mode)).map_err(at(dir))?;
    }
    #[cfg(not(unix))]
    let _ = (dir, mode, top);
    Ok(())
}

const CHUNK: usize = 1024 * 1024;

/// Copy a file with its permissions and time, onto the disk. Returns the
/// SHA-256 of what was read.
fn copy_file(from: &Path, to: &Path, entry: &Entry, meter: &mut Meter<'_>) -> Result<String> {
    let mut source = patiently(|| fs_guard::open_regular_nofollow(from)).map_err(at(from))?;
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut copy = patiently(|| options.open(to)).map_err(at(to))?;
    let mut h = Sha256::new();
    let mut buffer = vec![0; CHUNK.min(usize::try_from(entry.size()).unwrap_or(CHUNK) + 1)];
    loop {
        meter.check()?;
        let n = match source.read(&mut buffer) {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(RelocateError::io(from, e)),
        };
        h.update(&buffer[..n]);
        copy.write_all(&buffer[..n]).map_err(at(to))?;
        meter.add(n as u64);
    }
    if let Kind::File { modified, .. } = &entry.kind {
        // Schedules that wait for files know them by this time: without it
        // every file would arrive again and start runs.
        copy.set_times(fs::FileTimes::new().set_modified(*modified))
            .map_err(at(to))?;
    }
    set_file_mode(&copy, entry).map_err(at(to))?;
    copy.sync_all().map_err(at(to))?;
    drop(copy);
    if !has_times(to, entry)? {
        return Err(RelocateError::about(
            to,
            "this disk does not keep the exact time of a file",
        ));
    }
    Ok(hex::encode(h.finalize()))
}

fn set_file_mode(copy: &File, entry: &Entry) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        // An item that is a file was in a folder nobody else could open.
        let mask = if entry.rel.as_os_str().is_empty() {
            0o700
        } else {
            0o777
        };
        copy.set_permissions(fs::Permissions::from_mode(entry.mode & mask))
    }
    #[cfg(not(unix))]
    {
        let mut p = copy.metadata()?.permissions();
        p.set_readonly(entry.mode & 0o200 == 0);
        copy.set_permissions(p)
    }
}

/// Whether the copy has the original's time, to the millisecond (as far as
/// anything in the app looks at it).
fn has_times(copy: &Path, entry: &Entry) -> Result<bool> {
    let Kind::File { modified, .. } = &entry.kind else {
        return Ok(true);
    };
    let there = fs::metadata(copy)
        .and_then(|m| m.modified())
        .map_err(at(copy))?;
    let millis = |t: &std::time::SystemTime| match t.duration_since(std::time::UNIX_EPOCH) {
        Ok(d) => d.as_millis() as i128,
        Err(e) => -(e.duration().as_millis() as i128),
    };
    Ok(millis(&there) == millis(modified))
}

pub(crate) fn hash(path: &Path, cancel: &AtomicBool, read: &mut dyn FnMut(u64)) -> Result<String> {
    let mut file = patiently(|| fs_guard::open_regular_nofollow(path)).map_err(at(path))?;
    let mut h = Sha256::new();
    let mut buffer = vec![0; CHUNK];
    loop {
        if cancel.load(Ordering::Relaxed) {
            return Err(RelocateError::Cancelled);
        }
        match file.read(&mut buffer) {
            Ok(0) => return Ok(hex::encode(h.finalize())),
            Ok(n) => {
                h.update(&buffer[..n]);
                read(n as u64);
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            Err(e) => return Err(RelocateError::io(path, e)),
        }
    }
}

/// Make the link `from` again as `to`. It leads where the original leads,
/// or to the new place of that.
fn make_link(tree: &Tree, from: &Path, target: &Path, to: &Path, map: &PathMap) -> Result<()> {
    let new = for_programs(&link_target(tree, from, target, map));
    if exists(to) {
        remove_file(to)?;
    }
    #[cfg(unix)]
    let made = std::os::unix::fs::symlink(&new, to);
    #[cfg(windows)]
    let made = {
        use std::os::windows::fs::{FileTypeExt, symlink_dir, symlink_file};
        // Asked of the link, not of what it leads to, which may be on a
        // disk that is not there now. A junction is one to a folder.
        let kind = fs::symlink_metadata(from).map_err(at(from))?.file_type();
        if kind.is_symlink_dir() {
            symlink_dir(&new, to)
        } else {
            symlink_file(&new, to)
        }
    };
    made.map_err(at(to))
}

/// Windows lets not everyone make links. Say so before gigabytes are
/// copied: what the old folder has as links must be links again. `projects`:
/// they are copied too.
pub(crate) fn check_links(source: &Source, projects: bool, staging: &Path) -> Result<()> {
    #[cfg(windows)]
    {
        const NOT_ALLOWED: i32 = 1314;
        let first = |entries: &[Entry]| {
            let link = entries.iter().find(|e| matches!(e.kind, Kind::Link(_)));
            link.map(|e| e.rel.clone())
        };
        let in_projects = || {
            source.items.iter().find_map(|(name, entries)| {
                first(entries).map(|rel| below(&Path::new(crate::scan::PROJECTS).join(name), &rel))
            })
        };
        let link = first(&source.data).or_else(|| projects.then(in_projects).flatten());
        let Some(link) = link else {
            return Ok(());
        };
        let probe = staging.join(".link");
        // Of an attempt that was killed here.
        if exists(&probe) {
            remove_file(&probe)?;
        }
        let made = std::os::windows::fs::symlink_file("nowhere", &probe);
        if exists(&probe) {
            remove_file(&probe)?;
        }
        match made {
            Err(e) if e.raw_os_error() == Some(NOT_ALLOWED) => {
                return Err(RelocateError::Refused(format!(
                    "{} in the old folder is a link, and Windows does not let you make links. Turn \
                     on Developer Mode in the settings of Windows, or start handuFORGE once as an \
                     administrator",
                    link.display()
                )));
            }
            made => made.map_err(at(&probe))?,
        }
    }
    #[cfg(not(windows))]
    let _ = (source, projects, staging);
    Ok(())
}

fn link_target(tree: &Tree, from: &Path, target: &Path, map: &PathMap) -> PathBuf {
    let moved = |p: &Path| p.to_str().and_then(|p| map.map(p)).map(PathBuf::from);
    if target.is_absolute() {
        return moved(target).unwrap_or_else(|| target.to_path_buf());
    }
    // Relative: the same text is right as long as both ends move together.
    let mut leads_to = from.parent().unwrap_or(from).to_path_buf();
    for part in target.components() {
        match part {
            std::path::Component::ParentDir => {
                leads_to.pop();
            }
            std::path::Component::CurDir => {}
            part => leads_to.push(part),
        }
    }
    let together = match leads_to.strip_prefix(&tree.old) {
        Ok(rel) => tree.key != "data" || !rel.starts_with(crate::scan::PROJECTS),
        Err(_) => false,
    };
    if together {
        target.to_path_buf()
    } else {
        moved(&leads_to).unwrap_or(leads_to)
    }
}

/// Read every copy again from the disk and compare it with what was read
/// from the original.
pub(crate) fn verify(trees: &[Tree], staging: &Staging, meter: &mut Meter<'_>) -> Result<()> {
    let waiting = || trees.iter().filter(|t| !t.in_place);
    meter.begin(Phase::Verifying, waiting().map(Tree::bytes).sum());
    for tree in waiting() {
        for entry in &tree.entries {
            if !matches!(entry.kind, Kind::File { .. }) {
                continue;
            }
            let copy = below(&tree.stage, &entry.rel);
            let cancel = meter.cancel;
            let now = hash(&copy, cancel, &mut |n| meter.add(n))?;
            let expected = match recorded(staging, tree, entry) {
                Some((_, sha256)) => sha256.clone(),
                None => hash(&below(&tree.old, &entry.rel), cancel, &mut |_| {})?,
            };
            if now != expected {
                let original = plain(&below(&tree.old, &entry.rel));
                return Err(RelocateError::NotTheSame(original));
            }
        }
    }
    Ok(())
}

/// Make the names in every staging folder last.
pub(crate) fn sync_folders(trees: &[Tree]) -> Result<()> {
    for tree in trees.iter().filter(|t| !t.in_place) {
        for entry in tree.entries.iter().filter(|e| e.kind == Kind::Dir) {
            sync_dir(&below(&tree.stage, &entry.rel))?;
        }
        if tree.key == "data" {
            sync_dir(&tree.stage)?;
        }
    }
    Ok(())
}
