//! The guard in front of every package operation (ADR-0065). pip changes
//! the Python it runs in, so it may only run in a virtual environment of
//! the app, never in the Python that came with it: a folder below
//! `python-envs` that is a link to a Python installation, or that has lost
//! its `pyvenv.cfg`, looks like an environment while its interpreter works
//! on the installation itself (HDS-162).
//!
//! [`EnvTarget`] is the proof that a folder was checked, and that nobody
//! else uses or changes it. Only
//! [`EnvStore::target`](crate::env::EnvStore::target) makes one, and the
//! functions that change packages take nothing else.

use std::ffi::OsString;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use serde::Deserialize;

use crate::env::validate_name;
use crate::error::{KernelError, KernelResult};
use crate::lock::EnvLock;
use crate::{process, python};

/// What a person is told when something would change the bundled Python.
pub const PROTECTED_MESSAGE: &str = "This Python came with handuFORGE and cannot be changed. \
Create an environment to add packages.";

/// Folders no package operation may touch: the Python bundled with the app
/// and the app's private copies of it.
#[derive(Debug, Clone, Default)]
pub struct Protected {
    /// The bundled Python, whether or not this build has one.
    bundle: Option<PathBuf>,
    /// The folder whose subfolders are copies of a bundled Python.
    copies: Option<PathBuf>,
}

impl Protected {
    /// The `python` folder beside the executable `exe`, and
    /// `<data>/runtimes/python`.
    pub fn new(exe: Option<&Path>, data_dir: &Path) -> Self {
        Self {
            bundle: exe.and_then(python::bundled_dir),
            copies: Some(data_dir.join("runtimes").join("python")),
        }
    }

    /// Whether `path` is one of the protected folders or inside one. Links
    /// are followed on both sides.
    pub fn contains(&self, path: &Path) -> bool {
        let real = real_path(path);
        [&self.bundle, &self.copies]
            .into_iter()
            .flatten()
            .any(|root| real.starts_with(real_path(root)))
    }

    /// The folder of the app's private copies of it.
    pub(crate) fn copies(&self) -> Option<&Path> {
        self.copies.as_deref()
    }

    /// The protected runtime folder `python` runs from, also when it is the
    /// interpreter of an environment made from that runtime.
    pub fn runtime_of(&self, python: &Path) -> Option<PathBuf> {
        self.runtime_with(python)
            // An environment whose interpreter is a copy (Windows) names
            // its base in `pyvenv.cfg`.
            .or_else(|| self.runtime_with(&venv_home(&venv_config(python)?)?))
    }

    /// Whether `python` is the interpreter of a protected runtime itself,
    /// not of an environment made from it.
    pub fn is_base(&self, python: &Path) -> bool {
        venv_config(python).is_none() && self.runtime_with(python).is_some()
    }

    fn runtime_with(&self, path: &Path) -> Option<PathBuf> {
        let real = real_path(path);
        if let Some(bundle) = self.bundle.as_deref().map(real_path)
            && real.starts_with(&bundle)
        {
            return Some(bundle);
        }
        let copies = real_path(self.copies.as_deref()?);
        let name = real.strip_prefix(&copies).ok()?.components().next()?;
        Some(copies.join(name))
    }
}

/// `path` with every link followed. A part that does not exist (yet) is
/// kept as it is written.
pub(crate) fn real_path(path: &Path) -> PathBuf {
    let absolute = std::path::absolute(path).unwrap_or_else(|_| path.to_path_buf());
    let mut missing: Vec<OsString> = Vec::new();
    let mut existing = absolute.as_path();
    loop {
        if let Ok(real) = fs::canonicalize(existing) {
            return missing.iter().rev().fold(real, |p, name| p.join(name));
        }
        match (existing.parent(), existing.file_name()) {
            (Some(parent), Some(name)) => {
                missing.push(name.to_os_string());
                existing = parent;
            }
            _ => return absolute,
        }
    }
}

/// The `pyvenv.cfg` that makes `python` a virtual environment's
/// interpreter. Python looks beside the executable and one folder up,
/// without following a link to the executable.
pub(crate) fn venv_config(python: &Path) -> Option<PathBuf> {
    let bin = python.parent()?;
    [Some(bin), bin.parent()]
        .into_iter()
        .flatten()
        .map(|d| d.join("pyvenv.cfg"))
        .find(|p| p.is_file())
}

/// The `home` a `pyvenv.cfg` names: the folder of the base interpreter.
pub(crate) fn venv_home(config: &Path) -> Option<PathBuf> {
    config_value(config, "home").map(PathBuf::from)
}

