//! Python for notebooks: the interpreter, the check of the bundled one,
//! environments and their packages. The work is `hds_kernel` and
//! `hds_service::python_setup`.
//!
//! Long operations report [`PythonOpEventDto`]s, the last of which says how
//! it ended. The caller chooses a number for each (`op`), so it can cancel
//! one before its first event. Sizes are signed numbers, plain `int`s in
//! Dart.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, ensure, Context, Result};
use flutter_rust_bridge::frb;
use hds_kernel::discover::{self, Origin, Search};
use hds_kernel::env::normalise_requirements;
use hds_kernel::{
    integrity, python, CancelToken, EnvInfo, EnvState, EnvStore, Integrity, KernelError,
    KernelResult, NewEnv, OpCtx, Phase, Plan, PlanItem, Progress, Protected, PythonInfo, Rebuild,
    Recreated, Request, Source,
};
use hds_service::python_setup::{self, Bindings, ProjectEnvironment, PREF_PYTHON};
use parking_lot::Mutex;

use crate::api::notebooks::project_root;
use crate::frb_generated::StreamSink;
use crate::ops::Ops;
use crate::{audit_log, export, state};

// ---- DTOs -------------------------------------------------------------------------------

pub struct PythonStatusDto {
    /// `configured` (chosen by the user), `bundled`, `copy` (the private
    /// copy of a bundled one), `development` (`HDS_PYTHON`) or `none`.
    pub source: String,
    pub executable: Option<String>,
    pub version: Option<String>,
    pub ipykernel: Option<String>,
    pub pyarrow: Option<String>,
    pub pandas: Option<String>,
    /// Why notebooks cannot run, when they cannot.
    pub problem: Option<String>,
    /// The most memory a kernel may use, in MiB.
    pub memory_limit_mb: Option<u64>,
    /// The most processor time a kernel may use, in seconds.
    pub cpu_limit_secs: Option<u64>,
    /// Whether this operating system enforces those limits.
    pub limits_enforced: bool,
    /// Whether kernels started now are cut off from the network (D14):
    /// the preference or offline mode.
    pub network_blocked: bool,
    /// The "block network access" preference on its own.
    pub network_block_setting: bool,
    /// Whether this operating system can enforce the block. Where it
    /// cannot, kernels that must be cut off are not started.
    pub network_block_available: bool,
}

/// Whether the Python that came with the app is as it was packaged. This
/// finds damage and accidental changes; it says nothing about security.
pub struct PythonIntegrityDto {
    /// `ok`, `changed`, `no_manifest` (this build has nothing to compare
    /// with) or `not_bundled`.
    pub state: String,
    /// Names relative to its folder, at most 50 of each kind.
    pub missing: Vec<String>,
    pub changed: Vec<String>,
    /// Files that were not packaged.
    pub added: Vec<String>,
    /// Every file's contents were read, not only the most important ones'.
    pub checked_full: bool,
    pub missing_total: u32,
    pub changed_total: u32,
    pub added_total: u32,
    /// Kernels do not start on it. Otherwise the differences are only worth
    /// a warning.
    pub blocks_kernels: bool,
}

/// A Python found on this computer.
pub struct PythonCandidateDto {
    pub path: String,
    /// `bundled`, `chosen`, `path`, `system`, `homebrew`, `python_org`,
    /// `pyenv`, `uv` or `conda`.
    pub origin: String,
    pub version: Option<String>,
    pub ipykernel: Option<String>,
    /// Why it cannot be used.
    pub problem: Option<String>,
}

pub struct PythonEnvDto {
    pub name: String,
    pub path: String,
    pub note: String,
    pub version: Option<String>,
    pub ipykernel: Option<String>,
    /// `ready`, `no_kernel`, `base_missing`, `base_changed`, `interrupted`,
    /// `changing`, `too_old` or `unusable`.
    pub state: String,
    /// Why it cannot be used.
    pub problem: Option<String>,
    /// A sentence about a state that does not keep it from being used.
    pub hint: Option<String>,
    /// The Python it was made from: `bundled` or `chosen`.
    pub base_kind: String,
    pub base_path: String,
    pub base_version: String,
    /// The packages of the base are visible in it.
    pub inherit: bool,
    /// Kernels use it now, so it cannot be changed.
    pub in_use: bool,
    /// What was asked for, without what those packages need.
    pub requested: Vec<String>,
    pub created_at: Option<String>,
}

pub struct PythonPackageDto {
    pub name: String,
    pub version: String,
    /// Installed in the environment itself, not seen from the base Python.
    pub local: bool,
    /// One line about it, in its makers' words.
    pub summary: String,
    /// It was asked for, not only needed by another package.
    pub requested: bool,
    /// The installed packages that need it.
    pub required_by: Vec<String>,
}

pub struct PythonNewEnvDto {
    pub name: String,
    /// The Python it is made from; none for the one notebooks use.
    pub base: Option<String>,
    /// Packages of the base (such as ipykernel) are visible in it.
    pub inherit: bool,
    pub note: String,
    /// The person agreed to a copy of the bundled Python, after an event
    /// `copy_needed`.
    pub copy_runtime: bool,
    /// The name by which the open project describes this environment
    /// ([`python_project_envs`]): the project uses the new one for it.
    pub project_name: Option<String>,
}

