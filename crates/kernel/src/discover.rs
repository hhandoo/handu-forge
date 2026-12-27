//! Finding the Pythons on this computer, when a person asks for it. Only
//! fixed places are looked at, the disk is not searched.
//!
//! Describing a Python runs it. So nothing is run that another user could
//! have put there, that is named by a relative path, or that belongs to the
//! open project.

use std::collections::BTreeSet;
use std::ffi::OsStr;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use parking_lot::Mutex;

use crate::process::CancelToken;
use crate::python::{self, PythonInfo};

/// Who put a Python where it was found.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Origin {
    /// It came with the app.
    Bundled,
    /// The person chose it before.
    Chosen,
    /// A folder on `PATH`.
    Path,
    System,
    Homebrew,
    /// The installer from python.org.
    PythonOrg,
    Pyenv,
    Uv,
    Conda,
}

#[derive(Debug, Clone)]
pub struct Candidate {
    pub path: PathBuf,
    pub origin: Origin,
    /// What it says about itself, or why it cannot be used.
    pub info: Result<PythonInfo, String>,
}

/// Where to look.
#[derive(Debug, Clone, Default)]
pub struct Search {
    /// The person's home folder.
    pub home: PathBuf,
    /// Pythons the app knows already; they come first.
    pub known: Vec<(PathBuf, Origin)>,
    /// Folders nothing is run from: the open project.
    pub exclude: Vec<PathBuf>,
}

/// The most Pythons that are run.
const MAX_CANDIDATES: usize = 40;
const AT_A_TIME: usize = 4;
const LIMIT: Duration = Duration::from_secs(10);
/// The most folders of versions looked at in one place.
const MAX_VERSIONS: usize = 100;

/// The Pythons on this computer, in a fixed order. When `cancel` is set the
/// ones found so far are returned.
pub fn discover(search: &Search, cancel: &CancelToken) -> Vec<Candidate> {
    let path = std::env::var_os("PATH").unwrap_or_default();
    let found = candidates(search, &path);
    let next = AtomicUsize::new(0);
    let answers = Mutex::new(Vec::new());
    std::thread::scope(|s| {
        for _ in 0..AT_A_TIME.min(found.len()) {
            s.spawn(|| {
                loop {
                    let i = next.fetch_add(1, Ordering::Relaxed);
                    let Some((path, origin)) = found.get(i) else {
                        return;
                    };
                    if cancel.is_cancelled() {
                        return;
                    }
                    let info = python::probe_within(path, LIMIT, cancel).map_err(|e| e.to_string());
                    if cancel.is_cancelled() {
                        return;
                    }
                    let candidate = Candidate {
                        path: path.clone(),
                        origin: *origin,
                        info,
                    };
                    answers.lock().push((i, candidate));
                }
            });
        }
    });
    let mut answers = answers.into_inner();
    answers.sort_by_key(|(i, _)| *i);
    // A small program that starts another Python (as pyenv puts on `PATH`)
    // is not one more.
    let mut seen = BTreeSet::new();
    answers.retain(|(_, c)| {
        let real = |i: &PythonInfo| fs::canonicalize(&i.base_executable).ok();
        let Some(real) = c.info.as_ref().ok().and_then(real) else {
            return true;
        };
        seen.insert(real) || c.origin != Origin::Path
    });
    answers.into_iter().map(|(_, c)| c).collect()
}

/// The programs to run, each once, in the order of the places.
fn candidates(search: &Search, path: &OsStr) -> Vec<(PathBuf, Origin)> {
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    let exclude: Vec<PathBuf> = search
        .exclude
        .iter()
        .filter_map(|p| fs::canonicalize(p).ok())
        .collect();
    let known = search.known.iter().cloned();
    for (program, origin) in known.chain(places(&search.home, path)) {
        if out.len() == MAX_CANDIDATES {
            break;
        }
        let Ok(real) = fs::canonicalize(&program) else {
            continue;
        };
        let outside = |p: &Path| !exclude.iter().any(|x| p.starts_with(x));
        // The folder of the program too: `.venv/bin/python` leads out of
        // the project, but reads its settings there.
        let folder = program.parent().and_then(|p| fs::canonicalize(p).ok());
        if program.is_absolute()
            && real.is_file()
            && outside(&real)
            && folder.as_deref().is_some_and(outside)
            && !opens_a_dialog(&program)
            && !opens_a_dialog(&real)
            && only_trusted_users_write(&program)
            && only_trusted_users_write(&real)
            && seen.insert(real)
        {
            out.push((program, origin));
        }
    }
    out
}

