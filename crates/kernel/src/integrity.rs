//! Whether the bundled Python is unchanged since it was packaged
//! (ADR-0065). `scripts/package/python_manifest.py` writes a manifest of
//! every file and link into the runtime's folder; here the folder is
//! compared with it.
//!
//! This finds damage and accidental changes. It is no protection against
//! someone who can write to the installation: they could change the
//! manifest, and the app, too.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};

use hds_core::fs_guard;
use parking_lot::Mutex;
use serde::Deserialize;
use sha2::{Digest, Sha256};

use crate::error::{KernelError, KernelResult};
use crate::process::CancelToken;

/// The manifest's name in the runtime's folder. It does not list itself.
pub const MANIFEST: &str = "hds-manifest.json";
const SCHEMA: u32 = 1;
/// The bundled runtime's manifest is about 3 MB.
const MAX_MANIFEST: u64 = 64 * 1024 * 1024;
/// The most names kept for each kind of damage; the totals count them all.
pub const MAX_NAMES: usize = 50;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Integrity {
    /// The folder does not exist.
    NotBundled,
    /// There is nothing to compare with (a developer build, or a bundle
    /// made before 0.3).
    NoManifest,
    /// Unchanged since packaging, as far as the check looked. `id` names
    /// the runtime's contents.
    Ok {
        id: String,
    },
    Changed(Damage),
}

/// How a runtime differs from its manifest. Names are relative to its
/// folder, with `/`; each list holds at most [`MAX_NAMES`].
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Damage {
    pub missing: Vec<String>,
    pub missing_total: usize,
    pub changed: Vec<String>,
    pub changed_total: usize,
    /// Files the manifest does not name, those Python runs at every start
    /// (see [`Damage::blocks_kernels`]) first.
    pub added: Vec<String>,
    pub added_total: usize,
}

impl Damage {
    /// Whether kernels are refused: a packaged file is missing or changed,
    /// or a file was added that Python reads at every start. Other added
    /// files are only worth a warning.
    pub fn blocks_kernels(&self) -> bool {
        self.missing_total > 0
            || self.changed_total > 0
            || self.added.first().is_some_and(|p| runs_at_start(p))
    }

    /// One damaged file and what happened to it, for a message.
    fn example<'a>(&'a self) -> Option<(&'a str, &'static str)> {
        let of = |list: &'a [String], what| Some((list.first()?.as_str(), what));
        of(&self.missing, "missing")
            .or_else(|| of(&self.changed, "changed"))
            .or_else(|| of(&self.added, "not part of it"))
    }
}

#[derive(Deserialize)]
pub(crate) struct Manifest {
    schema: u32,
    pub(crate) id: String,
    /// Size and SHA-256 of each file.
    pub(crate) files: BTreeMap<String, (u64, String)>,
    /// Target of each link, as written.
    pub(crate) links: BTreeMap<String, String>,
}

impl Manifest {
    /// The manifest of the runtime `dir`; `None` when there is none that
    /// can be used.
    pub(crate) fn read(dir: &Path) -> Option<Self> {
        fs_guard::open_regular_nofollow(&dir.join(MANIFEST))
            .and_then(|f| fs_guard::read_bounded(f, MAX_MANIFEST))
            .ok()
            .flatten()
            .and_then(|b| serde_json::from_slice::<Manifest>(&b).ok())
            .filter(Manifest::is_sound)
    }

    pub(crate) fn bytes(&self) -> u64 {
        self.files.values().map(|(size, _)| size).sum()
    }

    /// The SHA-256 over one line per entry: files in the order of their
    /// paths, then links. `python_manifest.py` computes the same.
    fn computed_id(&self) -> String {
        let mut h = Sha256::new();
        for (path, (size, sha)) in &self.files {
            h.update(format!("file\t{path}\t{size}\t{sha}\n"));
        }
        for (path, to) in &self.links {
            h.update(format!("link\t{path}\t{to}\n"));
        }
        hex::encode(h.finalize())
    }

    fn is_sound(&self) -> bool {
        self.schema == SCHEMA
            && !self.files.is_empty()
            && self
                .files
                .keys()
                .chain(self.links.keys())
                .all(|p| fs_guard::is_plain_relative(p, cfg!(windows)))
            && self.id == self.computed_id()
    }
}