pub struct PythonPlanRequestDto {
    pub env: String,
    /// `install`, `uninstall` or `repair` (go back to what was there before
    /// a change that did not finish).
    pub action: String,
    /// To install: names with versions, as in a requirements file.
    pub requirements: Vec<String>,
    pub requirements_file: Option<String>,
    /// To install: wheel files.
    pub wheels: Vec<String>,
    /// Also replace what is good enough already.
    pub upgrade: bool,
    /// To remove: package names.
    pub packages: Vec<String>,
    /// Folders with the wheel files of packages. Nothing is downloaded.
    pub find_links: Vec<String>,
}

/// What a change would do. Nothing has been changed yet.
pub struct PythonPlanDto {
    /// For [`python_apply`].
    pub id: String,
    pub env: String,
    pub items: Vec<PythonPlanItemDto>,
    pub warnings: Vec<String>,
}

pub struct PythonPlanItemDto {
    pub name: String,
    /// `add`, `change` or `remove`.
    pub action: String,
    pub from: Option<String>,
    pub to: Option<String>,
    /// In bytes, when it is known.
    pub size: Option<i64>,
    /// Named by the person, not only needed by another package.
    pub requested: bool,
    /// Withdrawn by its makers.
    pub yanked: bool,
    /// The base Python has it too, and keeps its own.
    pub hides_base: bool,
}

pub struct PythonOpEventDto {
    /// While it runs: `phase`, `item` (bytes of one file, or of the whole
    /// when `name` is empty) and `log`. At its end one of `plan`, `done`,
    /// `failed`, `cancelled` and `copy_needed` (the person has to agree to a
    /// copy of the bundled Python of `total` bytes; ask, then start again
    /// with `copy_runtime`).
    pub kind: String,
    /// `copying_runtime`, `creating`, `resolving`, `downloading`,
    /// `installing` (it cannot be cancelled from here on) or `checking`.
    pub phase: Option<String>,
    /// The file of an `item`; the environment that is `done`.
    pub name: Option<String>,
    pub done: Option<i64>,
    pub total: Option<i64>,
    /// A line of `log`; the reason with `failed` and `copy_needed`.
    pub text: Option<String>,
    pub plan: Option<PythonPlanDto>,
    /// With `done`: what the person should know, such as packages that a
    /// recreated environment does not have.
    pub notes: Vec<String>,
}

pub struct PythonDeletedEnvDto {
    pub id: String,
    pub name: String,
    pub removed_at: String,
    pub bytes: i64,
}

/// A private copy of the bundled Python (AppImage).
pub struct PythonRuntimeCopyDto {
    pub id: String,
    pub path: String,
    pub bytes: i64,
    /// The environments made from it, deleted ones included.
    pub used_by: Vec<String>,
}

/// An environment the open project names or describes.
pub struct PythonProjectEnvDto {
    pub name: String,
    /// The environment of this computer it means.
    pub local: String,
    /// Whether that one exists.
    pub exists: bool,
    /// The project has a description of it, from which one can be made.
    pub described: bool,
    /// The Python versions it is for, such as `>=3.12,<3.13`; empty for any.
    pub python: String,
    pub inherit: bool,
    /// What to install in one made from the description.
    pub requirements: Vec<String>,
    /// `requirements` are the exact versions, for this kind of computer.
    pub locked: bool,
    /// Why the description cannot be used.
    pub problem: Option<String>,
}

pub struct PythonEnvSavedDto {
    /// The file in the project.
    pub path: String,
    /// False when the project already describes an environment of this name
    /// and `replace` was not set. Nothing was written then.
    pub written: bool,
}

// ---- shared -----------------------------------------------------------------------------

fn signed(n: u64) -> i64 {
    i64::try_from(n).unwrap_or(i64::MAX)
}

fn display(p: &Path) -> String {
    p.display().to_string()
}

fn protected(paths: &hds_core::AppPaths) -> Protected {
    Protected::new(std::env::current_exe().ok().as_deref(), &paths.data_dir)
}

fn env_store() -> Result<EnvStore> {
    let paths = &state::get()?.paths;
    Ok(python_setup::env_store(paths, protected(paths)))
}

/// The interpreter notebooks use when no environment is chosen.
fn base_python() -> Result<Option<python_setup::BasePython>> {
    let st = state::get()?;
    let exe = std::env::current_exe().ok();
    let store = st.store.lock();
    Ok(python_setup::base_python(&store, exe.as_deref(), &st.paths))
}

// ---- the interpreter --------------------------------------------------------------------

/// Compare the bundled Python with the manifest made when it was packaged.
/// `full` reads every file (hundreds of megabytes); otherwise names, sizes
/// and the contents of the files that matter most.
pub fn python_integrity(full: bool) -> Result<PythonIntegrityDto> {
    let dir = std::env::current_exe()
        .ok()
        .and_then(|exe| python::bundled_dir(&exe));
    integrity_of(dir.as_deref(), full)
}