/// Programs that are named like Python and are none: they offer to install
/// something.
fn opens_a_dialog(program: &Path) -> bool {
    if cfg!(target_os = "macos") {
        program == Path::new("/usr/bin/python3")
    } else if cfg!(windows) {
        program
            .components()
            .any(|c| c.as_os_str().eq_ignore_ascii_case("WindowsApps"))
    } else {
        false
    }
}

/// Whether nobody but the owners can change `program` or put another one in
/// its place: neither it, nor a folder above it, nor one that holds a link
/// it leads through can be written to by every user. In a sticky folder, such as `/tmp`, others cannot replace what is
/// there.
#[cfg(unix)]
fn only_trusted_users_write(program: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    const STICKY: u32 = 0o1000;
    const EVERYONE: u32 = 0o002;
    const MAX_LINKS: usize = 40;
    let mut at = program.to_path_buf();
    for _ in 0..MAX_LINKS {
        let safe = at.ancestors().all(|p| {
            fs::metadata(p)
                .is_ok_and(|m| m.mode() & EVERYONE == 0 || (m.is_dir() && m.mode() & STICKY != 0))
        });
        if !safe {
            return false;
        }
        match (fs::read_link(&at), at.parent()) {
            (Ok(to), Some(folder)) => at = folder.join(to),
            _ => return true,
        }
    }
    false
}

/// The places on Windows are the user's own or the system's.
#[cfg(not(unix))]
fn only_trusted_users_write(_program: &Path) -> bool {
    true
}

/// `python3`, then `python3.11` to `python3.20`.
#[cfg(not(windows))]
fn programs_in(dir: &Path) -> impl Iterator<Item = PathBuf> {
    let versions = (11..=20).map(|v| dir.join(format!("python3.{v}")));
    std::iter::once(dir.join("python3"))
        .chain(versions)
        .collect::<Vec<_>>()
        .into_iter()
}

#[cfg(windows)]
fn programs_in(dir: &Path) -> impl Iterator<Item = PathBuf> {
    std::iter::once(dir.join("python.exe"))
}

/// The folders in `dir`, newest name last.
fn folders_in(dir: &Path) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.is_dir())
        .take(MAX_VERSIONS)
        .collect();
    out.sort();
    out
}

/// The folder of the programs in an installation.
fn programs_folder(installation: &Path) -> PathBuf {
    if cfg!(windows) {
        installation.to_path_buf()
    } else {
        installation.join("bin")
    }
}