/// The id in the manifest of the runtime `dir`. Read again only when the
/// file has changed: it is large, and every environment asks for it.
pub(crate) fn id(dir: &Path) -> Option<String> {
    type Seen = (std::time::SystemTime, u64, Option<String>);
    static SEEN: Mutex<BTreeMap<PathBuf, Seen>> = Mutex::new(BTreeMap::new());
    let meta = fs::symlink_metadata(dir.join(MANIFEST)).ok()?;
    let stamp = (meta.modified().ok()?, meta.len());
    let mut seen = SEEN.lock();
    if let Some((time, len, id)) = seen.get(dir)
        && (*time, *len) == stamp
    {
        return id.clone();
    }
    let id = Manifest::read(dir).map(|m| m.id);
    seen.insert(dir.to_path_buf(), (stamp.0, stamp.1, id.clone()));
    id
}

enum Found {
    File(u64),
    Link(String),
    Other,
}

/// Every file and link below `dir`, no link followed. What cannot be read
/// is left out and so counts as missing.
fn walk(dir: &Path) -> BTreeMap<String, Found> {
    let mut out = BTreeMap::new();
    let mut open = vec![(dir.to_path_buf(), String::new())];
    while let Some((folder, prefix)) = open.pop() {
        let Ok(entries) = fs::read_dir(&folder) else {
            continue;
        };
        for entry in entries.flatten() {
            let rel = format!("{prefix}{}", entry.file_name().to_string_lossy());
            // Not followed: this describes a link itself.
            let Ok(meta) = entry.metadata() else {
                continue;
            };
            let found = if meta.is_symlink() {
                let to = fs::read_link(entry.path()).unwrap_or_default();
                Found::Link(to.to_string_lossy().into_owned())
            } else if meta.is_dir() {
                open.push((entry.path(), format!("{rel}/")));
                continue;
            } else if meta.is_file() {
                Found::File(meta.len())
            } else {
                Found::Other
            };
            out.insert(rel, found);
        }
    }
    out.remove(MANIFEST);
    out
}

/// Whether Python reads this file at every start, so that adding it changes
/// what every kernel does: `.pth` files, the two customisation modules in
/// any form, the files that set the import path, and the archive that is
/// searched before the standard library.
fn runs_at_start(rel: &str) -> bool {
    let rel = rel.to_ascii_lowercase();
    let name = rel.rsplit('/').next().unwrap_or_default();
    let customises = |part: &str| {
        matches!(
            part.split('.').next(),
            Some("sitecustomize" | "usercustomize")
        )
    };
    name.ends_with(".pth")
        || name.ends_with("._pth")
        || name == "pyvenv.cfg"
        || (name.starts_with("python3") && name.ends_with(".zip"))
        || rel.split('/').any(customises)
}

/// The files whose contents even the quick check reads: what runs at every
/// start, the interpreter and its library, and the kernel's launcher.
fn is_critical(rel: &str) -> bool {
    let lower = rel.to_ascii_lowercase();
    let name = lower.rsplit('/').next().unwrap_or_default();
    let interpreter = (lower.starts_with("bin/python3") && !name.ends_with("-config"))
        || (!lower.contains('/')
            && name.starts_with("python")
            && (name.ends_with(".exe") || name.ends_with(".dll")));
    interpreter
        || name.starts_with("libpython")
        || name.split('.').next() == Some("ipykernel_launcher")
        || runs_at_start(rel)
}

/// `None` when cancelled. `read` is told the bytes of each block.
fn sha256(path: &Path, cancel: &CancelToken, read: &mut dyn FnMut(u64)) -> Option<Option<String>> {
    let Ok(mut file) = fs_guard::open_regular_nofollow(path) else {
        return Some(None);
    };
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 256 * 1024];
    loop {
        if cancel.is_cancelled() {
            return None;
        }
        match file.read(&mut buf) {
            Ok(0) => return Some(Some(hex::encode(h.finalize()))),
            Ok(n) => {
                h.update(&buf[..n]);
                read(n as u64);
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            Err(_) => return Some(None),
        }
    }
}

fn capped(mut names: Vec<String>) -> (Vec<String>, usize) {
    let total = names.len();
    names.truncate(MAX_NAMES);
    (names, total)
}