fn integrity_of(dir: Option<&Path>, full: bool) -> Result<PythonIntegrityDto> {
    let found = match dir {
        None => Integrity::NotBundled,
        Some(d) if full => integrity::full(d, &CancelToken::new(), &mut |_, _| {})?,
        Some(d) => integrity::quick(d),
    };
    let (state, damage) = match found {
        Integrity::NotBundled => ("not_bundled", None),
        Integrity::NoManifest => ("no_manifest", None),
        Integrity::Ok { .. } => ("ok", None),
        Integrity::Changed(d) => ("changed", Some(d)),
    };
    let checked_full = full && matches!(state, "ok" | "changed");
    let blocks_kernels = damage.as_ref().is_some_and(|d| d.blocks_kernels());
    let d = damage.unwrap_or_default();
    let total = |n: usize| u32::try_from(n).unwrap_or(u32::MAX);
    Ok(PythonIntegrityDto {
        state: state.into(),
        missing_total: total(d.missing_total),
        changed_total: total(d.changed_total),
        added_total: total(d.added_total),
        missing: d.missing,
        changed: d.changed,
        added: d.added,
        checked_full,
        blocks_kernels,
    })
}

pub fn python_status() -> Result<PythonStatusDto> {
    let base = base_python()?;
    let source = base.as_ref().map_or("none", |b| b.source.as_str());
    let probed = base.map(|b| python::probe(&b.path).map_err(|e| e.to_string()));
    let (info, problem) = match probed {
        None => (
            None,
            Some(
                "Python is not bundled with this build yet. Choose a Python 3 interpreter that has ipykernel installed."
                    .to_string(),
            ),
        ),
        Some(Err(e)) => (None, Some(e)),
        Some(Ok(i)) => {
            let problem = (!i.can_run_kernels()).then(|| {
                "ipykernel is not installed in this Python, so notebooks cannot run".to_string()
            });
            (Some(i), problem)
        }
    };
    let get = |f: fn(&PythonInfo) -> Option<String>| info.as_ref().and_then(f);
    let store = state::get()?.store.lock();
    let limits = hds_service::notebook::kernel_limits(&store);
    Ok(PythonStatusDto {
        source: source.into(),
        executable: get(|i| Some(display(&i.executable))),
        version: get(|i| Some(i.version.clone())),
        ipykernel: get(|i| i.ipykernel.clone()),
        pyarrow: get(|i| i.pyarrow.clone()),
        pandas: get(|i| i.pandas.clone()),
        problem,
        memory_limit_mb: limits.memory_mb,
        cpu_limit_secs: limits.cpu_secs,
        limits_enforced: hds_kernel::LIMITS_ENFORCED,
        network_blocked: limits.block_network,
        network_block_setting: store
            .get_pref::<bool>(hds_service::notebook::PREF_BLOCK_NETWORK)
            .ok()
            .flatten()
            .unwrap_or(false),
        network_block_available: hds_kernel::NETWORK_BLOCK_AVAILABLE,
    })
}

/// Cut Python kernels and scripts off from the network even when the app
/// is online (offline mode always does). Applies to kernels started
/// afterwards, in the editor and in pipeline runs.
pub fn python_set_block_network(blocked: bool) -> Result<PythonStatusDto> {
    audit_log::record(
        "settings",
        if blocked {
            "blocked network access for Python"
        } else {
            "allowed network access for Python"
        },
        "python",
        "",
        python_set_block_network_unaudited(blocked),
    )
}

fn python_set_block_network_unaudited(blocked: bool) -> Result<PythonStatusDto> {
    state::get()?
        .store
        .lock()
        .set_pref(hds_service::notebook::PREF_BLOCK_NETWORK, &blocked)?;
    python_status()
}

/// The most memory (MiB) and processor time (seconds) a kernel may use;
/// `None` for no limit. Applies to kernels started afterwards, in the
/// editor and in pipeline runs.
pub fn python_set_limits(memory_mb: Option<u64>, cpu_secs: Option<u64>) -> Result<PythonStatusDto> {
    let detail = format!(
        "memory {}, processor time {}",
        memory_mb.map_or("none".into(), |m| format!("{m} MiB")),
        cpu_secs.map_or("none".into(), |c| format!("{c} s"))
    );
    audit_log::record(
        "settings",
        "changed the Python kernel limits",
        "python",
        &detail,
        python_set_limits_unaudited(memory_mb, cpu_secs),
    )
}

fn python_set_limits_unaudited(
    memory_mb: Option<u64>,
    cpu_secs: Option<u64>,
) -> Result<PythonStatusDto> {
    if let Some(m) = memory_mb {
        ensure!(
            (512..=4 * 1024 * 1024).contains(&m),
            "a kernel memory limit must be between 512 MiB and 4 TiB"
        );
    }
    if let Some(c) = cpu_secs {
        ensure!(
            (10..=30 * 24 * 3600).contains(&c),
            "a processor time limit must be between 10 seconds and 30 days"
        );
    }
    let st = state::get()?;
    let store = st.store.lock();
    store.set_pref(
        hds_service::notebook::PREF_LIMIT_MEMORY,
        &memory_mb.unwrap_or(0),
    )?;
    store.set_pref(
        hds_service::notebook::PREF_LIMIT_CPU,
        &cpu_secs.unwrap_or(0),
    )?;
    drop(store);
    python_status()
}

/// Use `path` as the base interpreter (checked first), or clear the choice.
pub fn python_set_interpreter(path: Option<String>) -> Result<PythonStatusDto> {
    let st = state::get()?;
    match path {
        Some(p) => {
            let info = python::probe(Path::new(&p)).map_err(|e| anyhow!(e.to_string()))?;
            st.store
                .lock()
                .set_pref(PREF_PYTHON, &display(&info.executable))?;
        }
        // An empty value means no choice.
        None => st.store.lock().set_pref(PREF_PYTHON, &String::new())?,
    }
    python_status()
}

