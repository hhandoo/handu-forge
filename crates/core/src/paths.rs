//! Locations of user data.
//!
//! User data never lives inside the installation directory, so upgrading or
//! reinstalling the application cannot remove it. Each kind of data has a
//! folder of its own (ADR-0062):
//!
//! ```text
//! <config_dir>/
//!   locations.json      where new projects go, once the user changed it
//! <data_dir>/
//!   app.sqlite          application metadata (preferences, recent projects,
//!                       connection profiles, update state)
//!   runtime.sqlite      schedules and run history
//!   approval.key        this computer's secret for approvals
//!   credentials.vault.json, trusted-notebooks.json,
//!   approved-pipeline-activities.json
//!   backups/            automatic backups taken before migrations
//!   warehouses/, python-envs/, runtimes/, bin/
//!   hosts/, runtime/    locks of the processes that use this data
//! <state_dir>/          kernels/, lang/
//! <log_dir>/            rotating local log files (never uploaded)
//! <cache_dir>/          disposable data: updates/, spark/, python-sdk/, …
//! <projects_dir>/       where new projects go (visible: they are the
//!                       user's documents)
//! ```
//!
//! | | Linux | Windows | macOS |
//! | --- | --- | --- | --- |
//! | config | `$XDG_CONFIG_HOME/handuforge` | `%LOCALAPPDATA%\handuFORGE\config` | `~/Library/Application Support/com.handu.handuforge/config` |
//! | data | `$XDG_DATA_HOME/handuforge` | `…\data` | `…/data` |
//! | state | `$XDG_STATE_HOME/handuforge` | `…\state` | `…/state` |
//! | logs | `<state>/logs` | `…\logs` | `~/Library/Logs/handuFORGE` |
//! | cache | `$XDG_CACHE_HOME/handuforge` | `…\cache` | `~/Library/Caches/com.handu.handuforge` |
//! | projects | `~/handuFORGE` | `%USERPROFILE%\handuFORGE` | `~/handuFORGE` |
//!
//! `hosts/` and `runtime/` are in the data folder on purpose: processes that
//! agree on the data must find the same locks, whatever other folders they
//! were started with.
//!
//! Ask [`AppPaths`] for these places instead of joining names to `data_dir`.
//! Data of earlier versions is found by [`AppPaths::locate`] and used where
//! it is until it has been moved; nothing here moves or changes it.
//!
//! `HDS_DATA_DIR` puts everything under one root, for portable installs and
//! tests.

use crate::error::{CoreError, CoreResult};
use serde::{Deserialize, Serialize};
use std::ffi::OsString;
use std::path::{Path, PathBuf};

/// The app's folder name on Windows, in `~/Library/Logs`, and for projects in
/// the home folder.
pub const APP_FOLDER: &str = "handuFORGE";

/// The app's folder name on Linux.
const UNIX_FOLDER: &str = "handuforge";

/// The data folder's name before the rename (ADR-0055).
pub const LEGACY_DATA_FOLDER_NAME: &str = "handu Data Studio";

/// The organisation in the old folders' paths on Windows and macOS. Kept only
/// to find those folders; it is not the publisher
/// ([`crate::identity::PUBLISHER`]).
pub const LEGACY_ORGANISATION: &str = "Handu Corporation";

/// Where macOS kept the files of the sandboxed 0.1.0 alphas, whose bundle id
/// was `com.handu.datastudio`, under the home folder (ADR-0060).
const LEGACY_CONTAINER: &str = "Library/Containers/com.handu.datastudio/Data";

/// The folders in use. Which places are in which folder: see the methods.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppPaths {
    /// Settings kept as files.
    pub config_dir: PathBuf,
    /// What must not be lost.
    pub data_dir: PathBuf,
    /// What running processes keep for this computer only.
    pub state_dir: PathBuf,
    pub log_dir: PathBuf,
    /// What the app can make again.
    pub cache_dir: PathBuf,
    /// The folder offered for new projects.
    pub projects_dir: PathBuf,
}

/// Which earlier version's folders these are.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LegacyKind {
    /// Named before the rename to handuFORGE.
    OldName,
    /// Windows and macOS: under the folder of [`LEGACY_ORGANISATION`].
    OldCompanyFolder,
    /// The container of a sandboxed macOS alpha.
    MacSandbox,
}

/// Folders an earlier version used; read only by the relocation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LegacyInstall {
    pub kind: LegacyKind,
    pub paths: AppPaths,
}

/// Which folders to use, and what else was found.
#[derive(Debug, Clone)]
pub struct Resolved {
    /// What to use now.
    pub paths: AppPaths,
    /// The new layout.
    pub target: AppPaths,
    /// Data that still has to move to `target`. When there is some, `paths`
    /// are its folders.
    pub pending: Option<LegacyInstall>,
    /// Data folders of earlier versions that are not in use.
    pub also_found: Vec<PathBuf>,
    /// The folders come from `HDS_DATA_DIR`; nothing is ever moved then.
    pub is_override: bool,
}

/// The folder rules of an operating system.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Os {
    Linux,
    Windows,
    Mac,
}

impl Os {
    fn current() -> Self {
        if cfg!(windows) {
            Os::Windows
        } else if cfg!(target_os = "macos") {
            Os::Mac
        } else {
            Os::Linux
        }
    }
}

