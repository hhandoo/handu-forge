//! Which Python runs notebooks, for the app and the background runtime
//! alike, and which environment a project means.
//!
//! - [`base_python`] is the one rule for the interpreter used where no
//!   environment is named. The system is never searched.
//! - Environments belong to the person, not to a project, so two projects
//!   may mean different ones by the same name. [`Bindings`] keeps what the
//!   person chose for a project. The notebook is not changed, and stays
//!   trusted.
//! - A project can carry a description of an environment
//!   ([`ProjectEnvironment`]): text only, from which a person can choose to
//!   make a real one. It comes from whoever wrote the project, so what it
//!   asks for is checked, and it cannot name an address, a path or an
//!   option of pip.

use std::collections::{BTreeMap, BTreeSet};
use std::io::{ErrorKind, Write};
use std::path::{Path, PathBuf};

use hds_core::{AppPaths, fs_guard};
use hds_kernel::env::{normalise_requirements, validate_name, validate_new_name};
use hds_kernel::{
    EnvInfo, EnvStore, Integrity, Package, Protected, integrity, python, runtime_copy,
};
use hds_metadata::AppStore;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};

/// Preference: the base Python interpreter the person chose.
pub const PREF_PYTHON: &str = "python.interpreter";

/// Why nothing runs when [`base_python`] finds no Python.
pub const NO_PYTHON: &str = "no Python is set up: choose a Python 3 interpreter with ipykernel in \
                             Notebooks > Python";

/// Where the base Python came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PythonSource {
    /// The person chose it.
    Configured,
    /// It came with this app.
    Bundled,
    /// The private copy of a bundled Python. The background runtime of an
    /// AppImage has no Python beside it.
    Copy,
    /// `HDS_PYTHON`, for development.
    Development,
}