/// The Pythons on this computer. Runs each of them, so it takes a while.
pub fn python_discover() -> Result<Vec<PythonCandidateDto>> {
    let st = state::get()?;
    let bundled = std::env::current_exe()
        .ok()
        .and_then(|exe| python::bundled_candidate(&exe));
    let chosen = st.store.lock().get_pref::<String>(PREF_PYTHON)?;
    let known = bundled
        .map(|p| (p, Origin::Bundled))
        .into_iter()
        .chain(
            chosen
                .filter(|p| !p.is_empty())
                .map(|p| (PathBuf::from(p), Origin::Chosen)),
        )
        .collect();
    let search = Search {
        home: std::env::home_dir().context("your home folder is not known")?,
        known,
        exclude: project_root().into_iter().collect(),
    };
    Ok(discover::discover(&search, &CancelToken::new())
        .into_iter()
        .map(|c| {
            let (info, problem) = match c.info {
                Ok(i) => (Some(i), None),
                Err(e) => (None, Some(e)),
            };
            PythonCandidateDto {
                path: display(&c.path),
                origin: match c.origin {
                    Origin::Bundled => "bundled",
                    Origin::Chosen => "chosen",
                    Origin::Path => "path",
                    Origin::System => "system",
                    Origin::Homebrew => "homebrew",
                    Origin::PythonOrg => "python_org",
                    Origin::Pyenv => "pyenv",
                    Origin::Uv => "uv",
                    Origin::Conda => "conda",
                }
                .into(),
                version: info.as_ref().map(|i| i.version.clone()),
                ipykernel: info.and_then(|i| i.ipykernel),
                problem,
            }
        })
        .collect())
}

// ---- environments -----------------------------------------------------------------------

fn env_dto(e: EnvInfo) -> PythonEnvDto {
    PythonEnvDto {
        state: match e.state {
            EnvState::Ready => "ready",
            EnvState::NoKernel => "no_kernel",
            EnvState::BaseMissing => "base_missing",
            EnvState::BaseChanged => "base_changed",
            EnvState::Interrupted => "interrupted",
            EnvState::Changing => "changing",
            EnvState::TooOld => "too_old",
            EnvState::Unusable => "unusable",
        }
        .into(),
        base_kind: match e.record.base.kind {
            hds_kernel::BaseKind::Bundled => "bundled",
            hds_kernel::BaseKind::Chosen => "chosen",
        }
        .into(),
        name: e.name,
        path: display(&e.path),
        note: e.record.note,
        version: e.python.as_ref().map(|p| p.version.clone()),
        ipykernel: e.python.and_then(|p| p.ipykernel),
        problem: e.problem,
        hint: e.hint,
        base_path: display(&e.record.base.path),
        base_version: e.record.base.version,
        inherit: e.record.inherit,
        in_use: e.in_use,
        requested: e.record.requested,
        created_at: e.record.created_at,
    }
}

pub fn python_envs() -> Result<Vec<PythonEnvDto>> {
    Ok(env_store()?.list()?.into_iter().map(env_dto).collect())
}

fn env_info(name: &str) -> Result<EnvInfo> {
    let found = env_store()?.list()?.into_iter().find(|e| e.name == name);
    found.ok_or_else(|| anyhow!("environment {name:?} was not found"))
}

/// The name in a requirement or of a package, as pip compares names.
fn package_name(text: &str) -> String {
    let end = text
        .find(|c: char| !(c.is_ascii_alphanumeric() || "-_.".contains(c)))
        .unwrap_or(text.len());
    let words: Vec<_> = text[..end]
        .split(['-', '_', '.'])
        .filter(|w| !w.is_empty())
        .collect();
    words.join("-").to_ascii_lowercase()
}

pub fn python_env_packages(name: String) -> Result<Vec<PythonPackageDto>> {
    let packages = env_store()?.packages(&name)?;
    let requested: BTreeSet<_> = env_info(&name)?
        .record
        .requested
        .iter()
        .map(|r| package_name(r))
        .collect();
    Ok(packages
        .into_iter()
        .map(|p| PythonPackageDto {
            requested: p.local && requested.contains(&package_name(&p.name)),
            name: p.name,
            version: p.version,
            local: p.local,
            summary: p.summary,
            required_by: p.required_by,
        })
        .collect())
}

pub fn python_env_set_note(name: String, note: String) -> Result<()> {
    Ok(env_store()?.set_note(&name, &note)?)
}

/// The person has seen that the base Python was updated (`base_changed`).
pub fn python_env_accept_base(name: String) -> Result<()> {
    Ok(env_store()?.accept_base(&name)?)
}

/// Write `name==version` lines for the environment's own packages to `path`.
/// An existing file is refused unless `overwrite` says that the person agreed
/// to replace it.
pub fn python_env_export(name: String, path: String, overwrite: bool) -> Result<()> {
    let text = env_store()?.export_requirements(&name)?;
    export::write(&path, overwrite, text.as_bytes())
}

/// Move the environment aside (to `.deleted/`); nothing is erased.
pub fn python_env_retire(name: String) -> Result<String> {
    let moved = env_store().and_then(|s| Ok(s.retire(&name)?));
    audited("removed a Python environment", &name, "", moved).map(|p| display(&p))
}