/// The user's base folders, as the operating system names them.
#[derive(Debug, Clone)]
struct Bases {
    home: PathBuf,
    config: PathBuf,
    /// Roaming on Windows.
    data: PathBuf,
    data_local: PathBuf,
    state: PathBuf,
    cache: PathBuf,
}

impl Bases {
    fn of_this_user() -> CoreResult<Self> {
        let dirs = directories::BaseDirs::new().ok_or(CoreError::NoDataDirectory)?;
        Ok(Self {
            home: dirs.home_dir().to_path_buf(),
            config: dirs.config_dir().to_path_buf(),
            data: dirs.data_dir().to_path_buf(),
            data_local: dirs.data_local_dir().to_path_buf(),
            // Only Linux has one; the layouts of the others do not use it.
            state: dirs
                .state_dir()
                .unwrap_or_else(|| dirs.data_local_dir())
                .to_path_buf(),
            cache: dirs.cache_dir().to_path_buf(),
        })
    }

    /// The new layout.
    fn target(&self, os: Os) -> AppPaths {
        let projects_dir = self.home.join(APP_FOLDER);
        match os {
            Os::Linux => {
                let state_dir = self.state.join(UNIX_FOLDER);
                AppPaths {
                    config_dir: self.config.join(UNIX_FOLDER),
                    data_dir: self.data.join(UNIX_FOLDER),
                    log_dir: state_dir.join("logs"),
                    state_dir,
                    cache_dir: self.cache.join(UNIX_FOLDER),
                    projects_dir,
                }
            }
            // Not the roaming folder: warehouses and environments belong to
            // this computer and can be large.
            Os::Windows => {
                let root = self.data_local.join(APP_FOLDER);
                AppPaths {
                    config_dir: root.join("config"),
                    data_dir: root.join("data"),
                    state_dir: root.join("state"),
                    log_dir: root.join("logs"),
                    cache_dir: root.join("cache"),
                    projects_dir,
                }
            }
            Os::Mac => {
                let root = self.data.join(crate::identity::APP_ID);
                AppPaths {
                    config_dir: root.join("config"),
                    data_dir: root.join("data"),
                    state_dir: root.join("state"),
                    log_dir: self.home.join("Library/Logs").join(APP_FOLDER),
                    cache_dir: self.cache.join(crate::identity::APP_ID),
                    projects_dir,
                }
            }
        }
    }

    /// The folders of an install called `folder`, as versions up to 0.2.1
    /// chose them (`directories::ProjectDirs` with [`LEGACY_ORGANISATION`]).
    fn legacy(&self, os: Os, folder: &str) -> AppPaths {
        let (data_dir, log_dir, cache_dir) = match os {
            Os::Linux => {
                let name = folder.to_lowercase().replace(' ', "");
                (
                    self.data.join(&name),
                    self.data_local.join(&name).join("logs"),
                    self.cache.join(&name),
                )
            }
            Os::Windows => {
                let inside = Path::new(LEGACY_ORGANISATION).join(folder);
                (
                    self.data.join(&inside).join("data"),
                    self.data_local.join(&inside).join("data").join("logs"),
                    self.cache.join(&inside).join("cache"),
                )
            }
            Os::Mac => {
                let bundle = format!("com.{LEGACY_ORGANISATION}.{folder}").replace(' ', "-");
                (
                    self.data.join(&bundle),
                    self.data_local.join(&bundle).join("logs"),
                    self.cache.join(&bundle),
                )
            }
        };
        AppPaths {
            config_dir: self.target(os).config_dir,
            state_dir: data_dir.clone(),
            projects_dir: data_dir.join("projects"),
            data_dir,
            log_dir,
            cache_dir,
        }
    }

    /// Where earlier versions may have left data, the most recent first.
    fn candidates(&self, os: Os) -> Vec<LegacyInstall> {
        let mut found = Vec::new();
        let mut add = |kind, paths| found.push(LegacyInstall { kind, paths });
        // On Linux the folder of 0.2.x is the new one.
        if os != Os::Linux {
            add(LegacyKind::OldCompanyFolder, self.legacy(os, APP_FOLDER));
        }
        add(
            LegacyKind::OldName,
            self.legacy(os, LEGACY_DATA_FOLDER_NAME),
        );
        if os == Os::Mac {
            let container = self.home.join(LEGACY_CONTAINER);
            let library = container.join("Library");
            let inside = Bases {
                data: library.join("Application Support"),
                data_local: library.join("Application Support"),
                cache: library.join("Caches"),
                ..self.clone()
            };
            let paths = AppPaths {
                config_dir: self.target(os).config_dir,
                ..inside.legacy(os, LEGACY_DATA_FOLDER_NAME)
            };
            add(LegacyKind::MacSandbox, paths);
        }
        found
    }

    fn locate(&self, os: Os) -> Resolved {
        let mut target = self.target(os);
        if let Ok(Some(dir)) = target.chosen_projects_dir() {
            target.projects_dir = dir;
        }
        choose(target, self.candidates(os))
    }
}

/// Pure core of [`AppPaths::locate`], for tests on every OS. An install is
/// one whose `app.sqlite` is a file: a folder alone can be empty (HDS-149).
///
/// The new layout is used once it holds data, or when it may hold data that
/// cannot be read at the moment. Until then the first candidate
/// with data is used where it is, and has to move; without one this is a new
/// install.
pub fn choose(target: AppPaths, candidates: Vec<LegacyInstall>) -> Resolved {
    let mut old = candidates.into_iter().filter(|c| c.paths.has_data());
    let in_use = target.has_data() || target.is_out_of_reach();
    let pending = if in_use { None } else { old.next() };
    Resolved {
        paths: pending
            .as_ref()
            .map_or_else(|| target.clone(), |p| p.paths.clone()),
        target,
        pending,
        also_found: old.map(|c| c.paths.data_dir).collect(),
        is_override: false,
    }
}

