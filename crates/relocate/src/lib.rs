//! Moving the data of an earlier version to the folders used now
//! (ADR-0062). Earlier versions kept everything in one folder with the old
//! name; [`hds_core::AppPaths::locate`] finds it and says that it has to
//! move.
//!
//! This is people's only copy of their work, so:
//!
//! - **The original is never changed**, not even by looking: databases are
//!   copied as files with their `-wal`, never opened with SQLite, and the
//!   Python of an old environment runs without writing. Nothing in the old
//!   folder is deleted, also afterwards.
//! - Everything is copied to a staging folder beside the new place, read
//!   again and compared, and corrected there. **One rename** then puts it
//!   in place: before it the app uses the old folder, after it the new one,
//!   and there is no state in between.
//! - Nobody may use the old folder meanwhile. Versions up to 0.2.1 know
//!   nothing of this, so their locks are looked at before, during and after
//!   the copy, and so are the files themselves.
//! - An attempt that was interrupted at any point is taken up again: what
//!   was copied and has not changed is kept.
//!
//! The app calls [`plan`] and [`run`] before it opens its data, and
//! [`finish`] at each start for what can only be done at the new place.
//! `hds-runtime` never moves anything.

mod copy;
mod error;
mod fail;
mod files;
mod host;
mod map;
mod mover;
mod probe;
mod scan;
mod state;
#[cfg(all(test, unix))]
mod tests;
mod update;

use std::path::PathBuf;
use std::sync::atomic::AtomicBool;

use hds_core::AppPaths;
use hds_core::paths::{LegacyInstall, Resolved};

pub use error::{Blocked, RelocateError, Result};
pub use host::{Running, RuntimeControl, SystemRuntime};
pub use mover::finish;
pub use state::{
    EnvironmentState, MovedEnvironment, MovedProject, PausedSchedule, ProjectState, Receipt,
    Status, StillPointing, UnitResult, acknowledge, receipt, status, try_again_at_next_start,
};

/// One project (or other item of the projects folder).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlannedProject {
    pub name: String,
    pub from: PathBuf,
    pub to: PathBuf,
    pub bytes: u64,
    pub files: u64,
    pub state: ProjectState,
}

/// What will be moved.
#[derive(Debug, Clone)]
pub struct Plan {
    pub from: LegacyInstall,
    pub to: AppPaths,
    /// Without the projects.
    pub data_bytes: u64,
    pub data_files: u64,
    pub projects: Vec<PlannedProject>,
    pub environments: Vec<String>,
    /// Folders directly in the old one that are links: their data stays
    /// where it is.
    pub linked: Vec<PathBuf>,
    /// Free where the data goes, and where the projects go.
    pub free_data: u64,
    pub free_projects: u64,
    /// Why it cannot begin now.
    pub blocked: Option<Blocked>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Phase {
    /// For background runs to end.
    Waiting,
    Checking,
    Copying,
    Verifying,
    Updating,
    /// It cannot be cancelled from here on.
    Switching,
    Finishing,
}

impl Phase {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Waiting => "waiting",
            Self::Checking => "checking",
            Self::Copying => "copying",
            Self::Verifying => "verifying",
            Self::Updating => "updating",
            Self::Switching => "switching",
            Self::Finishing => "finishing",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Progress {
    pub phase: Phase,
    /// Of this phase. Both are 0 where bytes are not counted.
    pub done_bytes: u64,
    pub total_bytes: u64,
    /// The file or thing at hand, below the old folder.
    pub item: String,
}

/// What would be moved, and whether it can be now; `None` when nothing has
/// to move. Changes nothing in the old folder and copies nothing.
pub fn plan(
    resolved: &Resolved,
    host: &dyn RuntimeControl,
    cancel: &AtomicBool,
) -> Result<Option<Plan>> {
    match &resolved.pending {
        Some(from) if !resolved.is_override => mover::plan(
            from.clone(),
            resolved.target.clone(),
            host,
            cancel,
            &mover::Limits::default(),
        )
        .map(Some),
        _ => Ok(None),
    }
}

/// Move the data. After an error the old folder is as it was and stays in
/// use; what was copied is kept for the next attempt. Once this returns a
/// receipt, [`AppPaths::locate`] gives the new folders.
pub fn run(
    plan: Plan,
    host: &dyn RuntimeControl,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(Progress),
) -> Result<Receipt> {
    mover::run(plan, host, cancel, progress, &mover::Limits::default())
}

/// Held by a window that goes on using the old folder: the data is not
/// moved meanwhile.
pub struct OldFolderInUse(#[expect(dead_code, reason = "held, not read")] probe::StateLock);

/// Use the old folder for this session. Call it before opening the data,
/// and keep the result until the app ends. Fails while another window moves
/// the data. A runtime that an interrupted attempt stopped is started
/// again.
pub fn use_old_folder(
    resolved: &Resolved,
    host: &dyn RuntimeControl,
) -> Result<Option<OldFolderInUse>> {
    if resolved.pending.is_none() || resolved.is_override {
        return Ok(None);
    }
    let to = &resolved.target;
    let Some(lock) = probe::old_folder(to, true)? else {
        return Err(RelocateError::Blocked(Blocked::BeingMoved));
    };
    // It may have gone through between the look and the lock.
    if to.app_database().is_file() {
        return Err(RelocateError::Refused(
            "the data was moved in the meantime; start the app again".into(),
        ));
    }
    let mut status = status(to);
    if status.runtime.is_some_and(|r| r.active) {
        match host.start_entry() {
            Ok(()) => {
                status.runtime = None;
                status.write(to)?;
            }
            Err(e) => tracing::warn!("the background runtime was not started again: {e}"),
        }
    }
    Ok(Some(OldFolderInUse(lock)))
}

/// Forget what earlier attempts copied, to begin anew. Only their staging
/// folders are deleted. Returns the copies of projects that an attempt
/// already put in the new projects folder: they stay, because they may have
/// been used since.
pub fn start_over(resolved: &Resolved) -> Result<Vec<PathBuf>> {
    match &resolved.pending {
        Some(from) if !resolved.is_override => mover::start_over(from, &resolved.target),
        _ => Ok(Vec::new()),
    }
}