/// The environments that were moved aside.
pub fn python_envs_deleted() -> Result<Vec<PythonDeletedEnvDto>> {
    Ok(env_store()?
        .deleted()?
        .into_iter()
        .map(|d| PythonDeletedEnvDto {
            id: d.id,
            name: d.name,
            removed_at: d
                .removed_at
                .to_rfc3339_opts(chrono::SecondsFormat::Secs, true),
            bytes: signed(d.bytes),
        })
        .collect())
}

pub fn python_env_restore(id: String) -> Result<PythonEnvDto> {
    let env = env_store().and_then(|s| Ok(s.restore(&id)?));
    audited("restored a Python environment", &id, "", env).map(env_dto)
}

/// Delete an environment that was moved aside, for good. `typed_name` is
/// its name as the person typed it. Returns the bytes that are free now.
pub fn python_env_erase(id: String, typed_name: String) -> Result<i64> {
    let bytes = env_store().and_then(|s| Ok(s.erase(&id, &typed_name)?));
    audited("erased a Python environment", &id, "", bytes).map(signed)
}

/// The private copies of the bundled Python that an AppImage made.
pub fn python_runtime_copies() -> Result<Vec<PythonRuntimeCopyDto>> {
    Ok(env_store()?
        .runtime_copies()?
        .into_iter()
        .map(|c| PythonRuntimeCopyDto {
            id: c.id,
            path: display(&c.path),
            bytes: signed(c.bytes),
            used_by: c.used_by,
        })
        .collect())
}

/// Delete a copy that no environment needs. Returns the bytes that are free
/// now.
pub fn python_runtime_copy_remove(id: String) -> Result<i64> {
    let bytes = env_store().and_then(|s| Ok(s.remove_runtime_copy(&id)?));
    audited("removed a copy of Python", &id, "", bytes).map(signed)
}

fn audited<T>(action: &str, target: &str, detail: &str, result: Result<T>) -> Result<T> {
    audit_log::record("notebooks", action, target, detail, result)
}

// ---- environments of the open project ----------------------------------------------------

fn text_error(e: String) -> anyhow::Error {
    anyhow!(e)
}

/// The environments the open project describes, and the names for which an
/// environment was chosen.
pub fn python_project_envs() -> Result<Vec<PythonProjectEnvDto>> {
    let root = project_root()?;
    let chosen = Bindings::new(&state::get()?.paths)
        .of(&root)
        .map_err(text_error)?;
    let described = ProjectEnvironment::names(&root).map_err(text_error)?;
    let names: BTreeSet<String> = described
        .iter()
        .cloned()
        .chain(chosen.keys().cloned())
        .collect();
    let store = env_store()?;
    Ok(names
        .into_iter()
        .map(|name| {
            let local = chosen.get(&name).unwrap_or(&name).clone();
            let (env, problem) = match ProjectEnvironment::read(&root, &name) {
                Ok(env) => (env, None),
                Err(e) => (None, Some(e)),
            };
            PythonProjectEnvDto {
                exists: store.path(&local).is_ok_and(|p| p.is_dir()),
                local,
                described: described.contains(&name),
                python: env.as_ref().map(|e| e.python.clone()).unwrap_or_default(),
                inherit: env.as_ref().is_some_and(|e| e.inherit),
                requirements: env
                    .as_ref()
                    .map(|e| e.to_install().to_vec())
                    .unwrap_or_default(),
                locked: env.as_ref().is_some_and(ProjectEnvironment::is_locked_here),
                problem,
                name,
            }
        })
        .collect())
}

/// Use the environment `local` where the open project says `declared`;
/// `None` goes back to the one of that name. Kernels that run keep theirs.
pub fn python_env_bind(declared: String, local: Option<String>) -> Result<()> {
    let root = project_root()?;
    if let Some(local) = &local {
        env_store()?.interpreter(local)?;
    }
    Bindings::new(&state::get()?.paths)
        .bind(&root, &declared, local.as_deref())
        .map_err(text_error)
}

/// Describe the environment in the open project, so that others can make
/// one like it: names and versions of packages only. A description of the
/// same name stays unless `replace` is set.
pub fn python_env_save_to_project(name: String, replace: bool) -> Result<PythonEnvSavedDto> {
    let root = project_root()?;
    let packages = env_store()?.packages(&name)?;
    let env = ProjectEnvironment::describe(&env_info(&name)?, &packages).map_err(text_error)?;
    let taken = ProjectEnvironment::names(&root).map_err(text_error)?;
    let written = replace || !taken.contains(&name);
    let path = if written {
        env.write(&root).map_err(text_error)?
    } else {
        root.join("python")
            .join("environments")
            .join(format!("{name}.json"))
    };
    Ok(PythonEnvSavedDto {
        path: display(&path),
        written,
    })
}

// ---- long operations ----------------------------------------------------------------------

type Emit<'a> = &'a mut dyn FnMut(PythonOpEventDto);

fn event(kind: &str) -> PythonOpEventDto {
    PythonOpEventDto {
        kind: kind.into(),
        phase: None,
        name: None,
        done: None,
        total: None,
        text: None,
        plan: None,
        notes: Vec::new(),
    }
}

/// An operation that did what it was to do.
fn done(env: &str, notes: Vec<String>) -> PythonOpEventDto {
    PythonOpEventDto {
        name: Some(env.into()),
        notes,
        ..event("done")
    }
}