/// `config/locations.json`.
#[derive(Serialize, Deserialize)]
struct Locations {
    format: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    projects_dir: Option<PathBuf>,
}

const LOCATIONS_FORMAT: u32 = 1;

impl AppPaths {
    /// Find the folders to use (or take them from `HDS_DATA_DIR`). Reads
    /// only: data of an earlier version is used where it is, and
    /// [`Resolved::pending`] says that it has to move. The app and the
    /// background runtime get the same answer because both ask here.
    pub fn locate() -> CoreResult<Resolved> {
        Self::locate_with(std::env::var_os("HDS_DATA_DIR"), Bases::of_this_user)
    }

    fn locate_with(
        root: Option<OsString>,
        bases: impl FnOnce() -> CoreResult<Bases>,
    ) -> CoreResult<Resolved> {
        if let Some(root) = root.filter(|r| !r.is_empty()) {
            let paths = Self::rooted_at(PathBuf::from(root));
            return Ok(Resolved {
                target: paths.clone(),
                paths,
                pending: None,
                also_found: Vec::new(),
                is_override: true,
            });
        }
        Ok(bases()?.locate(Os::current()))
    }

    /// The folders to use now.
    pub fn resolve() -> CoreResult<Self> {
        Ok(Self::locate()?.paths)
    }

    /// Whether the app has kept data here.
    fn has_data(&self) -> bool {
        self.app_database().is_file()
    }

    /// Whether there may be data here that cannot be read now: the folder
    /// refuses access, or it is a link to a disk that is not there. Opening
    /// it then fails and says why; older data in its place would look like
    /// lost work, and changes would go into the wrong copy.
    fn is_out_of_reach(&self) -> bool {
        use std::io::ErrorKind::{NotADirectory, NotFound};
        let gone = |e: &std::io::Error| matches!(e.kind(), NotFound | NotADirectory);
        match std::fs::metadata(self.app_database()) {
            Ok(_) => false,
            Err(e) if gone(&e) => {
                std::fs::symlink_metadata(&self.data_dir).is_ok_and(|m| m.is_symlink())
                    && std::fs::metadata(&self.data_dir).is_err()
            }
            Err(_) => true,
        }
    }

    /// All directories under a single root (portable mode, mobile sandboxes,
    /// tests). Projects of an earlier version under the data folder keep
    /// their place.
    pub fn rooted_at(root: impl AsRef<Path>) -> Self {
        let root = root.as_ref();
        let data_dir = root.join("data");
        let old_projects = data_dir.join("projects");
        Self {
            config_dir: root.join("config"),
            state_dir: root.join("state"),
            log_dir: root.join("logs"),
            cache_dir: root.join("cache"),
            projects_dir: if old_projects.is_dir() {
                old_projects
            } else {
                root.join("projects")
            },
            data_dir,
        }
    }

    /// Folders given to `hds-runtime`. No state folder (a unit written by
    /// 0.2.1 or older): the data folder, as those versions had it. The
    /// runtime uses neither the config nor the projects folder.
    pub fn from_flags(data: PathBuf, log: PathBuf, cache: PathBuf, state: Option<PathBuf>) -> Self {
        Self {
            config_dir: data.clone(),
            state_dir: state.unwrap_or_else(|| data.clone()),
            log_dir: log,
            cache_dir: cache,
            projects_dir: data.join("projects"),
            data_dir: data,
        }
    }

    pub fn app_database(&self) -> PathBuf {
        self.data_dir.join("app.sqlite")
    }

    /// Schedules and run history. The `hosts/` and `runtime/` lock folders
    /// stay beside it.
    pub fn runtime_database(&self) -> PathBuf {
        self.data_dir.join("runtime.sqlite")
    }

    pub fn backups_dir(&self) -> PathBuf {
        self.data_dir.join("backups")
    }

    pub fn warehouses_dir(&self) -> PathBuf {
        self.data_dir.join("warehouses")
    }

    pub fn python_envs_dir(&self) -> PathBuf {
        self.data_dir.join("python-envs")
    }

    /// Runtimes the app manages itself.
    pub fn runtimes_dir(&self) -> PathBuf {
        self.data_dir.join("runtimes")
    }

    /// The private copy of `hds-runtime` that background units start.
    pub fn runtime_copy_dir(&self) -> PathBuf {
        self.data_dir.join("bin")
    }

    pub fn trusted_notebooks_file(&self) -> PathBuf {
        self.data_dir.join("trusted-notebooks.json")
    }

    pub fn pipeline_approvals_file(&self) -> PathBuf {
        self.data_dir.join("approved-pipeline-activities.json")
    }

    /// The encrypted credential file, used when there is no OS vault.
    pub fn credential_file(&self) -> PathBuf {
        self.data_dir.join("credentials.vault.json")
    }

    /// This computer's secret key for approvals (see [`load_or_create_key`]).
    pub fn approval_key_file(&self) -> PathBuf {
        self.data_dir.join("approval.key")
    }

    /// Connection files and start-up scripts of running kernels.
    pub fn kernels_dir(&self) -> PathBuf {
        self.state_dir.join("kernels")
    }