impl PythonSource {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Configured => "configured",
            Self::Bundled => "bundled",
            Self::Copy => "copy",
            Self::Development => "development",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BasePython {
    pub path: PathBuf,
    pub source: PythonSource,
}

/// The interpreter that runs notebooks without an environment: the one the
/// person chose, then the one that came with the app `exe`, then the newest
/// private copy of one, then `HDS_PYTHON`. It is not run here, so it may
/// still turn out not to work.
pub fn base_python(store: &AppStore, exe: Option<&Path>, paths: &AppPaths) -> Option<BasePython> {
    let chosen = store.get_pref::<String>(PREF_PYTHON).ok().flatten();
    first_of(
        chosen.map(PathBuf::from),
        exe,
        &paths.runtimes_dir().join("python"),
        std::env::var_os("HDS_PYTHON").map(PathBuf::from),
    )
}

fn first_of(
    chosen: Option<PathBuf>,
    exe: Option<&Path>,
    copies: &Path,
    development: Option<PathBuf>,
) -> Option<BasePython> {
    let found = |path, source| BasePython { path, source };
    let named = |p: &PathBuf| !p.as_os_str().is_empty();
    let bundled = exe.and_then(python::bundled_candidate);
    // An AppImage's own Python is there only while the app runs, and has
    // another path at each start: one chosen there means the bundled
    // Python, wherever that is now. The background runtime outlives the
    // app, so it takes the lasting copy first.
    let (passing, lasting): (Option<_>, Option<_>) = match chosen.filter(named) {
        Some(p) if runtime_copy::is_temporary(&p) => (Some(p).filter(|p| p.is_file()), None),
        other => (None, other),
    };
    let (now, later) = match bundled {
        Some(_) => (passing, None),
        None => (None, passing),
    };
    let configured = |p| found(p, PythonSource::Configured);
    lasting
        .or(now)
        .map(configured)
        .or_else(|| bundled.map(|p| found(p, PythonSource::Bundled)))
        .or_else(|| private_copy(copies).map(|p| found(p, PythonSource::Copy)))
        .or_else(|| later.map(configured))
        .or_else(|| {
            development
                .filter(named)
                .map(|p| found(p, PythonSource::Development))
        })
}

/// The interpreter of the newest copy below `copies` that kernels run on.
/// Checking a copy looks at all its files, so a good answer is kept.
fn private_copy(copies: &Path) -> Option<PathBuf> {
    static GOOD: Mutex<BTreeSet<PathBuf>> = Mutex::new(BTreeSet::new());
    let mut good = GOOD.lock();
    let mut dirs: Vec<_> = std::fs::read_dir(copies)
        .ok()?
        .flatten()
        .filter(|e| {
            // Names with a dot are locks and unfinished copies.
            e.file_type().is_ok_and(|t| t.is_dir())
                && !e.file_name().to_string_lossy().starts_with('.')
        })
        .map(|e| (e.metadata().and_then(|m| m.modified()).ok(), e.path()))
        .collect();
    dirs.sort();
    dirs.into_iter().rev().find_map(|(_, dir)| {
        let python = python::interpreter_in(&dir);
        if !python.is_file() {
            return None;
        }
        if !good.contains(&dir) {
            // As strict as the start of a kernel: byte code that a terminal
            // left there does no harm.
            let usable = match integrity::quick(&dir) {
                Integrity::Ok { .. } => true,
                Integrity::Changed(damage) => !damage.blocks_kernels(),
                Integrity::NotBundled | Integrity::NoManifest => false,
            };
            if !usable {
                tracing::warn!("a private copy of Python is damaged and is not used");
                return None;
            }
            good.insert(dir);
        }
        Some(python)
    })
}

/// The person's environments. No operation touches `protected`.
pub fn env_store(paths: &AppPaths, protected: Protected) -> EnvStore {
    EnvStore::new(paths.python_envs_dir(), protected).with_stage(paths.python_stage_dir())
}

/// Which environment a project means by a name, where the person chose
/// another than the one of that name: `python-envs/bindings.json`,
/// `{project folder: {name in the project: environment}}`.
#[derive(Debug, Clone)]
pub struct Bindings {
    file: PathBuf,
}

type BindingMap = BTreeMap<String, BTreeMap<String, String>>;

/// The same project must have the same key however its folder was named.
fn key(project: &Path) -> String {
    std::fs::canonicalize(project)
        .unwrap_or_else(|_| project.to_path_buf())
        .to_string_lossy()
        .into_owned()
}

impl Bindings {
    pub fn new(paths: &AppPaths) -> Self {
        Self {
            file: paths.python_envs_dir().join("bindings.json"),
        }
    }

    fn read(&self) -> Result<BindingMap, String> {
        const MAX: u64 = 4 * 1024 * 1024;
        let text = match fs_guard::read_regular_bounded(&self.file, MAX) {
            Ok(Some(text)) => text,
            Ok(None) => return Err(format!("{} is too large", self.file.display())),
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(BindingMap::new()),
            Err(e) => return Err(format!("{}: {e}", self.file.display())),
        };
        // Without the choices, the code could run in the wrong environment.
        serde_json::from_slice(&text).map_err(|e| {
            format!(
                "{} is damaged ({e}), so it is not known which Python environments projects use; \
                 fix or remove it",
                self.file.display()
            )
        })
    }

    /// The environment `project` means by `name`: the one the person chose,
    /// or else the one of that name.
    pub fn resolve(&self, project: &Path, name: &str) -> Result<String, String> {
        let map = self.read()?;
        let chosen = map.get(&key(project)).and_then(|names| names.get(name));
        Ok(chosen.map_or(name, String::as_str).to_string())
    }

    /// The choices for `project`: names in it, and the environments used.
    pub fn of(&self, project: &Path) -> Result<BTreeMap<String, String>, String> {
        Ok(self.read()?.remove(&key(project)).unwrap_or_default())
    }