fn progress_event(p: Progress) -> PythonOpEventDto {
    match p {
        Progress::Phase(p) => PythonOpEventDto {
            phase: Some(
                match p {
                    Phase::CopyingRuntime => "copying_runtime",
                    Phase::Creating => "creating",
                    Phase::Resolving => "resolving",
                    Phase::Downloading => "downloading",
                    Phase::Installing => "installing",
                    Phase::Checking => "checking",
                }
                .into(),
            ),
            ..event("phase")
        },
        Progress::Item { name, done, total } => PythonOpEventDto {
            name: Some(name),
            done: Some(signed(done)),
            total: total.map(signed),
            ..event("item")
        },
        Progress::Log(line) => PythonOpEventDto {
            text: Some(line),
            ..event("log")
        },
    }
}

static OPS: Ops = Ops::new();

/// Stop an operation. It ends with `cancelled`, unless it is `installing`
/// already or has ended.
pub fn python_op_cancel(op: i64) {
    OPS.cancel(op);
}

/// Stop every operation and wait up to `timeout_ms` for them to end; one
/// that is `installing` is given that time. False when one still runs.
pub fn python_ops_stop(timeout_ms: i64) -> bool {
    OPS.stop(Duration::from_millis(
        u64::try_from(timeout_ms).unwrap_or(0),
    ))
}

/// Run `work` and report how it ended. An error is an event as well: one
/// returned beside a stream reaches no caller in Dart.
fn run_op(op: i64, emit: Emit, work: impl FnOnce(&mut OpCtx) -> Result<PythonOpEventDto>) {
    let result = OPS.begin(op).and_then(|(token, _running)| {
        let mut ctx = OpCtx::new(token, |p| emit(progress_event(p)));
        if ctx.cancel.is_cancelled() {
            return Err(KernelError::Cancelled.into());
        }
        work(&mut ctx)
    });
    emit(match result {
        Ok(end) => end,
        Err(e) => match e.downcast_ref::<KernelError>() {
            Some(KernelError::Cancelled) => event("cancelled"),
            Some(KernelError::RuntimeCopyNeeded { bytes }) => PythonOpEventDto {
                total: Some(signed(*bytes)),
                text: Some(e.to_string()),
                ..event("copy_needed")
            },
            _ => PythonOpEventDto {
                text: Some(format!("{e:#}")),
                ..event("failed")
            },
        },
    });
}

/// Log a change that was made or that failed. One that only waits for an
/// answer, or that the person stopped, changed nothing.
fn log_change<T>(
    action: &str,
    target: &str,
    detail: &str,
    result: KernelResult<T>,
) -> KernelResult<T> {
    if !matches!(
        result,
        Err(KernelError::Cancelled | KernelError::RuntimeCopyNeeded { .. })
    ) {
        let outcome = result.as_ref().map(|_| ()).map_err(|_| anyhow!("failed"));
        // The result itself goes to the person.
        let _ = audited(action, target, detail, outcome);
    }
    result
}

/// The interpreter at `path`, or the one notebooks use.
fn chosen_base(path: Option<String>) -> Result<PathBuf> {
    match path.filter(|p| !p.trim().is_empty()) {
        Some(p) => Ok(PathBuf::from(p)),
        None => base_python()?
            .map(|b| b.path)
            .ok_or_else(|| anyhow!(python_setup::NO_PYTHON)),
    }
}

fn offline(find_links: Vec<String>) -> Source {
    Source::Offline {
        find_links: find_links.into_iter().map(PathBuf::from).collect(),
    }
}

/// Make an environment.
pub fn python_env_create(op: i64, spec: PythonNewEnvDto, sink: StreamSink<PythonOpEventDto>) {
    python_env_create_with(op, spec, &mut |e| {
        let _ = sink.add(e);
    });
}

/// `python_env_create` with events passed to `emit` (used by tests).
#[frb(ignore)]
pub fn python_env_create_with(op: i64, spec: PythonNewEnvDto, emit: Emit) {
    run_op(op, emit, |ctx| {
        let new = NewEnv {
            name: spec.name.trim().to_string(),
            base: chosen_base(spec.base)?,
            inherit: spec.inherit,
            note: spec.note,
            copy_runtime: spec.copy_runtime,
        };
        // Known before anything is made.
        let project = match &spec.project_name {
            Some(declared) => Some((project_root()?, declared)),
            None => None,
        };
        let made = env_store()?.create_with(&new, ctx);
        let env = log_change("created a Python environment", &new.name, "", made)?;
        let mut notes: Vec<String> = env.problem.into_iter().chain(env.hint).collect();
        if let Some((root, declared)) = project {
            // Also clears an older choice for a name that is this one's.
            if let Err(e) =
                Bindings::new(&state::get()?.paths).bind(&root, declared, Some(&new.name))
            {
                notes.push(format!("the project does not use it for {declared:?}: {e}"));
            }
        }
        Ok(done(&new.name, notes))
    });
}

/// Make the environment anew, from `base` (none: the Python notebooks use)
/// and with the packages it had. The old one is moved aside. `find_links`
/// are folders with wheel files; nothing is downloaded.
#[allow(clippy::too_many_arguments)]
pub fn python_env_recreate(
    op: i64,
    name: String,
    base: Option<String>,
    inherit: bool,
    same_versions: bool,
    copy_runtime: bool,
    find_links: Vec<String>,
    sink: StreamSink<PythonOpEventDto>,
) {
    let how = Recreate {
        base,
        inherit,
        same_versions,
        copy_runtime,
        find_links,
    };
    python_env_recreate_with(op, name, how, &mut |e| {
        let _ = sink.add(e);
    });
}