    /// Working files of code help.
    pub fn lang_dir(&self) -> PathBuf {
        self.state_dir.join("lang")
    }

    /// Spark's working files.
    pub fn spark_scratch_dir(&self) -> PathBuf {
        self.cache_dir.join("spark")
    }

    /// The `hds` Python module, written from the program on each use.
    pub fn python_sdk_dir(&self) -> PathBuf {
        self.cache_dir.join("python-sdk")
    }

    pub fn pip_cache_dir(&self) -> PathBuf {
        self.cache_dir.join("pip")
    }

    /// Where a package operation prepares files before it changes an
    /// environment.
    pub fn python_stage_dir(&self) -> PathBuf {
        self.cache_dir.join("python-stage")
    }

    pub fn python_index_dir(&self) -> PathBuf {
        self.cache_dir.join("python-index")
    }

    pub fn updates_dir(&self) -> PathBuf {
        self.cache_dir.join("updates")
    }

    pub fn default_projects_dir(&self) -> PathBuf {
        self.projects_dir.clone()
    }

    /// Create the app's own folders if missing. Never deletes anything. They
    /// are the user's alone (mode 0700 on Unix, also when an earlier version
    /// created them more open): they hold connection settings, run history,
    /// logs and downloaded updates. The projects folder is not made here but
    /// with the first project ([`Self::ensure_projects_dir`]).
    pub fn ensure(&self) -> CoreResult<()> {
        for dir in [
            &self.config_dir,
            &self.data_dir,
            &self.state_dir,
            &self.log_dir,
            &self.cache_dir,
        ] {
            create_private_dir(dir)?;
        }
        let backups = self.backups_dir();
        std::fs::create_dir_all(&backups).map_err(|e| CoreError::io(&backups, e))
    }

    /// Create the folder for new projects, for the user alone. One that is
    /// there already keeps its permissions.
    pub fn ensure_projects_dir(&self) -> CoreResult<()> {
        if self.projects_dir.is_dir() {
            Ok(())
        } else {
            create_private_dir(&self.projects_dir)
        }
    }

    fn locations_file(&self) -> PathBuf {
        self.config_dir.join("locations.json")
    }

    /// The folder for new projects the user chose, or none for the default
    /// one. An error says why the choice cannot be used; [`Self::locate`]
    /// then takes the default.
    pub fn chosen_projects_dir(&self) -> Result<Option<PathBuf>, String> {
        let file = self.locations_file();
        let text = match std::fs::read_to_string(&file) {
            Ok(t) => t,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(format!("{}: {e}", file.display())),
        };
        let stored: Locations = serde_json::from_str(&text)
            .map_err(|e| format!("{} is damaged ({e})", file.display()))?;
        if stored.format != LOCATIONS_FORMAT {
            return Err(format!(
                "{} was written by another version of the app",
                file.display()
            ));
        }
        let Some(dir) = stored.projects_dir else {
            return Ok(None);
        };
        usable_projects_dir(&dir)?;
        Ok(Some(dir))
    }

    /// Keep `dir` as the folder for new projects, or go back to the default
    /// one (`None`). The folder must exist and take new files; projects that
    /// exist are not touched. [`Self::locate`] uses it from then on.
    pub fn save_projects_dir(&self, dir: Option<&Path>) -> CoreResult<()> {
        use std::io::Write;
        if let Some(dir) = dir {
            usable_projects_dir(dir)
                .map_err(|why| CoreError::io(dir, std::io::Error::other(why)))?;
            let probe = dir.join(format!(".handuforge-{}.tmp", std::process::id()));
            std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&probe)
                .and_then(|f| {
                    drop(f);
                    std::fs::remove_file(&probe)
                })
                .map_err(|e| CoreError::io(dir, e))?;
        }
        let file = self.locations_file();
        let text = serde_json::to_string_pretty(&Locations {
            format: LOCATIONS_FORMAT,
            projects_dir: dir.map(Path::to_path_buf),
        })
        .map_err(|e| CoreError::io(&file, e.into()))?;
        create_private_dir(&self.config_dir)?;
        let part = self
            .config_dir
            .join(format!("locations.json.{}.new", std::process::id()));
        std::fs::File::create(&part)
            .and_then(|mut f| {
                f.write_all(text.as_bytes())?;
                f.sync_all()
            })
            .and_then(|()| std::fs::rename(&part, &file))
            .map_err(|e| CoreError::io(&file, e))
    }
}

/// Whether new projects can go in `dir`, as far as reading tells.
fn usable_projects_dir(dir: &Path) -> Result<(), String> {
    if !dir.is_absolute() {
        return Err(format!("{} is not a full path", dir.display()));
    }
    match std::fs::metadata(dir) {
        Ok(m) if !m.is_dir() => Err(format!("{} is not a folder", dir.display())),
        // The read-only mark of a Windows folder does not stop new files.
        Ok(m) if cfg!(unix) && m.permissions().readonly() => {
            Err(format!("{} cannot be written to", dir.display()))
        }
        Ok(_) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            Err(format!("{} does not exist", dir.display()))
        }
        Err(e) => Err(format!("{}: {e}", dir.display())),
    }
}