/// Compare `dir` with its manifest, reading the files `hashed` picks.
/// `None` when cancelled.
fn compare(
    dir: &Path,
    hashed: impl Fn(&str) -> bool,
    cancel: &CancelToken,
    progress: &mut dyn FnMut(u64, u64),
) -> Option<Integrity> {
    if !dir.is_dir() {
        return Some(Integrity::NotBundled);
    }
    let file = dir.join(MANIFEST);
    match fs::symlink_metadata(&file) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Some(Integrity::NoManifest);
        }
        _ => {}
    }
    let Some(manifest) = Manifest::read(dir) else {
        return Some(Integrity::Changed(Damage {
            changed: vec![MANIFEST.into()],
            changed_total: 1,
            ..Default::default()
        }));
    };

    let mut found = walk(dir);
    let total: u64 = manifest
        .files
        .iter()
        .filter(|(p, _)| hashed(p))
        .map(|(_, (size, _))| size)
        .sum();
    let mut done = 0;
    let (mut missing, mut changed) = (Vec::new(), Vec::new());
    for (path, (size, sha)) in &manifest.files {
        if cancel.is_cancelled() {
            return None;
        }
        match found.remove(path) {
            None => missing.push(path.clone()),
            Some(Found::File(n)) if n == *size => {
                if hashed(path)
                    && sha256(&dir.join(path), cancel, &mut |n| {
                        done += n;
                        progress(done, total);
                    })?
                    .as_ref()
                        != Some(sha)
                {
                    changed.push(path.clone());
                }
            }
            Some(_) => changed.push(path.clone()),
        }
    }
    for (path, to) in &manifest.links {
        match found.remove(path) {
            None => missing.push(path.clone()),
            Some(Found::Link(t)) if t == *to => {}
            Some(_) => changed.push(path.clone()),
        }
    }
    if missing.is_empty() && changed.is_empty() && found.is_empty() {
        return Some(Integrity::Ok { id: manifest.id });
    }
    let mut added: Vec<String> = found.into_keys().collect();
    added.sort_by_key(|p| !runs_at_start(p));
    let (missing, missing_total) = capped(missing);
    let (changed, changed_total) = capped(changed);
    let (added, added_total) = capped(added);
    Some(Integrity::Changed(Damage {
        missing,
        missing_total,
        changed,
        changed_total,
        added,
        added_total,
    }))
}

/// Compare names, sizes and link targets, and the contents of the files
/// that matter most (see [`is_critical`]).
pub fn quick(dir: &Path) -> Integrity {
    // The token is never cancelled, so there is always an answer.
    compare(dir, is_critical, &CancelToken::default(), &mut |_, _| {})
        .unwrap_or(Integrity::NoManifest)
}

/// Compare everything, contents included. `progress` is told the bytes
/// read and their total.
pub fn full(
    dir: &Path,
    cancel: &CancelToken,
    progress: &mut dyn FnMut(u64, u64),
) -> KernelResult<Integrity> {
    compare(dir, |_| true, cancel, progress).ok_or(KernelError::Cancelled)
}