    /// Use the environment `local` where `project` says `name`; `None` goes
    /// back to the one of that name.
    pub fn bind(&self, project: &Path, name: &str, local: Option<&str>) -> Result<(), String> {
        static WRITING: Mutex<()> = Mutex::new(());
        let _one = WRITING.lock();
        for n in [Some(name), local].into_iter().flatten() {
            validate_name(n).map_err(|e| e.to_string())?;
        }
        let mut map = self.read()?;
        let project = key(project);
        let names = map.entry(project.clone()).or_default();
        let before = names.clone();
        match local.filter(|l| *l != name) {
            Some(local) => names.insert(name.to_string(), local.to_string()),
            None => names.remove(name),
        };
        if *names == before {
            return Ok(());
        }
        if names.is_empty() {
            map.remove(&project);
        }
        let dir = self.file.parent().unwrap_or(&self.file);
        std::fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
        replace(&self.file, &map)
    }
}

/// Write `value` as the JSON file `path`, in one step.
fn replace(path: &Path, value: &impl Serialize) -> Result<(), String> {
    let fail = |e: std::io::Error| format!("{}: {e}", path.display());
    let mut text = serde_json::to_vec_pretty(value).map_err(|e| fail(e.into()))?;
    text.push(b'\n');
    let dir = path.parent().unwrap_or(path);
    let mut file = tempfile::NamedTempFile::new_in(dir).map_err(fail)?;
    file.write_all(&text).map_err(fail)?;
    file.as_file().sync_all().map_err(fail)?;
    file.persist(path).map_err(|e| fail(e.error))?;
    Ok(())
}

const SCHEMA: u32 = 1;
/// The largest description that is read.
const MAX_DESCRIPTION: u64 = 256 * 1024;

/// An environment as a project describes it, in
/// `python/environments/<name>.json`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProjectEnvironment {
    pub schema: u32,
    pub name: String,
    /// The Python versions it is for, such as `>=3.12,<3.13`; empty for any.
    #[serde(default)]
    pub python: String,
    /// The packages of the base Python are visible in it.
    #[serde(default)]
    pub inherit: bool,
    /// What was asked for.
    #[serde(default)]
    pub requirements: Vec<String>,
    /// Every package in the version it had, for `locked_for` only.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub locked: Vec<String>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub locked_for: String,
}

/// The system and processor versions were locked for, such as
/// `linux-x86_64`.
pub fn platform() -> String {
    format!("{}-{}", std::env::consts::OS, std::env::consts::ARCH)
}

fn numbers(version: &str) -> Option<Vec<u32>> {
    version.split('.').map(|n| n.parse().ok()).collect()
}

/// Whether `version` is one that `spec` allows; `None` when one of them is
/// not understood. Of Python's rules for versions, those for plain numbers.
fn allows(spec: &str, version: &str) -> Option<bool> {
    let version = numbers(version)?;
    let mut all = true;
    for part in spec.split(',').map(str::trim).filter(|p| !p.is_empty()) {
        // Longer signs first: `>=` also starts with `>`.
        let (sign, wanted) = ["==", "!=", ">=", "<=", ">", "<"]
            .iter()
            .find_map(|s| Some((*s, part.strip_prefix(s)?.trim())))?;
        let prefix = wanted.strip_suffix(".*");
        if prefix.is_some() && !matches!(sign, "==" | "!=") {
            return None;
        }
        let mut wanted = numbers(prefix.unwrap_or(wanted))?;
        let mut version = version.clone();
        // `3.12` is `3.12.0`; for `3.12.*` only its own numbers count.
        let len = match prefix {
            Some(_) => wanted.len(),
            None => wanted.len().max(version.len()),
        };
        version.resize(len, 0);
        wanted.resize(len, 0);
        all &= match sign {
            "==" => version == wanted,
            "!=" => version != wanted,
            ">=" => version >= wanted,
            "<=" => version <= wanted,
            ">" => version > wanted,
            _ => version < wanted,
        };
    }
    Some(all)
}

fn checked(requirements: &[String]) -> Result<Vec<String>, String> {
    let mut out = Vec::new();
    for r in requirements {
        // One at a time, so that no entry continues in the next one.
        let line = normalise_requirements(r).map_err(|e| {
            let start: String = r.chars().take(80).collect();
            format!("{start:?}: {e}")
        })?;
        out.extend(line.lines().map(str::to_string));
    }
    Ok(out)
}