/// Every place in the order in which it is looked at.
fn places(home: &Path, path: &OsStr) -> Vec<(PathBuf, Origin)> {
    let mut folders: Vec<(PathBuf, Origin)> = Vec::new();
    if cfg!(target_os = "macos") {
        folders.push(("/opt/homebrew/bin".into(), Origin::Homebrew));
        let versions = Path::new("/Library/Frameworks/Python.framework/Versions");
        for v in folders_in(versions) {
            folders.push((v.join("bin"), Origin::PythonOrg));
        }
    }
    if cfg!(windows) {
        let local = std::env::var_os("LOCALAPPDATA")
            .map_or_else(|| home.join("AppData").join("Local"), PathBuf::from);
        for v in folders_in(&local.join("Programs").join("Python")) {
            folders.push((v, Origin::PythonOrg));
        }
    } else {
        folders.push(("/usr/bin".into(), Origin::System));
        folders.push(("/usr/local/bin".into(), Origin::System));
    }
    let (pyenv, uv) = if cfg!(windows) {
        (
            home.join(".pyenv").join("pyenv-win").join("versions"),
            home.join("AppData")
                .join("Roaming")
                .join("uv")
                .join("python"),
        )
    } else {
        (
            home.join(".pyenv").join("versions"),
            home.join(".local").join("share").join("uv").join("python"),
        )
    };
    for (dir, origin) in [(pyenv, Origin::Pyenv), (uv, Origin::Uv)] {
        for v in folders_in(&dir) {
            folders.push((programs_folder(&v), origin));
        }
    }
    for name in ["miniconda3", "anaconda3", "miniforge3"] {
        let conda = home.join(name);
        folders.push((programs_folder(&conda), Origin::Conda));
        for env in folders_in(&conda.join("envs")) {
            folders.push((programs_folder(&env), Origin::Conda));
        }
    }
    // Last, so that a Python found above says who installed it.
    let on_path = std::env::split_paths(path)
        // Relative ones mean the folder the app happens to be in.
        .filter(|d| d.is_absolute())
        .map(|d| (d, Origin::Path));
    folders
        .into_iter()
        .chain(on_path)
        .flat_map(|(dir, origin)| {
            programs_in(&dir)
                .map(move |p| (p, origin))
                .collect::<Vec<_>>()
        })
        .collect()
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};

    const ANSWER: &str = r#"{"version": "3.12.1", "prefix": "/p", "base_prefix": "/p",
        "ipykernel": null, "pyarrow": null, "pandas": null, "base_executable": "/p/bin/python3",
        "has_ensurepip": true, "machine": "x", "site_packages": "/p/lib"}"#;

    fn python(path: &Path, ran: &Path) {
        fs::create_dir_all(path.parent().expect("bin")).expect("bin");
        let text = format!(
            "#!/bin/sh\necho \"$0\" >> '{}'\ncat <<'X'\n{ANSWER}\nX\n",
            ran.display()
        );
        fs::write(path, text).expect("program");
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).expect("mode");
    }

    /// Only what is under the made-up home folder: this computer has Pythons
    /// of its own.
    fn below<'a>(found: &'a [(PathBuf, Origin)], dir: &Path) -> Vec<(&'a Path, Origin)> {
        found
            .iter()
            .filter(|(p, _)| p.starts_with(dir))
            .map(|(p, o)| (p.as_path(), *o))
            .collect()
    }

    #[test]
    fn only_safe_places_are_looked_at() {
        let dir = tempfile::tempdir().expect("tempdir");
        let home = dir.path().join("home");
        let ran = dir.path().join("ran");
        let pyenv = home.join(".pyenv/versions/3.12.1/bin/python3");
        let uv = home.join(".local/share/uv/python/cpython-3.13/bin/python3.13");
        let conda = home.join("miniforge3/envs/science/bin/python3");
        let tools = home.join("tools/python3");
        let open = home.join("open/python3");
        let own = home.join("open-file/python3");
        let project = home.join("project/.venv/bin/python3");
        for p in [&pyenv, &uv, &conda, &tools, &open, &own, &project] {
            python(p, &ran);
        }
        // A second name for one Python, and a link out of the project.
        symlink(&pyenv, home.join("tools/python3.12")).expect("link");
        symlink(&tools, home.join("project/python3")).expect("link");
        fs::set_permissions(home.join("open"), fs::Permissions::from_mode(0o777)).expect("mode");
        fs::set_permissions(&own, fs::Permissions::from_mode(0o757)).expect("mode");
        let path = std::env::join_paths([
            Path::new("relative"),
            Path::new("."),
            &home.join("open"),
            &home.join("open-file"),
            &home.join("project"),
            &home.join("project/.venv/bin"),
            &home.join("tools"),
        ])
        .expect("path");
        let search = Search {
            home: home.clone(),
            known: vec![(conda.clone(), Origin::Chosen)],
            exclude: vec![home.join("project")],
        };
        let found = candidates(&search, &path);
        assert_eq!(
            below(&found, dir.path()),
            [
                (conda.as_path(), Origin::Chosen),
                (pyenv.as_path(), Origin::Pyenv),
                (uv.as_path(), Origin::Uv),
                (tools.as_path(), Origin::Path),
            ]
        );
        assert!(!ran.exists(), "looking runs nothing");
        // Safe at both ends, but the link between them can be replaced.
        let via = home.join("open/via");
        symlink(&tools, &via).expect("link");
        symlink(&via, home.join("tools/python3.13")).expect("link");
        assert!(!only_trusted_users_write(&home.join("tools/python3.13")));
        // A sticky folder is fine: what is in it cannot be replaced.
        fs::set_permissions(home.join("open"), fs::Permissions::from_mode(0o1777)).expect("mode");
        assert!(only_trusted_users_write(&open));
    }

    #[test]
    fn found_pythons_are_described_in_order_and_a_search_can_be_stopped() {
        let dir = tempfile::tempdir().expect("tempdir");
        let ran = dir.path().join("ran");
        let good = dir.path().join("a/python3");
        python(&good, &ran);
        let bad = dir.path().join("b/python3");
        python(&bad, &ran);
        fs::write(&bad, "#!/bin/sh\necho no\n").expect("write");
        let search = Search {
            home: dir.path().join("nobody"),
            known: vec![
                (bad.clone(), Origin::Chosen),
                (good.clone(), Origin::Bundled),
            ],
            exclude: vec![],
        };
        let cancel = CancelToken::new();
        let found = discover(&search, &cancel);
        assert_eq!(found[0].path, bad);
        assert!(found[0].info.is_err());
        let info = found[1].info.as_ref().expect("good");
        assert_eq!(
            (info.version.as_str(), found[1].origin),
            ("3.12.1", Origin::Bundled)
        );
        cancel.cancel();
        assert!(discover(&search, &cancel).is_empty());
    }
}