/// Read the 32-byte secret in `path`, or create it (random, owner-only) when
/// there is none. It never leaves this computer: what it signs (approvals of
/// custom SQL) is therefore valid here only, whatever files arrive with a
/// project. Processes that start at the same moment get the same key: one
/// creates the file, the others wait until it is written.
pub fn load_or_create_key(path: &Path) -> CoreResult<[u8; 32]> {
    use std::io::ErrorKind::{AlreadyExists, InvalidData};
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(1);
    loop {
        let tried = match read_key(path) {
            Ok(Some(key)) => Ok(key),
            Ok(None) => create_key(path),
            Err(e) => Err(e),
        };
        match tried {
            Err(CoreError::Io { ref source, .. })
                if matches!(source.kind(), AlreadyExists | InvalidData)
                    && std::time::Instant::now() < deadline =>
            {
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            done => return done,
        }
    }
}

/// Write a new key to `path`, which must not exist.
fn create_key(path: &Path) -> CoreResult<[u8; 32]> {
    use std::io::Write;
    let mut key = [0u8; 32];
    getrandom::fill(&mut key).map_err(|e| {
        CoreError::io(
            path,
            std::io::Error::other(format!("no random source: {e}")),
        )
    })?;
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut f = opts.open(path).map_err(|e| CoreError::io(path, e))?;
    f.write_all(&key)
        .and_then(|()| f.sync_all())
        .map_err(|e| CoreError::io(path, e))?;
    Ok(key)
}

/// The 32-byte secret in `path`, or none when there is no such file. A file
/// that is no key is an error. Never creates one.
pub fn read_key(path: &Path) -> CoreResult<Option<[u8; 32]>> {
    use std::io::Read;
    let mut f = match std::fs::File::open(path) {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(CoreError::io(path, e)),
    };
    let mut key = [0u8; 32];
    let mut extra = [0u8; 1];
    let ok = f.metadata().map(|m| m.is_file()).unwrap_or(false)
        && f.read_exact(&mut key).is_ok()
        && matches!(f.read(&mut extra), Ok(0));
    if ok {
        Ok(Some(key))
    } else {
        Err(CoreError::io(
            path,
            std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "not a 32-byte key file; remove it to create a new one",
            ),
        ))
    }
}