impl ProjectEnvironment {
    /// Describe the environment `env` with its `packages`
    /// ([`EnvStore::packages`]).
    pub fn describe(env: &EnvInfo, packages: &[Package]) -> Result<Self, String> {
        let version = env.python.as_ref().map(|p| p.version.as_str());
        let version = version.ok_or("this environment does not work, so it cannot be described")?;
        let python = match numbers(version).as_deref() {
            Some([major, minor, ..]) => format!(">={major}.{minor},<{major}.{}", minor + 1),
            _ => String::new(),
        };
        let mut locked: Vec<String> = packages
            .iter()
            // Every new environment gets these by itself.
            .filter(|p| p.local && !matches!(p.name.as_str(), "pip" | "setuptools"))
            .map(|p| format!("{}=={}", p.name, p.version))
            .collect();
        locked.sort();
        Self {
            schema: SCHEMA,
            name: env.name.clone(),
            python,
            inherit: env.record.inherit,
            requirements: env.record.requested.clone(),
            locked_for: if locked.is_empty() {
                String::new()
            } else {
                platform()
            },
            locked,
        }
        .check()
    }

    fn check(mut self) -> Result<Self, String> {
        if self.schema != SCHEMA {
            return Err("it was written by a newer version of handuFORGE".into());
        }
        validate_name(&self.name).map_err(|e| e.to_string())?;
        if allows(&self.python, "3.12.0").is_none() {
            return Err(format!("{:?} names no Python versions", self.python));
        }
        self.requirements = checked(&self.requirements)?;
        self.locked = checked(&self.locked)?;
        Ok(self)
    }

    /// Whether it is meant for Python `version`.
    pub fn allows_python(&self, version: &str) -> bool {
        allows(&self.python, version).unwrap_or(false)
    }

    /// Whether the exact versions are for this kind of computer.
    pub fn is_locked_here(&self) -> bool {
        !self.locked.is_empty() && self.locked_for == platform()
    }

    /// What to install: the exact versions where they are for this kind of
    /// computer, otherwise what was asked for.
    pub fn to_install(&self) -> &[String] {
        if self.is_locked_here() {
            &self.locked
        } else {
            &self.requirements
        }
    }

    fn folder(project: &Path) -> PathBuf {
        project.join("python").join("environments")
    }

    fn file(project: &Path, name: &str) -> Result<PathBuf, String> {
        validate_name(name).map_err(|e| e.to_string())?;
        Ok(Self::folder(project).join(format!("{name}.json")))
    }

    /// The description of `name` in `project`, checked; `None` when there
    /// is none.
    pub fn read(project: &Path, name: &str) -> Result<Option<Self>, String> {
        let path = Self::file(project, name)?;
        let fail = |why: String| format!("python/environments/{name}.json: {why}");
        let text = match fs_guard::read_regular_bounded_within(project, &path, MAX_DESCRIPTION) {
            Ok(Some(text)) => text,
            Ok(None) => return Err(fail("it is too large".into())),
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(fail(e.to_string())),
        };
        let env: Self = serde_json::from_slice(&text).map_err(|e| fail(e.to_string()))?;
        if env.name != name {
            return Err(fail(format!("it describes {:?}", env.name)));
        }
        env.check().map(Some).map_err(fail)
    }

    /// The names of the environments `project` describes.
    pub fn names(project: &Path) -> Result<Vec<String>, String> {
        let dir = Self::folder(project);
        let fail = |e: std::io::Error| format!("python/environments: {e}");
        fs_guard::check_within(project, &dir).map_err(fail)?;
        let entries = match std::fs::read_dir(&dir) {
            Ok(entries) => entries,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
            Err(e) => return Err(fail(e)),
        };
        let mut names = Vec::new();
        for entry in entries {
            let file = entry.map_err(fail)?.file_name();
            let name = file.to_str().and_then(|f| f.strip_suffix(".json"));
            names.extend(name.filter(|n| validate_name(n).is_ok()).map(String::from));
        }
        names.sort();
        Ok(names)
    }

