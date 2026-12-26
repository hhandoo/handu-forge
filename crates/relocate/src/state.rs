//! What is remembered about a move: the receipt in the new data folder,
//! what is left to do there, and how earlier attempts ended.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use hds_core::{AppPaths, fs_guard};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};

use crate::error::Result;
use crate::files::{make_dirs, write_json};

pub(crate) const FORMAT: u32 = 1;
pub(crate) const RECEIPT: &str = "relocation.json";
/// Beside the receipt until [`crate::finish`] is through.
pub(crate) const REST: &str = ".relocation-rest.json";
const STATUS: &str = "relocation-status.json";
/// After this many failures in a row the app stops trying by itself.
const TRIES: u32 = 3;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProjectState {
    Copied,
    /// It is still in the old folder, and used there.
    Kept,
    /// The projects folder, or this project, is a link to another place,
    /// where the project still is.
    Linked,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MovedProject {
    pub name: String,
    pub from: PathBuf,
    pub to: PathBuf,
    pub state: ProjectState,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EnvironmentState {
    /// Copied; [`crate::finish`] looks at it.
    Unchecked,
    /// Notebooks can use it. `detail` names its programs that do not work
    /// in a terminal, if any.
    Ok,
    NeedsRecreate,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MovedEnvironment {
    pub name: String,
    pub state: EnvironmentState,
    #[serde(default)]
    pub detail: String,
}

/// Something of the user's that still names the old folder.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StillPointing {
    pub what: String,
    /// The file to correct, or else the place in the old folder it names.
    pub path: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PausedSchedule {
    pub id: String,
    pub name: String,
}

/// The start-up entry of the background runtime.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UnitResult {
    /// There was none of the app's.
    None,
    Done,
    /// It is tried again at each start.
    Pending,
}

/// What was moved: `relocation.json` in the new data folder. Paths and
/// names, never SQL text or settings.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Receipt {
    pub format: u32,
    pub id: String,
    pub finished_at: String,
    pub app_version: String,
    pub from: PathBuf,
    pub to: PathBuf,
    pub files: u64,
    pub bytes: u64,
    pub projects: Vec<MovedProject>,
    pub environments: Vec<MovedEnvironment>,
    /// What was not copied, relative to the old folder.
    pub left_behind: Vec<String>,
    /// Folders that are links: their data is where it was.
    #[serde(default)]
    pub linked: Vec<String>,
    /// At most 200; `still_pointing_more` counts the others.
    pub still_pointing: Vec<StillPointing>,
    #[serde(default)]
    pub still_pointing_more: u64,
    pub paused_schedules: Vec<PausedSchedule>,
    /// What was in the way at the new place, under its new name.
    #[serde(default)]
    pub set_aside: Vec<PathBuf>,
    /// Copies of projects from an attempt that was interrupted, for which
    /// there is a newer copy.
    #[serde(default)]
    pub earlier_copies: Vec<PathBuf>,
    /// Anything else the user should know.
    #[serde(default)]
    pub notes: Vec<String>,
    pub unit: UnitResult,
    /// Why `unit` is pending.
    #[serde(default)]
    pub unit_problem: Option<String>,
    /// The user has seen the notice.
    pub seen: bool,
}

impl Receipt {
    /// Whether something still needs the old folder. It must not be deleted
    /// then.
    pub fn old_folder_needed(&self) -> bool {
        self.projects.iter().any(|p| p.state == ProjectState::Kept)
            || self
                .environments
                .iter()
                .any(|e| e.state != EnvironmentState::Ok)
            || !self.still_pointing.is_empty()
            || self.unit == UnitResult::Pending
    }
}

/// The receipt of the move to `paths`, if there was one.
pub fn receipt(paths: &AppPaths) -> Option<Receipt> {
    read(&paths.data_dir.join(RECEIPT))
}

/// Remember that the user has seen the notice about the move.
pub fn acknowledge(paths: &AppPaths) -> Result<()> {
    match receipt(paths) {
        Some(mut r) if !r.seen => {
            r.seen = true;
            write_json(&paths.data_dir.join(RECEIPT), &r)
        }
        _ => Ok(()),
    }
}

/// The app's start-up entry before the move stopped the runtime.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct RuntimeBefore {
    /// False also when systemd could not be asked: it is asked again before
    /// the entry is written anew.
    pub(crate) enabled: bool,
    pub(crate) active: bool,
}

/// What is left to do after the switch.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub(crate) struct Rest {
    pub(crate) format: u32,
    /// None: there is no entry of the app's.
    pub(crate) runtime: Option<RuntimeBefore>,
    /// What each environment held, as (name, version).
    pub(crate) packages: BTreeMap<String, Vec<(String, String)>>,
    /// The move is in the audit log.
    pub(crate) audited: bool,
    /// The emptied staging folder of the projects.
    pub(crate) staging: Option<PathBuf>,
}

/// How attempts to move the data ended, in the new state folder.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Status {
    format: u32,
    /// In a row. An attempt that was cancelled or could not begin does not
    /// count; one the app did not survive does.
    pub failures: u32,
    /// Why the last attempt did not work.
    pub problem: Option<String>,
    /// The runtime was stopped for the move and has to start again.
    pub(crate) runtime: Option<RuntimeBefore>,
}

impl Default for Status {
    fn default() -> Self {
        Self {
            format: FORMAT,
            failures: 0,
            problem: None,
            runtime: None,
        }
    }
}

impl Status {
    /// Whether the app may try again without being asked to.
    pub fn starts_by_itself(&self) -> bool {
        self.failures < TRIES
    }

    pub(crate) fn write(&self, to: &AppPaths) -> Result<()> {
        make_dirs(&to.state_dir).map_err(crate::error::at(&to.state_dir))?;
        write_json(&to.state_dir.join(STATUS), self)
    }
}

/// How the attempts to move data to `to` ended so far.
pub fn status(to: &AppPaths) -> Status {
    read(&to.state_dir.join(STATUS)).unwrap_or_default()
}

/// Let the app try again by itself at its next start.
pub fn try_again_at_next_start(to: &AppPaths) -> Result<()> {
    let mut s = status(to);
    s.failures = 0;
    s.write(to)
}

/// A JSON file of this crate; `None` when there is none that can be read.
pub(crate) fn read<T: DeserializeOwned>(path: &Path) -> Option<T> {
    const MAX: u64 = 64 * 1024 * 1024;
    let bytes = fs_guard::read_regular_bounded(path, MAX).ok()??;
    serde_json::from_slice(&bytes).ok()
}