/// Create `dir` (and missing parents) and make it accessible to the current
/// user only (mode 0700 on Unix; on Windows the per-user profile folders the
/// app uses are already private).
pub fn create_private_dir(dir: &Path) -> CoreResult<()> {
    std::fs::create_dir_all(dir).map_err(|e| CoreError::io(dir, e))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
            .map_err(|e| CoreError::io(dir, e))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn install(kind: LegacyKind, paths: &AppPaths) -> LegacyInstall {
        LegacyInstall {
            kind,
            paths: paths.clone(),
        }
    }

    fn write_database(p: &AppPaths) {
        std::fs::create_dir_all(&p.data_dir).expect("folder");
        std::fs::write(p.app_database(), "data").expect("database");
    }

    #[test]
    fn data_is_used_where_it_is_until_the_new_folder_has_some() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let target = AppPaths::rooted_at(tmp.path().join("new"));
        let company = AppPaths::rooted_at(tmp.path().join("company"));
        let old = AppPaths::rooted_at(tmp.path().join("old"));
        let find = || {
            choose(
                target.clone(),
                vec![
                    install(LegacyKind::OldCompanyFolder, &company),
                    install(LegacyKind::OldName, &old),
                ],
            )
        };

        // Nothing yet, or only folders: a new install.
        std::fs::create_dir_all(&old.data_dir).expect("folder");
        let r = find();
        assert_eq!((&r.paths, &r.target), (&target, &target));
        assert_eq!(r.pending, None);
        assert!(r.also_found.is_empty() && !r.is_override);

        // Old data only: used where it is.
        write_database(&old);
        let r = find();
        assert_eq!(r.paths, old);
        assert_eq!(r.target, target);
        assert_eq!(r.pending, Some(install(LegacyKind::OldName, &old)));

        // A new folder that holds no database does not hide it (HDS-149):
        // empty, with the folders `ensure` makes, or with something else
        // under the database's name.
        target.ensure().expect("ensure");
        std::fs::create_dir(target.app_database()).expect("folder");
        assert_eq!(find().paths, old);

        // Of two old installs the more recent one is used, the other named.
        write_database(&company);
        let r = find();
        assert_eq!(r.paths, company);
        assert_eq!(r.also_found.as_slice(), std::slice::from_ref(&old.data_dir));

        // Once the new folder has data it wins, and both are named.
        std::fs::remove_dir(target.app_database()).expect("remove");
        write_database(&target);
        let r = find();
        assert_eq!(r.paths, target);
        assert_eq!(r.pending, None);
        assert_eq!(
            r.also_found,
            [company.data_dir.clone(), old.data_dir.clone()]
        );
    }

    /// After a move the old folder still holds a copy. It must not come back
    /// into use when the new one only cannot be read at the moment.
    #[cfg(unix)]
    #[test]
    fn a_new_folder_that_cannot_be_read_is_not_taken_for_an_empty_one() {
        use std::os::unix::fs::{PermissionsExt, symlink};
        let tmp = tempfile::tempdir().expect("tempdir");
        let target = AppPaths::rooted_at(tmp.path().join("new"));
        let old = AppPaths::rooted_at(tmp.path().join("old"));
        write_database(&target);
        write_database(&old);
        let find = || choose(target.clone(), vec![install(LegacyKind::OldName, &old)]);

        let mode = |m| {
            std::fs::set_permissions(&target.data_dir, std::fs::Permissions::from_mode(m))
                .expect("chmod");
        };
        mode(0o000);
        let r = find();
        mode(0o700);
        assert_eq!((r.paths, r.pending), (target.clone(), None));

        // The data folder is a link to a disk that is not there.
        std::fs::rename(&target.data_dir, tmp.path().join("disk")).expect("move");
        symlink(tmp.path().join("unplugged"), &target.data_dir).expect("link");
        let r = find();
        assert_eq!((r.paths, r.pending), (target.clone(), None));
    }

    /// The base folders of `os` for a user whose home is `home`.
    fn bases(os: Os, home: &Path) -> Bases {
        let at = |p: &str| home.join(p);
        let (config, data, data_local, cache) = match os {
            Os::Linux => (".config", ".local/share", ".local/share", ".cache"),
            Os::Windows => (
                "AppData/Roaming",
                "AppData/Roaming",
                "AppData/Local",
                "AppData/Local",
            ),
            Os::Mac => (
                "Library/Application Support",
                "Library/Application Support",
                "Library/Application Support",
                "Library/Caches",
            ),
        };
        Bases {
            home: home.to_path_buf(),
            config: at(config),
            data: at(data),
            data_local: at(data_local),
            state: at(".local/state"),
            cache: at(cache),
        }
    }

    fn folders(p: &AppPaths) -> [&Path; 6] {
        [
            &p.config_dir,
            &p.data_dir,
            &p.state_dir,
            &p.log_dir,
            &p.cache_dir,
            &p.projects_dir,
        ]
    }

    #[test]
    fn the_new_layout_of_every_system() {
        let home = Path::new("home");
        for (os, want) in [
            (
                Os::Linux,
                [
                    ".config/handuforge",
                    ".local/share/handuforge",
                    ".local/state/handuforge",
                    ".local/state/handuforge/logs",
                    ".cache/handuforge",
                    "handuFORGE",
                ],
            ),
            (
                Os::Windows,
                [
                    "AppData/Local/handuFORGE/config",
                    "AppData/Local/handuFORGE/data",
                    "AppData/Local/handuFORGE/state",
                    "AppData/Local/handuFORGE/logs",
                    "AppData/Local/handuFORGE/cache",
                    "handuFORGE",
                ],
            ),
            (
                Os::Mac,
                [
                    "Library/Application Support/com.handu.handuforge/config",
                    "Library/Application Support/com.handu.handuforge/data",
                    "Library/Application Support/com.handu.handuforge/state",
                    "Library/Logs/handuFORGE",
                    "Library/Caches/com.handu.handuforge",
                    "handuFORGE",
                ],
            ),
        ] {
            let p = bases(os, home).target(os);
            assert_eq!(folders(&p).to_vec(), want.map(|w| home.join(w)), "{os:?}");
            for dir in folders(&p) {
                for part in dir.iter() {
                    let part = part.to_string_lossy();
                    assert_ne!(part, LEGACY_ORGANISATION);
                    assert!(!part.contains("Handu-Corporation"), "{part}");
                }
            }
        }
    }

    #[test]
    fn old_folders_of_every_system() {
        let home = Path::new("home");
        let found = |os| {
            bases(os, home)
                .candidates(os)
                .into_iter()
                .map(|c| {
                    let p = c.paths;
                    assert_eq!(p.state_dir, p.data_dir);
                    assert_eq!(p.projects_dir, p.data_dir.join("projects"));
                    assert_eq!(p.config_dir, bases(os, home).target(os).config_dir);
                    (c.kind, [p.data_dir, p.log_dir, p.cache_dir])
                })
                .collect::<Vec<_>>()
        };
        let at = |dirs: [&str; 3]| dirs.map(|d| home.join(d));
        assert_eq!(
            found(Os::Linux),
            [(
                LegacyKind::OldName,
                at([
                    ".local/share/handudatastudio",
                    ".local/share/handudatastudio/logs",
                    ".cache/handudatastudio",
                ])
            )]
        );
        assert_eq!(
            found(Os::Windows),
            [
                (
                    LegacyKind::OldCompanyFolder,
                    at([
                        "AppData/Roaming/Handu Corporation/handuFORGE/data",
                        "AppData/Local/Handu Corporation/handuFORGE/data/logs",
                        "AppData/Local/Handu Corporation/handuFORGE/cache",
                    ])
                ),
                (
                    LegacyKind::OldName,
                    at([
                        "AppData/Roaming/Handu Corporation/handu Data Studio/data",
                        "AppData/Local/Handu Corporation/handu Data Studio/data/logs",
                        "AppData/Local/Handu Corporation/handu Data Studio/cache",
                    ])
                ),
            ]
        );
        let sandbox = "Library/Containers/com.handu.datastudio/Data";
        assert_eq!(
            found(Os::Mac),
            [
                (
                    LegacyKind::OldCompanyFolder,
                    at([
                        "Library/Application Support/com.Handu-Corporation.handuFORGE",
                        "Library/Application Support/com.Handu-Corporation.handuFORGE/logs",
                        "Library/Caches/com.Handu-Corporation.handuFORGE",
                    ])
                ),
                (
                    LegacyKind::OldName,
                    at([
                        "Library/Application Support/com.Handu-Corporation.handu-Data-Studio",
                        "Library/Application Support/com.Handu-Corporation.handu-Data-Studio/logs",
                        "Library/Caches/com.Handu-Corporation.handu-Data-Studio",
                    ])
                ),
                (
                    LegacyKind::MacSandbox,
                    at([
                        &format!(
                            "{sandbox}/Library/Application Support/com.Handu-Corporation.handu-Data-Studio"
                        ),
                        &format!(
                            "{sandbox}/Library/Application Support/com.Handu-Corporation.handu-Data-Studio/logs"
                        ),
                        &format!(
                            "{sandbox}/Library/Caches/com.Handu-Corporation.handu-Data-Studio"
                        ),
                    ])
                ),
            ]
        );
    }

    /// On the system the tests run on, the old folders are the ones the
    /// library of versions up to 0.2.1 gives.
    #[test]
    fn old_folders_are_where_earlier_versions_put_them() {
        let bases = Bases::of_this_user().expect("a home folder");
        for folder in [APP_FOLDER, LEGACY_DATA_FOLDER_NAME] {
            let dirs = directories::ProjectDirs::from("com", LEGACY_ORGANISATION, folder)
                .expect("a home folder");
            let p = bases.legacy(Os::current(), folder);
            assert_eq!(p.data_dir, dirs.data_dir());
            assert_eq!(p.log_dir, dirs.data_local_dir().join("logs"));
            assert_eq!(p.cache_dir, dirs.cache_dir());
        }
    }

    #[test]
    fn an_install_of_the_last_version_on_linux_stays_where_it_is() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let b = bases(Os::Linux, tmp.path());
        // As 0.2.1 leaves it.
        let old = b.legacy(Os::Linux, APP_FOLDER);
        write_database(&old);
        let r = b.locate(Os::Linux);
        assert_eq!(r.pending, None);
        assert_eq!(r.paths.data_dir, old.data_dir);
        assert_eq!(r.paths, b.target(Os::Linux));
    }

    #[test]
    fn one_root_for_everything() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let r = AppPaths::locate_with(Some(tmp.path().into()), || Err(CoreError::NoDataDirectory))
            .expect("root");
        assert!(r.is_override && r.pending.is_none());
        assert_eq!(r.paths, AppPaths::rooted_at(tmp.path()));
        assert_eq!(
            folders(&r.paths),
            ["config", "data", "state", "logs", "cache", "projects"]
                .map(|n| tmp.path().join(n))
                .each_ref()
                .map(PathBuf::as_path)
        );

        // Projects of an earlier version stay the default.
        let old = tmp.path().join("data/projects");
        std::fs::create_dir_all(&old).expect("folder");
        assert_eq!(AppPaths::rooted_at(tmp.path()).projects_dir, old);

        // Set but empty is not set.
        let b = bases(Os::current(), tmp.path());
        let r = AppPaths::locate_with(Some("".into()), || Ok(b.clone())).expect("bases");
        assert!(!r.is_override);
        assert_eq!(r.paths, b.target(Os::current()));
    }

    #[test]
    fn flags_without_a_state_folder_are_the_old_layout() {
        let data = PathBuf::from("d");
        let p = AppPaths::from_flags(data.clone(), "l".into(), "c".into(), None);
        assert_eq!(
            p,
            AppPaths {
                config_dir: data.clone(),
                data_dir: data.clone(),
                state_dir: data.clone(),
                log_dir: "l".into(),
                cache_dir: "c".into(),
                projects_dir: data.join("projects"),
            }
        );
        assert_eq!(p.kernels_dir(), data.join("kernels"));
        let p = AppPaths::from_flags(data.clone(), "l".into(), "c".into(), Some("s".into()));
        assert_eq!(p.state_dir, Path::new("s"));
        assert_eq!(p.data_dir, data);
    }

    #[test]
    fn every_place_has_its_folder() {
        let p = AppPaths::rooted_at("root");
        for (folder, places) in [
            (
                &p.data_dir,
                vec![
                    (p.app_database(), "app.sqlite"),
                    (p.runtime_database(), "runtime.sqlite"),
                    (p.backups_dir(), "backups"),
                    (p.warehouses_dir(), "warehouses"),
                    (p.python_envs_dir(), "python-envs"),
                    (p.runtimes_dir(), "runtimes"),
                    (p.runtime_copy_dir(), "bin"),
                    (p.trusted_notebooks_file(), "trusted-notebooks.json"),
                    (
                        p.pipeline_approvals_file(),
                        "approved-pipeline-activities.json",
                    ),
                    (p.credential_file(), "credentials.vault.json"),
                    (p.approval_key_file(), "approval.key"),
                ],
            ),
            (
                &p.state_dir,
                vec![(p.kernels_dir(), "kernels"), (p.lang_dir(), "lang")],
            ),
            (
                &p.cache_dir,
                vec![
                    (p.updates_dir(), "updates"),
                    (p.spark_scratch_dir(), "spark"),
                    (p.python_sdk_dir(), "python-sdk"),
                    (p.pip_cache_dir(), "pip"),
                    (p.python_stage_dir(), "python-stage"),
                    (p.python_index_dir(), "python-index"),
                ],
            ),
        ] {
            for (place, name) in places {
                assert_eq!(place, folder.join(name));
            }
        }
        assert_eq!(p.default_projects_dir(), p.projects_dir);
    }

    #[test]
    fn the_projects_folder_can_be_chosen() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let b = bases(Os::Linux, tmp.path());
        let default = b.target(Os::Linux);
        assert_eq!(default.chosen_projects_dir(), Ok(None));

        let mine = tmp.path().join("My projects");
        assert!(default.save_projects_dir(Some(&mine)).is_err(), "missing");
        assert!(
            default
                .save_projects_dir(Some(Path::new("relative")))
                .is_err()
        );
        assert!(!default.config_dir.exists(), "a refusal writes nothing");
        std::fs::create_dir(&mine).expect("folder");
        default.save_projects_dir(Some(&mine)).expect("save");
        assert_eq!(b.locate(Os::Linux).paths.projects_dir, mine);
        for (dir, files) in [(&mine, 0), (&default.config_dir, 1)] {
            assert_eq!(std::fs::read_dir(dir).expect("list").count(), files);
        }

        // Gone (an unplugged disk, say): the default, and the reason. Back
        // again: the choice.
        let away = tmp.path().join("away");
        std::fs::rename(&mine, &away).expect("rename");
        assert_eq!(b.locate(Os::Linux).paths.projects_dir, default.projects_dir);
        let why = default.chosen_projects_dir().expect_err("gone");
        assert!(why.contains("does not exist"), "{why}");
        std::fs::rename(&away, &mine).expect("rename");
        assert_eq!(b.locate(Os::Linux).paths.projects_dir, mine);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = |m| {
                std::fs::set_permissions(&mine, std::fs::Permissions::from_mode(m)).expect("chmod");
            };
            mode(0o500);
            let why = default.chosen_projects_dir().expect_err("read-only");
            assert!(why.contains("cannot be written"), "{why}");
            assert_eq!(b.locate(Os::Linux).paths.projects_dir, default.projects_dir);
            mode(0o700);
        }

        // Data that still has to move is not looked for in the choice.
        let old = b.legacy(Os::Linux, LEGACY_DATA_FOLDER_NAME);
        write_database(&old);
        let r = b.locate(Os::Linux);
        assert_eq!(r.paths, old);
        assert_eq!(r.target.projects_dir, mine);

        // A file of a later version is not guessed at.
        let file = default.config_dir.join("locations.json");
        std::fs::write(&file, r#"{"format":2}"#).expect("write");
        assert!(default.chosen_projects_dir().is_err());
        std::fs::write(&file, "{").expect("write");
        let why = default.chosen_projects_dir().expect_err("damaged");
        assert!(why.contains("damaged"), "{why}");

        default.save_projects_dir(None).expect("default");
        assert_eq!(default.chosen_projects_dir(), Ok(None));
    }

    #[test]
    fn folder_names() {
        assert_eq!(APP_FOLDER, "handuFORGE");
        assert_eq!(LEGACY_DATA_FOLDER_NAME, "handu Data Studio");
        assert_eq!(LEGACY_ORGANISATION, "Handu Corporation");
    }

    #[test]
    fn the_computer_key_is_created_once_and_kept() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let p = AppPaths::rooted_at(tmp.path());
        p.ensure().expect("ensure");
        assert_eq!(read_key(&p.approval_key_file()).expect("none"), None);
        assert!(!p.approval_key_file().exists(), "reading creates nothing");
        let a = load_or_create_key(&p.approval_key_file()).expect("create");
        let b = load_or_create_key(&p.approval_key_file()).expect("read");
        assert_eq!(a, b);
        assert_eq!(read_key(&p.approval_key_file()).expect("read"), Some(a));
        assert_ne!(a, [0u8; 32]);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(p.approval_key_file())
                .expect("meta")
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o600);
        }
        std::fs::write(p.approval_key_file(), b"short").expect("write");
        assert!(load_or_create_key(&p.approval_key_file()).is_err());
        assert!(read_key(&p.approval_key_file()).is_err());
    }

    /// The app and the background runtime can start for the first time at the
    /// same moment.
    #[test]
    fn processes_that_need_the_key_at_once_get_the_same_one() {
        for _ in 0..50 {
            let tmp = tempfile::tempdir().expect("tempdir");
            let file = tmp.path().join("approval.key");
            let start = std::sync::Barrier::new(8);
            let keys: Vec<_> = std::thread::scope(|s| {
                let all: Vec<_> = (0..8)
                    .map(|_| {
                        s.spawn(|| {
                            start.wait();
                            load_or_create_key(&file)
                        })
                    })
                    .collect();
                all.into_iter().map(|t| t.join().expect("thread")).collect()
            });
            let kept = read_key(&file).expect("read").expect("a key");
            for key in keys {
                assert_eq!(key.expect("a key"), kept);
            }
        }
    }

    #[test]
    fn rooted_layout_is_created() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let p = AppPaths::rooted_at(tmp.path());
        p.ensure().expect("ensure");
        assert!(p.backups_dir().is_dir());
        assert!(!p.projects_dir.exists(), "made with the first project");
        assert!(p.app_database().starts_with(&p.data_dir));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            // An older, more open folder is tightened too.
            std::fs::set_permissions(&p.log_dir, std::fs::Permissions::from_mode(0o755))
                .expect("chmod");
            p.ensure().expect("ensure again");
            p.ensure_projects_dir().expect("projects");
            for d in folders(&p) {
                let mode = std::fs::metadata(d).expect("meta").permissions().mode();
                assert_eq!(mode & 0o777, 0o700, "{}", d.display());
            }
            // A projects folder that is there is the user's to open up.
            std::fs::set_permissions(&p.projects_dir, std::fs::Permissions::from_mode(0o755))
                .expect("chmod");
            p.ensure_projects_dir().expect("kept");
            let mode = std::fs::metadata(&p.projects_dir)
                .expect("meta")
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o755);
        }
    }
}