    /// Save it in `project`, in place of an older description of the same
    /// name. Returns the file.
    pub fn write(self, project: &Path) -> Result<PathBuf, String> {
        let env = self.check()?;
        // Everyone who shares the project must be able to have the file.
        validate_new_name(&env.name).map_err(|e| e.to_string())?;
        let path = Self::file(project, &env.name)?;
        fs_guard::create_dir_all_within(project, &Self::folder(project))
            .and_then(|()| fs_guard::check_within(project, &path))
            .map_err(|e| format!("{}: {e}", path.display()))?;
        replace(&path, &env)?;
        Ok(path)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(unix)]
    use std::time::Duration;

    fn strings(list: &[&str]) -> Vec<String> {
        list.iter().map(|s| s.to_string()).collect()
    }

    /// A runtime of a few files with its manifest, as the packager makes.
    #[cfg(unix)]
    fn runtime(dir: &Path, text: &str) {
        use sha2::{Digest, Sha256};
        std::fs::create_dir_all(dir.join("bin")).expect("bin");
        std::fs::write(dir.join("bin/python3"), text).expect("python");
        let sha = hex::encode(Sha256::digest(text));
        let line = format!("file\tbin/python3\t{}\t{sha}\n", text.len());
        let manifest = serde_json::json!({
            "schema": 1, "id": hex::encode(Sha256::digest(line)), "links": {},
            "files": {"bin/python3": [text.len(), sha]},
        });
        std::fs::write(dir.join("hds-manifest.json"), manifest.to_string()).expect("manifest");
    }

    #[cfg(unix)]
    #[test]
    fn the_base_python_is_chosen_bundled_copied_or_for_development() {
        let dir = tempfile::tempdir().expect("tmp");
        let copies = dir.path().join("runtimes/python");
        let exe = dir.path().join("app/handu_forge");
        let developer = Some(PathBuf::from("/dev-python"));
        let pick = |chosen: Option<&str>, exe: Option<&Path>| {
            first_of(chosen.map(PathBuf::from), exe, &copies, developer.clone())
                .map(|b| (b.source, b.path))
        };
        assert_eq!(first_of(None, None, &copies, None), None);
        assert_eq!(first_of(None, None, &copies, Some(PathBuf::new())), None);
        let development = Some((PythonSource::Development, PathBuf::from("/dev-python")));
        assert_eq!(pick(None, Some(&exe)), development);

        // The background runtime of an AppImage uses the private copy.
        let mount = dir.path().join(".mount_x/python");
        runtime(&mount, "first");
        let copy = runtime_copy::ensure(&mount, &copies, &mut Default::default()).expect("copy");
        let copied = Some((PythonSource::Copy, copy.join("bin/python3")));
        assert_eq!(pick(None, Some(&exe)), copied);

        // The app's own comes before it, and a chosen one before both.
        std::fs::create_dir_all(dir.path().join("app/python/bin")).expect("bin");
        let own = dir.path().join("app/python/bin/python3");
        std::fs::write(&own, "").expect("python");
        let bundled = Some((PythonSource::Bundled, own));
        assert_eq!(pick(None, Some(&exe)), bundled);
        assert_eq!(pick(Some(""), Some(&exe)), bundled);
        let chosen = Some((PythonSource::Configured, PathBuf::from("/usr/bin/python3")));
        assert_eq!(pick(Some("/usr/bin/python3"), Some(&exe)), chosen);

        // One chosen inside an AppImage counts while that is open.
        let inside = mount.join("bin/python3").display().to_string();
        let open = pick(Some(&inside), Some(&exe)).expect("found");
        assert_eq!(open.0, PythonSource::Configured);
        // A scheduled run would lose it when the app closes: it uses the
        // copy, and this one only while there is none.
        assert_eq!(pick(Some(&inside), None), copied);
        let none = dir.path().join("none");
        let only = first_of(Some(PathBuf::from(&inside)), None, &none, None);
        assert_eq!(only.map(|b| b.source), Some(PythonSource::Configured));
        std::fs::remove_dir_all(&mount).expect("closed");
        assert_eq!(pick(Some(&inside), None), copied);
    }