/// The value of `key` in a `pyvenv.cfg`.
pub(crate) fn config_value(config: &Path, key: &str) -> Option<String> {
    const MAX: u64 = 64 * 1024;
    let bytes = hds_core::fs_guard::read_regular_bounded(config, MAX).ok()??;
    String::from_utf8_lossy(&bytes).lines().find_map(|l| {
        let (k, value) = l.split_once('=')?;
        let value = value.trim();
        (k.trim().eq_ignore_ascii_case(key) && !value.is_empty()).then(|| value.to_string())
    })
}

/// A virtual environment of the app that was checked.
#[derive(Debug)]
pub(crate) struct Checked {
    pub(crate) name: String,
    pub(crate) dir: PathBuf,
    pub(crate) python: PathBuf,
}

/// A virtual environment of the app that was checked, and is locked for a
/// change.
#[derive(Debug)]
pub struct EnvTarget {
    env: Checked,
    lock: EnvLock,
}

/// Where the environment's own interpreter says pip would install.
const PLACES: &str = r#"
import json, os, sys, sysconfig
real = os.path.realpath
print(json.dumps({
    "prefix": real(sys.prefix),
    "base_prefix": real(sys.base_prefix),
    "installs": [real(sysconfig.get_path(p)) for p in ("purelib", "platlib", "scripts", "data")],
}))
"#;

#[derive(Deserialize)]
struct Places {
    prefix: PathBuf,
    base_prefix: PathBuf,
    installs: Vec<PathBuf>,
}

impl Checked {
    /// Check the environment `name` below `root`, first as files, then by
    /// asking its interpreter where it would install.
    pub(crate) fn check(root: &Path, name: &str, protected: &Protected) -> KernelResult<Self> {
        let dir = check_files(root, name, protected)?;
        let python = python::interpreter_in(&dir);
        let mut cmd = Command::new(&python);
        cmd.args(["-I", "-B", "-c", PLACES]);
        let out = process::run(cmd, Duration::from_secs(30), "the environment's Python")?;
        if !out.success() {
            return Err(KernelError::Python(format!(
                "the Python of environment {name:?} does not work: {}",
                out.tail()
            )));
        }
        let places: Places = serde_json::from_str(out.stdout.trim()).map_err(|_| {
            KernelError::Python(format!(
                "the Python of environment {name:?} did not answer like Python 3"
            ))
        })?;
        let real = real_path(&dir);
        let prefix = real_path(&places.prefix);
        let own = prefix == real
            && prefix != real_path(&places.base_prefix)
            && !places.installs.is_empty()
            && places
                .installs
                .iter()
                .all(|p| real_path(p).starts_with(&real));
        if !own {
            return Err(refused(
                name,
                &places.prefix,
                protected,
                "its Python installs packages outside the environment's folder",
            ));
        }
        Ok(Self {
            name: name.to_string(),
            dir,
            python,
        })
    }
}

impl EnvTarget {
    /// Check the environment and lock it.
    pub(crate) fn check(root: &Path, name: &str, protected: &Protected) -> KernelResult<Self> {
        let env = Checked::check(root, name, protected)?;
        let lock = EnvLock::exclusive(root, name)?;
        // Someone may have changed it before the lock was taken.
        check_files(root, name, protected)?;
        Ok(Self { env, lock })
    }

    pub fn name(&self) -> &str {
        &self.env.name
    }

    pub fn dir(&self) -> &Path {
        &self.env.dir
    }

    pub fn python(&self) -> &Path {
        &self.env.python
    }

    pub(crate) fn env(&self) -> &Checked {
        &self.env
    }

    pub(crate) fn lock(&self) -> &EnvLock {
        &self.lock
    }
}

fn refused(name: &str, leads_to: &Path, protected: &Protected, why: &str) -> KernelError {
    KernelError::Protected(if protected.contains(leads_to) {
        PROTECTED_MESSAGE.into()
    } else {
        format!(
            "{name:?} is not an environment made by handuFORGE: {why}. Nothing was changed; \
             create a new environment"
        )
    })
}