/// How [`python_env_recreate_with`] makes an environment anew.
#[frb(ignore)]
#[derive(Default)]
pub struct Recreate {
    pub base: Option<String>,
    pub inherit: bool,
    pub same_versions: bool,
    pub copy_runtime: bool,
    pub find_links: Vec<String>,
}

/// `python_env_recreate` with events passed to `emit` (used by tests).
#[frb(ignore)]
pub fn python_env_recreate_with(op: i64, name: String, how: Recreate, emit: Emit) {
    run_op(op, emit, |ctx| {
        let rebuild = Rebuild {
            base: chosen_base(how.base)?,
            inherit: how.inherit,
            same_versions: how.same_versions,
            copy_runtime: how.copy_runtime,
        };
        let made = env_store()?.recreate(&name, &rebuild, &offline(how.find_links), ctx);
        let made = log_change("recreated a Python environment", &name, "", made)?;
        Ok(done(&name, left_out(made)))
    });
}

fn left_out(made: Recreated) -> Vec<String> {
    let mut notes: Vec<String> = made.env.problem.into_iter().chain(made.env.hint).collect();
    if !made.left_out.is_empty() {
        notes.push(format!("not installed: {}", made.left_out.join(", ")));
    }
    notes
}

/// Make an environment `to` with the packages of `from`.
pub fn python_env_duplicate(
    op: i64,
    from: String,
    to: String,
    find_links: Vec<String>,
    sink: StreamSink<PythonOpEventDto>,
) {
    python_env_duplicate_with(op, from, to, find_links, &mut |e| {
        let _ = sink.add(e);
    });
}

/// `python_env_duplicate` with events passed to `emit` (used by tests).
#[frb(ignore)]
pub fn python_env_duplicate_with(
    op: i64,
    from: String,
    to: String,
    find_links: Vec<String>,
    emit: Emit,
) {
    run_op(op, emit, |ctx| {
        let to = to.trim();
        let made = env_store()?.duplicate(&from, to, &offline(find_links), ctx);
        let detail = format!("copy of {from}");
        let made = log_change("created a Python environment", to, &detail, made)?;
        Ok(done(to, left_out(made)))
    });
}

// ---- planned changes ----------------------------------------------------------------------

/// Plans wait here for the person's answer.
static PLANS: Mutex<Vec<(Instant, Plan)>> = Mutex::new(Vec::new());
const MAX_PLANS: usize = 8;
const PLAN_LIFETIME: Duration = Duration::from_secs(30 * 60);

fn keep_plan(plan: Plan) {
    let mut plans = PLANS.lock();
    plans.retain(|(at, _)| at.elapsed() < PLAN_LIFETIME);
    if plans.len() >= MAX_PLANS {
        plans.remove(0);
    }
    plans.push((Instant::now(), plan));
}

fn take_plan(id: &str) -> Result<(Instant, Plan)> {
    let mut plans = PLANS.lock();
    plans.retain(|(at, _)| at.elapsed() < PLAN_LIFETIME);
    let i = plans.iter().position(|(_, p)| p.id.to_string() == id);
    i.map(|i| plans.remove(i))
        .ok_or_else(|| anyhow!("these changes were planned too long ago; plan them again"))
}

fn plan_dto(p: &Plan) -> PythonPlanDto {
    let items = |action: &'static str, items: &[PlanItem]| {
        items
            .iter()
            .map(|i| PythonPlanItemDto {
                name: i.name.clone(),
                action: action.into(),
                from: i.from.clone(),
                to: i.to.clone(),
                size: i.size.map(signed),
                requested: i.requested,
                yanked: i.yanked,
                hides_base: i.hides_base,
            })
            .collect::<Vec<_>>()
    };
    PythonPlanDto {
        id: p.id.to_string(),
        env: p.env.clone(),
        items: [
            items("add", &p.add),
            items("change", &p.change),
            items("remove", &p.remove),
        ]
        .into_iter()
        .flatten()
        .collect(),
        warnings: p.warnings.clone(),
    }
}

/// The lines of a requirements file, checked.
fn requirements_in(file: &Path) -> Result<Vec<String>> {
    const MAX: u64 = 1024 * 1024;
    if !std::fs::metadata(file).is_ok_and(|m| m.is_file() && m.len() <= MAX) {
        bail!("{} is not a requirements file", file.display());
    }
    let text = std::fs::read_to_string(file).with_context(|| display(file))?;
    Ok(normalise_requirements(&text)?
        .lines()
        .map(str::to_string)
        .collect())
}

fn request(r: PythonPlanRequestDto) -> Result<(Request, Source)> {
    let request = match r.action.as_str() {
        "install" => {
            let mut requirements = r.requirements;
            if let Some(file) = &r.requirements_file {
                requirements.extend(requirements_in(Path::new(file))?);
            }
            Request::Install {
                requirements,
                wheels: r.wheels.into_iter().map(PathBuf::from).collect(),
                upgrade: r.upgrade,
            }
        }
        "uninstall" => Request::Uninstall {
            packages: r.packages,
        },
        "repair" => Request::Repair,
        other => bail!("{other:?} is not a change of an environment"),
    };
    Ok((request, offline(r.find_links)))
}

/// Work out what a change would do. Nothing is changed. Ends with `plan`.
pub fn python_plan(op: i64, request: PythonPlanRequestDto, sink: StreamSink<PythonOpEventDto>) {
    python_plan_with(op, request, &mut |e| {
        let _ = sink.add(e);
    });
}