    #[cfg(unix)]
    #[test]
    fn a_damaged_or_unfinished_copy_is_passed_over() {
        let dir = tempfile::tempdir().expect("tmp");
        let copies = dir.path().join("copies");
        let make = |text: &str, age: u64| {
            let from = dir.path().join(text);
            runtime(&from, text);
            let copy = runtime_copy::ensure(&from, &copies, &mut Default::default()).expect("copy");
            let at = std::time::SystemTime::now() - Duration::from_secs(age);
            let folder = std::fs::File::open(&copy).expect("folder");
            folder.set_modified(at).expect("time");
            copy
        };
        let (old, new) = (make("old", 60), make("new", 0));
        std::fs::create_dir_all(copies.join(".x.part/bin")).expect("part");
        assert_eq!(private_copy(&copies), Some(new.join("bin/python3")));
        // A newer version of the app makes another copy.
        std::fs::File::open(&new)
            .and_then(|f| f.set_modified(std::time::SystemTime::now() - Duration::from_secs(30)))
            .expect("time");
        let newer = make("newer", 0);
        assert_eq!(private_copy(&copies), Some(newer.join("bin/python3")));
        std::fs::remove_file(newer.join("bin/python3")).expect("damage");
        // Removed, and the older one takes its place.
        std::fs::remove_file(new.join("bin/python3")).expect("damage");
        assert_eq!(private_copy(&copies), Some(old.join("bin/python3")));
        std::fs::remove_file(old.join("bin/python3")).expect("damage");
        assert_eq!(private_copy(&copies), None);
    }

    /// Python in a terminal leaves its byte code beside the modules. Kernels
    /// run all the same, so scheduled notebooks must too.
    #[cfg(unix)]
    #[test]
    fn a_copy_with_harmless_added_files_is_used() {
        let dir = tempfile::tempdir().expect("tmp");
        let copies = dir.path().join("copies");
        let from = dir.path().join("from");
        runtime(&from, "python");
        let copy = runtime_copy::ensure(&from, &copies, &mut Default::default()).expect("copy");
        std::fs::create_dir_all(copy.join("lib/__pycache__")).expect("dir");
        std::fs::write(copy.join("lib/__pycache__/a.pyc"), "x").expect("byte code");
        assert_eq!(private_copy(&copies), Some(copy.join("bin/python3")));
        // Code that runs at every start is damage.
        let copies = dir.path().join("others");
        let copy = runtime_copy::ensure(&from, &copies, &mut Default::default()).expect("copy");
        std::fs::write(copy.join("x.pth"), "import x").expect("added");
        assert_eq!(private_copy(&copies), None);
    }

    #[test]
    fn a_name_means_what_was_chosen_for_the_project() {
        let dir = tempfile::tempdir().expect("tmp");
        let bindings = Bindings::new(&AppPaths::rooted_at(dir.path()));
        let (a, b) = (dir.path().join("a.hdw"), dir.path().join("b.hdw"));
        std::fs::create_dir_all(&a).expect("project");
        std::fs::create_dir_all(&b).expect("project");
        assert_eq!(bindings.resolve(&a, "etl").as_deref(), Ok("etl"));
        bindings.bind(&a, "etl", None).expect("nothing to do");
        assert!(!bindings.file.exists());

        bindings.bind(&a, "etl", Some("etl-sales")).expect("bind");
        // However the project's folder is written.
        let again = dir.path().join("b.hdw/../a.hdw");
        assert_eq!(bindings.resolve(&again, "etl").as_deref(), Ok("etl-sales"));
        assert_eq!(bindings.resolve(&a, "other").as_deref(), Ok("other"));
        assert_eq!(bindings.resolve(&b, "etl").as_deref(), Ok("etl"));
        assert_eq!(bindings.of(&a).expect("list")["etl"], "etl-sales");
        for bad in ["../x", ""] {
            bindings.bind(&a, "etl", Some(bad)).expect_err("a name");
        }

        bindings.bind(&a, "etl", Some("etl")).expect("its own name");
        assert_eq!(bindings.resolve(&a, "etl").as_deref(), Ok("etl"));
        assert!(bindings.read().expect("read").is_empty());

        // A damaged file does not send code into another environment, and
        // is not written over.
        std::fs::write(&bindings.file, "{").expect("damage");
        let e = bindings.resolve(&a, "etl").expect_err("damaged");
        assert!(e.contains("is damaged"), "{e}");
        bindings.bind(&a, "etl", Some("x")).expect_err("damaged");
        assert_eq!(std::fs::read_to_string(&bindings.file).expect("read"), "{");
    }