/// The checks that run nothing: `<root>/<name>` is a real folder directly
/// below `root`, outside the protected ones, with a `pyvenv.cfg` that names
/// its base Python, and with folders of its own for programs and packages.
/// Returns the folder.
pub(crate) fn check_files(root: &Path, name: &str, protected: &Protected) -> KernelResult<PathBuf> {
    validate_name(name)?;
    let dir = root.join(name);
    let refuse = |leads_to: &Path, why: &str| Err(refused(name, leads_to, protected, why));
    let meta = match fs::symlink_metadata(&dir) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Err(KernelError::NotFound(format!("environment {name:?}")));
        }
        Err(e) => return Err(KernelError::io(&dir, e)),
    };
    // On Windows a junction counts as a link here.
    if meta.is_symlink() {
        return refuse(&dir, "its folder is a link");
    }
    if !meta.is_dir() {
        return Err(KernelError::NotFound(format!("environment {name:?}")));
    }
    if real_path(&dir).parent() != Some(real_path(root).as_path()) || protected.contains(&dir) {
        return refuse(&dir, "its folder is in another place");
    }
    let config = dir.join("pyvenv.cfg");
    let regular = fs::symlink_metadata(&config).is_ok_and(|m| m.is_file());
    if !regular || venv_home(&config).is_none() {
        return refuse(
            &python::interpreter_in(&dir),
            "its pyvenv.cfg is missing or damaged",
        );
    }
    // `lib64` is a link to `lib` in every environment on 64-bit Linux, and
    // the interpreters in `bin` are links to the base Python.
    let entries = fs::read_dir(&dir).map_err(|e| KernelError::io(&dir, e))?;
    for entry in entries {
        let entry = entry.map_err(|e| KernelError::io(&dir, e))?;
        let kind = entry
            .file_type()
            .map_err(|e| KernelError::io(entry.path(), e))?;
        let to_lib = entry.file_name() == "lib64"
            && fs::read_link(entry.path()).is_ok_and(|to| to == Path::new("lib"));
        if kind.is_symlink() && !to_lib {
            let what = entry.file_name().to_string_lossy().into_owned();
            return refuse(&entry.path(), &format!("its {what} folder is a link"));
        }
    }
    Ok(dir)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_bundle_and_its_copies_are_protected() {
        let dir = tempfile::tempdir().expect("tempdir");
        let app = dir.path().join("app");
        let data = dir.path().join("data");
        let p = Protected::new(Some(&app.join("handu_forge")), &data);
        // Also before the folders exist.
        assert!(p.contains(&app.join("python")));
        assert!(p.contains(&app.join("python/lib/python3.12/site-packages")));
        assert!(p.contains(&data.join("runtimes/python/0a1b/bin")));
        assert!(!p.contains(&data.join("python-envs/work")));
        assert!(!p.contains(&app.join("python-tools")));
        assert!(!Protected::default().contains(&app.join("python")));
    }

    #[cfg(unix)]
    #[test]
    fn links_into_a_protected_folder_are_followed() {
        use std::os::unix::fs::symlink;
        let dir = tempfile::tempdir().expect("tempdir");
        let app = dir.path().join("app");
        let bin = app.join("python/bin");
        fs::create_dir_all(&bin).expect("bin");
        fs::write(bin.join("python3.12"), "").expect("python");
        symlink("python3.12", bin.join("python3")).expect("link");
        symlink(&app, dir.path().join("elsewhere")).expect("link");
        let p = Protected::new(
            Some(&dir.path().join("elsewhere/handu_forge")),
            &dir.path().join("data"),
        );
        let real = fs::canonicalize(app.join("python")).expect("real");
        let python = dir.path().join("python3");
        symlink(bin.join("python3"), &python).expect("link");
        assert!(p.contains(&python));
        assert_eq!(p.runtime_of(&python).as_ref(), Some(&real));
        assert!(p.is_base(&python));

        // An environment made from it runs on it, but is not it.
        let env = dir.path().join("data/python-envs/work");
        fs::create_dir_all(env.join("bin")).expect("env");
        fs::write(
            env.join("pyvenv.cfg"),
            format!("home = {}\n", bin.display()),
        )
        .expect("cfg");
        symlink(bin.join("python3"), env.join("bin/python3")).expect("link");
        assert_eq!(p.runtime_of(&env.join("bin/python3")).as_ref(), Some(&real));
        assert!(!p.is_base(&env.join("bin/python3")));
        // The same with a copied interpreter, as on Windows.
        fs::remove_file(env.join("bin/python3")).expect("rm");
        fs::write(env.join("bin/python3"), "").expect("copy");
        assert_eq!(p.runtime_of(&env.join("bin/python3")).as_ref(), Some(&real));

        // Another Python has nothing to do with it.
        let other = dir.path().join("other/bin/python3");
        fs::create_dir_all(other.parent().expect("bin")).expect("bin");
        fs::write(&other, "").expect("python");
        assert_eq!(p.runtime_of(&other), None);
        assert!(!p.is_base(&other));
    }

    #[test]
    fn a_runtime_copy_is_found_by_its_own_folder() {
        let dir = tempfile::tempdir().expect("tempdir");
        let p = Protected::new(None, dir.path());
        let bin = dir.path().join("runtimes/python/0a1b/bin");
        fs::create_dir_all(&bin).expect("bin");
        fs::write(bin.join("python3"), "").expect("python");
        let copy = fs::canonicalize(dir.path().join("runtimes/python/0a1b")).expect("real");
        assert_eq!(p.runtime_of(&bin.join("python3")), Some(copy));
    }
}
