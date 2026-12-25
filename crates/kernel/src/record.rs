//! What the app knows about an environment beyond its files:
//! `hds-env.json` in the environment's folder. An environment made by 0.2
//! has none. Its record is derived from its files, and written at the first
//! change, never by just looking.

use std::collections::BTreeMap;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::error::{KernelError, KernelResult};
use crate::integrity;
use crate::target::{self, Protected};

pub(crate) const RECORD: &str = "hds-env.json";
const SCHEMA: u32 = 1;
const MAX_RECORD: u64 = 16 * 1024 * 1024;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BaseKind {
    /// The Python that came with the app, or its private copy.
    Bundled,
    /// One the person chose. Also what a newer version may call otherwise.
    #[default]
    #[serde(other)]
    Chosen,
}

/// The Python an environment was made from.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Base {
    pub kind: BaseKind,
    pub path: PathBuf,
    pub version: String,
    /// The manifest id of a bundled one: which contents it had.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub runtime: Option<String>,
    #[serde(flatten)]
    pub other: Map<String, Value>,
}

/// A change of the environment's packages that has begun. Found while
/// nobody holds the environment's lock, it was interrupted.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Change {
    pub op: String,
    pub started_at: String,
    /// `name==version` of the environment's own packages before it.
    pub before: Vec<String>,
    /// The packages it was to add, change or remove.
    pub touched: Vec<String>,
    /// What each package had in `site-packages` before it.
    pub folders: BTreeMap<String, Vec<String>>,
    /// Everything that was in `site-packages`, and in the folder of the
    /// programs. What is found there later was left by the change.
    pub entries: Vec<String>,
    pub programs: Vec<String>,
    #[serde(flatten)]
    pub other: Map<String, Value>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct EnvRecord {
    pub schema: u32,
    pub name: String,
    pub note: String,
    pub created_at: Option<String>,
    pub base: Base,
    /// The packages of the base are visible in it.
    pub inherit: bool,
    /// What the person asked for, without what those packages need.
    pub requested: Vec<String>,
    pub change: Option<Change>,
    /// Fields of newer versions, kept as they are.
    #[serde(flatten)]
    pub other: Map<String, Value>,
}

pub(crate) fn now() -> String {
    chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
}

impl EnvRecord {
    pub(crate) fn new(name: &str, note: &str, base: Base, inherit: bool) -> Self {
        Self {
            schema: SCHEMA,
            name: name.into(),
            note: note.into(),
            created_at: Some(now()),
            base,
            inherit,
            ..Default::default()
        }
    }

    /// The record in the folder `env`; `None` when there is none that can
    /// be read.
    pub(crate) fn read(env: &Path) -> Option<Self> {
        let file = hds_core::fs_guard::open_regular_nofollow(&env.join(RECORD)).ok()?;
        let bytes = hds_core::fs_guard::read_bounded(file, MAX_RECORD).ok()??;
        serde_json::from_slice(&bytes).ok()
    }

    /// The record in the folder `env`, or what its files tell.
    pub(crate) fn read_or_derive(env: &Path, name: &str, protected: &Protected) -> Self {
        Self::read(env).unwrap_or_else(|| Self::derive(env, name, protected))
    }

    fn derive(env: &Path, name: &str, protected: &Protected) -> Self {
        let config = env.join("pyvenv.cfg");
        let value = |key| target::config_value(&config, key);
        let python = crate::python::interpreter_in(env);
        let home = target::venv_home(&config).unwrap_or_default();
        // The `executable` line names the real program; Python 3.10 and
        // older wrote none.
        let path = value("executable").map_or_else(|| home.join("python3"), PathBuf::from);
        let version = value("version")
            .or_else(|| value("version_info"))
            .unwrap_or_default();
        Self {
            schema: SCHEMA,
            name: name.into(),
            created_at: None,
            base: Base::of(&path, &version, protected.runtime_of(&python).as_deref()),
            inherit: value("include-system-site-packages")
                .is_some_and(|v| v.eq_ignore_ascii_case("true")),
            requested: requested_markers(env),
            ..Default::default()
        }
    }

    /// Replace the record in the folder `env`, in one step.
    pub(crate) fn write(&self, env: &Path) -> KernelResult<()> {
        let path = env.join(RECORD);
        let fail = |e| KernelError::io(&path, e);
        let text = serde_json::to_vec_pretty(self).map_err(|e| fail(e.into()))?;
        let mut file = tempfile::NamedTempFile::new_in(env).map_err(fail)?;
        file.write_all(&text).map_err(fail)?;
        file.as_file().sync_all().map_err(fail)?;
        file.persist(&path).map_err(|e| fail(e.error))?;
        Ok(())
    }

    /// Note that the person asked for `requirement`.
    pub(crate) fn add_requested(&mut self, requirement: &str) {
        self.remove_requested(&requirement_name(requirement));
        self.requested.push(requirement.to_string());
    }

    pub(crate) fn remove_requested(&mut self, name: &str) {
        self.requested.retain(|r| requirement_name(r) != name);
    }
}

impl Base {
    pub(crate) fn of(path: &Path, version: &str, runtime: Option<&Path>) -> Self {
        Self {
            kind: if runtime.is_some() {
                BaseKind::Bundled
            } else {
                BaseKind::Chosen
            },
            path: path.to_path_buf(),
            version: version.into(),
            runtime: runtime.and_then(integrity::id),
            other: Map::new(),
        }
    }
}