    #[test]
    fn python_versions_are_compared_by_their_numbers() {
        for (spec, version, answer) in [
            ("", "3.12.1", Some(true)),
            (">=3.12,<3.13", "3.12.16", Some(true)),
            (">=3.12, <3.13", "3.13.0", Some(false)),
            (">=3.9", "3.12", Some(true)),
            (">3.12", "3.12.0", Some(false)),
            ("<=3.12", "3.12.1", Some(false)),
            ("==3.12.*", "3.12.4", Some(true)),
            ("!=3.12.*", "3.12.4", Some(false)),
            ("==3.12", "3.12.4", Some(false)),
            (">=3.*", "3.12.4", None),
            ("3.12", "3.12.4", None),
            ("~=3.12", "3.12.4", None),
            (">=3.12; rm", "3.12.4", None),
        ] {
            assert_eq!(allows(spec, version), answer, "{spec} {version}");
        }
    }

    #[test]
    fn a_description_is_saved_in_the_project_and_read_back() {
        let dir = tempfile::tempdir().expect("tmp");
        let project = dir.path();
        assert_eq!(ProjectEnvironment::read(project, "etl"), Ok(None));
        assert_eq!(ProjectEnvironment::names(project), Ok(vec![]));
        let env = ProjectEnvironment {
            schema: SCHEMA,
            name: "etl".into(),
            python: ">=3.12,<3.13".into(),
            inherit: true,
            requirements: strings(&["polars>=1.0"]),
            locked: strings(&["polars==1.35.2 --hash=sha256:0a1b"]),
            locked_for: platform(),
        };
        let file = env.clone().write(project).expect("write");
        assert_eq!(file, project.join("python/environments/etl.json"));
        let read = ProjectEnvironment::read(project, "etl").expect("read");
        assert_eq!(read.as_ref(), Some(&env));
        assert_eq!(ProjectEnvironment::names(project), Ok(strings(&["etl"])));
        assert_eq!(env.to_install(), env.locked);
        assert!(env.allows_python("3.12.16") && !env.allows_python("3.13.0"));

        // Versions locked on another kind of computer are not used here.
        let elsewhere = ProjectEnvironment {
            locked_for: "elsewhere".into(),
            ..env.clone()
        };
        assert!(!elsewhere.is_locked_here());
        assert_eq!(elsewhere.to_install(), env.requirements);
        elsewhere.write(project).expect("in its place");
        // Windows could not check out a project with this file.
        let device = ProjectEnvironment {
            name: "aux".into(),
            ..env.clone()
        };
        device.write(project).expect_err("a name Windows reserves");
        let left = std::fs::read_dir(project.join("python/environments")).expect("dir");
        assert_eq!(left.count(), 1);
    }