/// `python_plan` with events passed to `emit` (used by tests).
#[frb(ignore)]
pub fn python_plan_with(op: i64, wanted: PythonPlanRequestDto, emit: Emit) {
    run_op(op, emit, |ctx| {
        let env = wanted.env.clone();
        let (request, source) = request(wanted)?;
        let plan = env_store()?.plan(&env, &request, &source, ctx)?;
        let dto = plan_dto(&plan);
        keep_plan(plan);
        Ok(PythonOpEventDto {
            plan: Some(dto),
            ..event("plan")
        })
    });
}

/// Names and versions, for the audit log.
fn summary(p: &Plan) -> String {
    let version = |v: &Option<String>| v.clone().unwrap_or_default();
    let added = p
        .add
        .iter()
        .map(|i| format!("added {} {}", i.name, version(&i.to)));
    let changed = p.change.iter().map(|i| {
        let (from, to) = (version(&i.from), version(&i.to));
        format!("changed {} {from} to {to}", i.name)
    });
    let removed = p
        .remove
        .iter()
        .map(|i| format!("removed {} {}", i.name, version(&i.from)));
    added
        .chain(changed)
        .chain(removed)
        .collect::<Vec<_>>()
        .join(", ")
}

/// Make the planned change `plan_id`. It is refused when the environment
/// has changed since, or is in use. `notes` of the end say which packages do
/// not fit together.
pub fn python_apply(op: i64, plan_id: String, sink: StreamSink<PythonOpEventDto>) {
    python_apply_with(op, plan_id, &mut |e| {
        let _ = sink.add(e);
    });
}

/// `python_apply` with events passed to `emit` (used by tests).
#[frb(ignore)]
pub fn python_apply_with(op: i64, plan_id: String, emit: Emit) {
    run_op(op, emit, |ctx| {
        let store = env_store()?;
        let (at, plan) = take_plan(&plan_id)?;
        let applied = store.apply(&plan, ctx);
        let applied = log_change(
            "changed Python packages",
            &plan.env,
            &summary(&plan),
            applied,
        );
        if matches!(applied, Err(KernelError::Busy(_) | KernelError::Cancelled)) {
            // Nothing was done, and it may be tried again.
            PLANS.lock().push((at, plan));
            return Err(applied
                .map(|_| ())
                .err()
                .map_or_else(|| anyhow!("the change was not made"), anyhow::Error::from));
        }
        Ok(done(&plan.env, applied?.problems))
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_a_check_of_the_bundled_python_found_is_passed_on() {
        let none = integrity_of(None, true).expect("check");
        assert_eq!(none.state, "not_bundled");
        assert!(!none.checked_full && !none.blocks_kernels);

        let dir = tempfile::tempdir().expect("tmp");
        for full in [false, true] {
            let d = integrity_of(Some(dir.path()), full).expect("check");
            assert_eq!(d.state, "no_manifest");
            assert!(!d.checked_full && !d.blocks_kernels, "nothing was compared");
        }
        std::fs::write(dir.path().join(integrity::MANIFEST), "damaged").expect("write");
        let d = integrity_of(Some(dir.path()), true).expect("check");
        assert_eq!(d.state, "changed");
        assert_eq!(d.changed, [integrity::MANIFEST]);
        assert_eq!((d.missing_total, d.changed_total, d.added_total), (0, 1, 0));
        assert!(d.checked_full && d.blocks_kernels);
    }

    #[test]
    fn package_names_are_compared_as_pip_does() {
        for (text, name) in [
            ("Zope.Interface>=5", "zope-interface"),
            ("a_b==1", "a-b"),
            ("polars[all]>=1", "polars"),
            ("polars", "polars"),
        ] {
            assert_eq!(package_name(text), name);
        }
    }

    fn end(op: i64, work: impl FnOnce(&mut OpCtx) -> Result<PythonOpEventDto>) -> PythonOpEventDto {
        let mut events = Vec::new();
        run_op(op, &mut |e| events.push(e), work);
        assert_eq!(events.len(), 1);
        events.remove(0)
    }

    #[test]
    fn an_operation_ends_with_what_happened() {
        assert_eq!(end(1, |_| Ok(done("etl", vec![]))).kind, "done");
        let e = end(1, |_| {
            Err(KernelError::RuntimeCopyNeeded { bytes: 5_000_000 }.into())
        });
        assert_eq!((e.kind.as_str(), e.total), ("copy_needed", Some(5_000_000)));
        let e = end(1, |_| bail!("no"));
        assert_eq!((e.kind.as_str(), e.text.as_deref()), ("failed", Some("no")));

        // Cancelled before it began, and only that one.
        python_op_cancel(2);
        assert_eq!(end(2, |_| panic!("it must not begin")).kind, "cancelled");
        assert_eq!(end(2, |_| Ok(done("etl", vec![]))).kind, "done");

        // Cancelled while it runs; its number is taken meanwhile.
        let e = end(3, |ctx| {
            assert_eq!(end(3, |_| Ok(event("done"))).kind, "failed");
            assert!(!ctx.cancel.is_cancelled());
            python_op_cancel(3);
            assert!(ctx.cancel.is_cancelled());
            Err(KernelError::Cancelled.into())
        });
        assert_eq!(e.kind, "cancelled");
    }
}