/// A package's name as Python compares it: lower case, with one `-` for
/// each run of `-`, `_` and `.`.
pub(crate) fn canonical(name: &str) -> String {
    let mut out = String::with_capacity(name.len());
    for c in name.trim().chars() {
        if matches!(c, '-' | '_' | '.') {
            if !out.ends_with('-') {
                out.push('-');
            }
        } else {
            out.push(c.to_ascii_lowercase());
        }
    }
    out
}

/// The package a requirement line names, as [`canonical`] writes it.
pub(crate) fn requirement_name(requirement: &str) -> String {
    let end = requirement
        .find(|c: char| !(c.is_ascii_alphanumeric() || "-_.".contains(c)))
        .unwrap_or(requirement.len());
    canonical(&requirement[..end])
}

/// `lib/python3.*/site-packages` (Windows: `Lib/site-packages`).
pub(crate) fn site_packages(env: &Path) -> Option<PathBuf> {
    if cfg!(windows) {
        let dir = env.join("Lib").join("site-packages");
        return dir.is_dir().then_some(dir);
    }
    fs::read_dir(env.join("lib"))
        .ok()?
        .flatten()
        .filter(|e| e.file_name().to_string_lossy().starts_with("python3"))
        .map(|e| e.path().join("site-packages"))
        .find(|p| p.is_dir())
}

/// The packages on which pip left its `REQUESTED` mark: those a person
/// named. Used only for environments without a record.
fn requested_markers(env: &Path) -> Vec<String> {
    let entries = site_packages(env).and_then(|d| fs::read_dir(d).ok());
    let mut out: Vec<String> = entries
        .into_iter()
        .flatten()
        .flatten()
        .filter(|e| e.path().join("REQUESTED").is_file())
        .filter_map(|e| {
            let dir = e.file_name().to_string_lossy().into_owned();
            let name = dir
                .strip_suffix(".dist-info")?
                .split('-')
                .next()?
                .to_string();
            (!name.starts_with('~') && !is_seed(&canonical(&name))).then(|| canonical(&name))
        })
        .collect();
    out.sort();
    out
}

/// Packages every new environment gets by itself.
pub(crate) fn is_seed(canonical_name: &str) -> bool {
    matches!(canonical_name, "pip" | "setuptools")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_are_compared_as_python_does() {
        assert_eq!(canonical("Ruamel.YAML__clib"), "ruamel-yaml-clib");
        for (text, name) in [
            ("polars>=1.0", "polars"),
            (
                "requests[socks]~=2.32 ; python_version >= \"3.9\"",
                "requests",
            ),
            ("Typing_Extensions", "typing-extensions"),
        ] {
            assert_eq!(requirement_name(text), name);
        }
        let mut r = EnvRecord::default();
        r.add_requested("polars>=1.0");
        r.add_requested("numpy");
        r.add_requested("Polars==1.35.2");
        assert_eq!(r.requested, ["numpy", "Polars==1.35.2"]);
        r.remove_requested("polars");
        assert_eq!(r.requested, ["numpy"]);
    }

    #[test]
    fn a_record_keeps_what_newer_versions_wrote() {
        let dir = tempfile::tempdir().expect("tempdir");
        assert_eq!(EnvRecord::read(dir.path()), None);
        let newer = serde_json::json!({
            "schema": 2, "name": "etl", "colour": "green", "inherit": true,
            "base": {"kind": "container", "path": "/x", "version": "3.12.1", "image": "y"},
        });
        fs::write(dir.path().join(RECORD), newer.to_string()).expect("write");
        let mut r = EnvRecord::read(dir.path()).expect("record");
        assert_eq!(
            (r.schema, r.base.kind, r.inherit),
            (2, BaseKind::Chosen, true)
        );
        r.note = "mine".into();
        r.write(dir.path()).expect("write");
        let text = fs::read_to_string(dir.path().join(RECORD)).expect("read");
        let v: Value = serde_json::from_str(&text).expect("json");
        assert_eq!(v["colour"], "green");
        assert_eq!(v["base"]["image"], "y");
        assert_eq!(v["note"], "mine");
        assert_eq!(fs::read_dir(dir.path()).expect("dir").count(), 1);
    }

    #[test]
    fn an_environment_without_a_record_is_described_by_its_files() {
        let dir = tempfile::tempdir().expect("tempdir");
        let env = dir.path().join("old");
        let site = if cfg!(windows) {
            env.join("Lib/site-packages")
        } else {
            env.join("lib/python3.12/site-packages")
        };
        for (d, requested) in [
            ("aa_x-1.0.dist-info", true),
            ("bb-1.0.dist-info", false),
            ("pip-26.0.dist-info", true),
            ("~c-1.0.dist-info", true),
        ] {
            fs::create_dir_all(site.join(d)).expect("dir");
            if requested {
                fs::write(site.join(d).join("REQUESTED"), "").expect("mark");
            }
        }
        fs::write(
            env.join("pyvenv.cfg"),
            "home = /usr/bin\ninclude-system-site-packages = true\nversion = 3.12.3\n\
             executable = /usr/bin/python3.12\n",
        )
        .expect("cfg");
        let r = EnvRecord::read_or_derive(&env, "old", &Protected::default());
        assert_eq!(r.base.path, Path::new("/usr/bin/python3.12"));
        assert_eq!((r.base.version.as_str(), r.inherit), ("3.12.3", true));
        assert_eq!(r.base.kind, BaseKind::Chosen);
        assert_eq!(r.requested, ["aa-x"]);
        assert!(!env.join(RECORD).exists(), "looking writes nothing");
    }
}