    #[test]
    fn an_environment_is_described_by_what_is_its_own() {
        let info = python::PythonInfo {
            executable: "/env/bin/python3".into(),
            version: "3.12.16".into(),
            is_venv: true,
            prefix: "/env".into(),
            ipykernel: None,
            pyarrow: None,
            pandas: None,
            base_executable: "/usr/bin/python3".into(),
            has_ensurepip: true,
            machine: "x86_64".into(),
            site_packages: "/env/lib".into(),
        };
        let mut env = EnvInfo {
            name: "etl".into(),
            path: "/env".into(),
            python: Some(info),
            problem: None,
            state: hds_kernel::EnvState::Ready,
            hint: None,
            in_use: false,
            record: hds_kernel::EnvRecord {
                inherit: true,
                requested: strings(&["polars>=1.0"]),
                ..Default::default()
            },
        };
        let package = |name: &str, version: &str, local| Package {
            name: name.into(),
            version: version.into(),
            local,
            summary: String::new(),
            required_by: vec![],
        };
        let packages = [
            package("polars", "1.35.2", true),
            package("pip", "26.3.1", true),
            package("pandas", "3.1.2", false),
        ];
        let found = ProjectEnvironment::describe(&env, &packages).expect("describe");
        let expected = ProjectEnvironment {
            schema: SCHEMA,
            name: "etl".into(),
            python: ">=3.12,<3.13".into(),
            inherit: true,
            requirements: strings(&["polars>=1.0"]),
            locked: strings(&["polars==1.35.2"]),
            locked_for: platform(),
        };
        assert_eq!(found, expected);
        env.python = None;
        ProjectEnvironment::describe(&env, &packages).expect_err("it does not work");
    }

    /// The file comes with the project, so from someone else.
    #[test]
    fn a_description_cannot_name_addresses_paths_or_options() {
        let dir = tempfile::tempdir().expect("tmp");
        let project = dir.path();
        let folder = project.join("python/environments");
        std::fs::create_dir_all(&folder).expect("dir");
        let read = |value: serde_json::Value| {
            std::fs::write(folder.join("etl.json"), value.to_string()).expect("write");
            ProjectEnvironment::read(project, "etl").map(|e| e.expect("there"))
        };
        for bad in [
            "--index-url https://example.invalid/simple",
            "x @ https://example.invalid/x.whl",
            "../x.whl",
            "polars --no-binary=:all:",
            "-e .",
        ] {
            for field in ["requirements", "locked"] {
                let mut value = serde_json::json!({"schema": 1, "name": "etl"});
                value[field] = serde_json::json!(["polars", bad]);
                let e = read(value).expect_err(bad);
                assert!(e.starts_with("python/environments/etl.json: "), "{e}");
            }
        }
        for bad in [
            serde_json::json!({"schema": 2, "name": "etl"}),
            serde_json::json!({"schema": 1, "name": "other"}),
            serde_json::json!({"schema": 1, "name": "etl", "python": "/usr/bin/python3"}),
            serde_json::json!({"schema": 1, "name": "etl", "requirements": ["x".repeat(300_000)]}),
        ] {
            read(bad.clone()).expect_err("refused");
        }
        // A message does not repeat a whole file.
        let long = format!("x/{}", "x".repeat(100_000));
        let e = read(serde_json::json!({"schema": 1, "name": "etl", "requirements": [long]}))
            .expect_err("a path");
        assert!(e.len() < 500, "{} characters", e.len());
        // An entry does not reach into the next one, and what is not known
        // has no effect.
        let env = read(serde_json::json!({
            "schema": 1, "name": "etl", "index": "https://example.invalid",
            "requirements": ["polars \\", "pandas # why\npyarrow"],
        }))
        .expect("read");
        assert_eq!(env.requirements, ["polars", "pandas", "pyarrow"]);
        ProjectEnvironment::read(project, "../etl").expect_err("a path");
    }

    #[cfg(unix)]
    #[test]
    fn descriptions_are_not_read_or_written_through_links() {
        let dir = tempfile::tempdir().expect("tmp");
        let (project, other) = (dir.path().join("p.hdw"), dir.path().join("other"));
        std::fs::create_dir_all(project.join("python")).expect("dir");
        std::fs::create_dir_all(&other).expect("dir");
        std::fs::write(other.join("etl.json"), r#"{"schema":1,"name":"etl"}"#).expect("write");
        std::os::unix::fs::symlink(&other, project.join("python/environments")).expect("link");
        ProjectEnvironment::read(&project, "etl").expect_err("a link");
        ProjectEnvironment::names(&project).expect_err("a link");
        let env = ProjectEnvironment {
            schema: SCHEMA,
            name: "new".into(),
            ..Default::default()
        };
        env.write(&project).expect_err("a link");
        assert!(!other.join("new.json").exists());
    }
}