/// Refuse a kernel on the protected runtime `dir` when it is damaged. A
/// good result is kept for as long as the process runs; damage is looked at
/// again each time, so a repaired installation works at once.
pub(crate) fn before_kernel(dir: &Path) -> KernelResult<()> {
    static GOOD: Mutex<BTreeSet<PathBuf>> = Mutex::new(BTreeSet::new());
    // Held during the check: kernels that start together wait for one.
    let mut good = GOOD.lock();
    if good.contains(dir) {
        return Ok(());
    }
    if let Integrity::Changed(damage) = quick(dir)
        && damage.blocks_kernels()
        && let Some((file, what)) = damage.example()
    {
        return Err(KernelError::Start(format!(
            "the Python that came with handuFORGE is damaged ({file} is {what}). Reinstall \
             handuFORGE, or choose another Python"
        )));
    }
    good.insert(dir.to_path_buf());
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write(dir: &Path, rel: &str, text: &str) {
        let p = dir.join(rel);
        fs::create_dir_all(p.parent().expect("parent")).expect("folder");
        fs::write(p, text).expect("write");
    }

    fn sha(text: &str) -> String {
        hex::encode(Sha256::digest(text))
    }

    /// Write a manifest for what is in `dir` now.
    fn seal(dir: &Path) -> String {
        let (mut files, mut links) = (BTreeMap::new(), BTreeMap::new());
        for (rel, found) in walk(dir) {
            match found {
                Found::File(n) => {
                    let text = fs::read_to_string(dir.join(&rel)).expect("read");
                    files.insert(rel, (n, sha(&text)));
                }
                Found::Link(to) => {
                    links.insert(rel, to);
                }
                Found::Other => panic!("{rel}"),
            }
        }
        let mut m = Manifest {
            schema: SCHEMA,
            id: String::new(),
            files,
            links,
        };
        m.id = m.computed_id();
        let json = serde_json::json!({
            "schema": m.schema, "id": m.id, "python": "3.12.0", "platform": "test",
            "files": m.files, "links": m.links,
        });
        fs::write(dir.join(MANIFEST), json.to_string()).expect("manifest");
        m.id
    }

    fn runtime() -> (tempfile::TempDir, String) {
        let dir = tempfile::tempdir().expect("tempdir");
        let d = dir.path();
        write(d, "bin/python3.12", "interpreter");
        write(d, "lib/libpython3.12.so.1.0", "library");
        write(d, "lib/python3.12/os.py", "import sys");
        write(
            d,
            "lib/python3.12/site-packages/ipykernel_launcher.py",
            "go",
        );
        write(d, "lib/python3.12/site-packages/a/b.py", "b = 1");
        #[cfg(unix)]
        std::os::unix::fs::symlink("python3.12", d.join("bin/python3")).expect("link");
        let id = seal(d);
        (dir, id)
    }

    fn damage(i: Integrity) -> Damage {
        match i {
            Integrity::Changed(d) => d,
            other => panic!("expected damage, got {other:?}"),
        }
    }

    fn full_now(dir: &Path) -> Integrity {
        full(dir, &CancelToken::new(), &mut |_, _| {}).expect("not cancelled")
    }

    #[test]
    fn an_unchanged_runtime_matches_its_manifest() {
        let (dir, id) = runtime();
        assert_eq!(quick(dir.path()), Integrity::Ok { id: id.clone() });
        let mut seen = Vec::new();
        let r = full(dir.path(), &CancelToken::new(), &mut |done, total| {
            seen.push((done, total));
        });
        assert_eq!(r.expect("done"), Integrity::Ok { id });
        let total = ("interpreter".len() + "library".len() + "import sys".len() + 2 + 5) as u64;
        assert_eq!(seen.last(), Some(&(total, total)));
        before_kernel(dir.path()).expect("kernels start");
    }

    #[test]
    fn missing_and_resized_files_refuse_kernels() {
        let (dir, _) = runtime();
        fs::remove_file(dir.path().join("lib/python3.12/os.py")).expect("rm");
        write(dir.path(), "lib/python3.12/site-packages/a/b.py", "b = 10");
        let d = damage(quick(dir.path()));
        assert_eq!(d.missing, ["lib/python3.12/os.py"]);
        assert_eq!(d.changed, ["lib/python3.12/site-packages/a/b.py"]);
        assert!(d.blocks_kernels());
        let e = before_kernel(dir.path()).expect_err("refused").to_string();
        assert!(
            e.contains("lib/python3.12/os.py is missing") && e.contains("Reinstall handuFORGE"),
            "{e}"
        );
        // Repaired, it works at once.
        write(dir.path(), "lib/python3.12/os.py", "import sys");
        write(dir.path(), "lib/python3.12/site-packages/a/b.py", "b = 1");
        before_kernel(dir.path()).expect("repaired");
    }

    #[test]
    fn a_change_of_the_same_size_is_found_where_it_matters_and_by_the_full_check() {
        for file in [
            "bin/python3.12",
            "lib/libpython3.12.so.1.0",
            "lib/python3.12/site-packages/ipykernel_launcher.py",
        ] {
            let (dir, _) = runtime();
            let p = dir.path().join(file);
            let len = fs::read(&p).expect("read").len();
            fs::write(&p, "x".repeat(len)).expect("write");
            let d = damage(quick(dir.path()));
            assert_eq!(d.changed, [file]);
            assert!(d.blocks_kernels());
        }
        let (dir, _) = runtime();
        write(dir.path(), "lib/python3.12/site-packages/a/b.py", "b = 2");
        assert!(matches!(quick(dir.path()), Integrity::Ok { .. }));
        let d = damage(full_now(dir.path()));
        assert_eq!(d.changed, ["lib/python3.12/site-packages/a/b.py"]);
    }

    #[cfg(unix)]
    #[test]
    fn links_are_compared_and_not_followed() {
        use std::os::unix::fs::symlink;
        let (dir, _) = runtime();
        let link = dir.path().join("bin/python3");
        fs::remove_file(&link).expect("rm");
        symlink("/usr/bin/python3", &link).expect("link");
        assert_eq!(damage(quick(dir.path())).changed, ["bin/python3"]);
        // A file replaced by a link to a copy of it is a change as well.
        let (dir, _) = runtime();
        let file = dir.path().join("bin/python3.12");
        let copy = tempfile::NamedTempFile::new().expect("temp");
        fs::copy(&file, copy.path()).expect("copy");
        fs::remove_file(&file).expect("rm");
        symlink(copy.path(), &file).expect("link");
        assert_eq!(damage(quick(dir.path())).changed, ["bin/python3.12"]);
    }

    #[test]
    fn added_files_are_a_warning_unless_python_runs_them_at_start() {
        let (dir, _) = runtime();
        for i in 0..60 {
            write(dir.path(), &format!("lib/python3.12/extra{i}.py"), "");
        }
        let d = damage(quick(dir.path()));
        assert_eq!((d.added.len(), d.added_total), (MAX_NAMES, 60));
        assert!(!d.blocks_kernels());
        before_kernel(dir.path()).expect("only a warning");

        for file in [
            "lib/python3.12/site-packages/zz.pth",
            "lib/python3.12/site-packages/sitecustomize.py",
            "lib/python3.12/usercustomize/__init__.py",
            "lib/python312.zip",
            "pyvenv.cfg",
            "bin/python312._pth",
        ] {
            let (dir, _) = runtime();
            for i in 0..60 {
                write(dir.path(), &format!("bin/extra{i}.py"), "");
            }
            write(dir.path(), file, "import os");
            let d = damage(quick(dir.path()));
            assert_eq!(d.added[0], file, "named first");
            assert!(d.blocks_kernels(), "{file}");
            let e = before_kernel(dir.path()).expect_err("refused").to_string();
            assert!(e.contains(file), "{e}");
        }
    }

    #[test]
    fn without_a_manifest_there_is_nothing_to_compare() {
        let (dir, _) = runtime();
        assert_eq!(quick(&dir.path().join("none")), Integrity::NotBundled);
        fs::remove_file(dir.path().join(MANIFEST)).expect("rm");
        assert_eq!(quick(dir.path()), Integrity::NoManifest);
        assert_eq!(full_now(dir.path()), Integrity::NoManifest);
        before_kernel(dir.path()).expect("kernels start");
    }

    #[test]
    fn a_damaged_manifest_is_damage() {
        let (dir, id) = runtime();
        let file = dir.path().join(MANIFEST);
        let text = fs::read_to_string(&file).expect("read");
        for bad in [
            String::new(),
            text[..text.len() / 2].to_string(),
            text.replace("\"schema\":1", "\"schema\":2"),
            // An entry changed without its id, and a path that leads out.
            text.replace(&sha("import sys"), &sha("import os")),
            text.replace("lib/python3.12/os.py", "../python3.12/os.py"),
        ] {
            assert_ne!(bad, text);
            fs::write(&file, bad).expect("write");
            let d = damage(quick(dir.path()));
            assert_eq!(d.changed, [MANIFEST]);
            assert!(d.blocks_kernels());
        }
        fs::write(&file, text).expect("write");
        assert_eq!(quick(dir.path()), Integrity::Ok { id });
    }

    #[test]
    fn the_full_check_can_be_cancelled() {
        let (dir, _) = runtime();
        let cancel = CancelToken::new();
        let stop = cancel.clone();
        let r = full(dir.path(), &cancel, &mut |_, _| stop.cancel());
        assert!(matches!(r, Err(KernelError::Cancelled)), "{r:?}");
    }
}
