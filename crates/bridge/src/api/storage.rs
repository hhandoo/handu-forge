//! Where the app keeps its files, and moving the data of an earlier version
//! there. The work is `hds_core::AppPaths` and `hds_relocate`.
//!
//! The move happens before [`super::app::init_engine`], which fixes the
//! folders for as long as the app runs. Nothing here starts one by itself.
//! With a data folder given from outside (`HDS_DATA_DIR`, or the argument of
//! `init_engine`) there is nothing to move and nothing to choose.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

use anyhow::{bail, ensure, Result};
use flutter_rust_bridge::frb;
use hds_core::paths::Resolved;
use hds_core::AppPaths;
use hds_relocate::{
    Blocked, EnvironmentState, OldFolderInUse, Progress, ProjectState, Receipt, RelocateError,
    UnitResult,
};
use parking_lot::Mutex;

use super::background::runtime_control;
use crate::frb_generated::StreamSink;
use crate::state;

pub struct StorageInfoDto {
    pub config_dir: String,
    pub data_dir: String,
    pub state_dir: String,
    pub log_dir: String,
    pub cache_dir: String,
    pub runtimes_dir: String,
    pub python_envs_dir: String,
    /// Where new projects go.
    pub projects_dir: String,
    pub projects_dir_is_default: bool,
    /// The folders were given from outside: they cannot be changed here.
    pub is_override: bool,
    /// The data of an earlier version is used where it is; it has not been
    /// moved. A new projects folder is used once it has.
    pub using_old_folder: bool,
    /// Other folders with data of earlier versions, which are not used.
    pub also_found: Vec<String>,
    pub relocation: Option<RelocationReceiptDto>,
    /// Why the chosen projects folder is not used, or the last attempt to
    /// move the data did not work.
    pub last_problem: Option<String>,
}

pub struct RelocationPlanDto {
    pub from: String,
    pub to: String,
    pub projects_to: String,
    /// With the projects.
    pub bytes: i64,
    pub files: i64,
    pub project_names: Vec<String>,
    pub environments: Vec<String>,
    /// Folders whose data stays where it is, because they are links.
    pub linked: Vec<String>,
    /// Why it cannot begin now.
    pub blocked: Option<String>,
    /// `app_open`, `being_moved`, `runs_in_progress` (a move started now
    /// waits for them), `runtime_wont_stop`, `no_space` or `not_writable`.
    pub blocked_kind: Option<String>,
    /// The app may start the move without being asked to: false after three
    /// failures in a row.
    pub auto_start: bool,
    /// Why the last attempt did not work.
    pub last_problem: Option<String>,
}

pub struct RelocationProgressDto {
    /// `waiting`, `checking`, `copying`, `verifying`, `updating`,
    /// `switching` (it cannot be cancelled from here on) or `finishing`.
    pub phase: String,
    /// Of this phase; both are 0 where bytes are not counted.
    pub done_bytes: i64,
    pub total_bytes: i64,
    pub item: String,
    /// The last event. The data was moved unless `cancelled` or `error` is
    /// set.
    pub finished: bool,
    pub error: Option<String>,
    /// With `error`: see [`RelocationPlanDto::blocked_kind`].
    pub blocked_kind: Option<String>,
    pub cancelled: bool,
}

pub struct RelocationItemDto {
    pub name: String,
    /// Projects: `copied`, `kept` (still in the old folder) or `linked`.
    /// Environments: `unchecked`, `ok` or `needs_recreate`.
    pub state: String,
    /// Projects: where it is now. Environments: what is wrong with it.
    pub detail: String,
}

pub struct RelocationPointerDto {
    pub what: String,
    /// The file to correct, or else the place in the old folder it names.
    pub path: String,
}

pub struct RelocationReceiptDto {
    pub finished_at: String,
    pub app_version: String,
    pub from: String,
    pub to: String,
    pub files: i64,
    pub bytes: i64,
    pub projects: Vec<RelocationItemDto>,
    pub environments: Vec<RelocationItemDto>,
    /// What was not copied, relative to the old folder.
    pub left_behind: Vec<String>,
    /// Folders that are links: their data is where it was.
    pub linked: Vec<String>,
    /// What still names the old folder.
    pub still_pointing: Vec<RelocationPointerDto>,
    /// How many more there are than `still_pointing` lists.
    pub still_pointing_more: i64,
    /// Names of the schedules that were paused.
    pub paused_schedules: Vec<String>,
    /// What was in the way at the new place, under its new name.
    pub set_aside: Vec<String>,
    /// Older copies of projects, from an interrupted attempt.
    pub earlier_copies: Vec<String>,
    pub notes: Vec<String>,
    /// The start-up entry of the background runtime: `none`, `done` or
    /// `pending` (tried again at each start).
    pub unit: String,
    pub unit_problem: Option<String>,
    /// The person has seen the notice.
    pub seen: bool,
    /// Something still needs the old folder. Only when this is false may
    /// the app say that it can go (projects kept elsewhere were not looked
    /// into).
    pub old_folder_needed: bool,
}

fn signed(n: u64) -> i64 {
    i64::try_from(n).unwrap_or(i64::MAX)
}

fn display(p: &Path) -> String {
    p.display().to_string()
}

fn displays(paths: &[PathBuf]) -> Vec<String> {
    paths.iter().map(|p| display(p)).collect()
}

// ---- the folders --------------------------------------------------------------------------

/// What the started engine opened. The folders of the user must not even be
/// looked at when others were given.
static OPENED: Mutex<Option<Resolved>> = Mutex::new(None);

/// Tells windows that would move the data that this one uses the old folder.
/// Kept until the app ends, or until the data is to move after a start that
/// failed.
static OLD_FOLDER: Mutex<Option<OldFolderInUse>> = Mutex::new(None);

/// The folders `init_engine` uses, or would use.
pub(crate) fn folders_for(data_dir_override: Option<String>) -> Result<Resolved> {
    match data_dir_override.filter(|d| !d.trim().is_empty()) {
        Some(dir) => {
            let paths = AppPaths::rooted_at(dir);
            Ok(Resolved {
                target: paths.clone(),
                paths,
                pending: None,
                also_found: Vec::new(),
                is_override: true,
            })
        }
        None => Ok(AppPaths::locate()?),
    }
}

/// The folders for `init_engine`. Data of an earlier version that was not
/// moved is used where it is.
pub(crate) fn folders_to_open(data_dir_override: Option<String>) -> Result<AppPaths> {
    let mut folders = folders_for(data_dir_override.clone())?;
    if folders.pending.is_some() && OLD_FOLDER.lock().is_none() {
        match hds_relocate::use_old_folder(&folders, &runtime_control()) {
            Ok(held) => *OLD_FOLDER.lock() = held,
            Err(e @ RelocateError::Blocked(_)) => bail!("{e}. Start the app again when it is done"),
            Err(RelocateError::Refused(why)) => {
                // Another window may have just moved it.
                folders = folders_for(data_dir_override)?;
                ensure!(folders.pending.is_none(), why);
            }
            Err(e) => {
                // The folder of the lock cannot be written. A move could not
                // begin either, and it looks at the databases in use too.
                tracing::warn!("the use of the old data folder was not noted: {e}");
            }
        }
    }
    let paths = folders.paths.clone();
    *OPENED.lock() = Some(folders);
    Ok(paths)
}

/// The folders in use, as they are now.
fn folders() -> Result<Resolved> {
    let opened = OPENED.lock().clone();
    match opened {
        Some(o) if o.is_override => Ok(o),
        _ => folders_for(None),
    }
}

/// Make the folder for new projects if `parent` is that folder: readable for
/// the user alone. Other folders are the person's own.
pub(crate) fn ensure_projects_dir(parent: &Path) -> Result<()> {
    let paths = folders()?.paths;
    if parent == paths.projects_dir {
        paths.ensure_projects_dir()?;
    }
    Ok(())
}

pub fn storage_info() -> Result<StorageInfoDto> {
    let f = folders()?;
    let (is_default, choice_problem) = if f.is_override {
        (true, None)
    } else {
        match f.target.chosen_projects_dir() {
            Ok(dir) => (dir.is_none(), None),
            Err(why) => (
                true,
                Some(format!("the chosen projects folder cannot be used: {why}")),
            ),
        }
    };
    let move_problem = f
        .pending
        .as_ref()
        .and_then(|_| hds_relocate::status(&f.target).problem);
    // Data that is not in use has no receipt; an override may be a copy of
    // someone else's.
    let receipt = if f.is_override {
        None
    } else {
        hds_relocate::receipt(&f.paths)
    };
    let p = &f.paths;
    Ok(StorageInfoDto {
        config_dir: display(&p.config_dir),
        data_dir: display(&p.data_dir),
        state_dir: display(&p.state_dir),
        log_dir: display(&p.log_dir),
        cache_dir: display(&p.cache_dir),
        runtimes_dir: display(&p.runtimes_dir()),
        python_envs_dir: display(&p.python_envs_dir()),
        projects_dir: display(&p.projects_dir),
        projects_dir_is_default: is_default,
        is_override: f.is_override,
        using_old_folder: f.pending.is_some(),
        also_found: displays(&f.also_found),
        relocation: receipt.map(receipt_dto),
        last_problem: choice_problem.or(move_problem),
    })
}

/// Choose the folder for new projects, or go back to the default one
/// (`None`). It must exist. Projects that exist are not touched.
pub fn set_projects_dir(dir: Option<String>) -> Result<StorageInfoDto> {
    let f = folders()?;
    if !f.is_override {
        crate::audit_log::record(
            "settings",
            "changed the folder for new projects",
            "",
            "",
            f.target
                .save_projects_dir(dir.as_deref().map(Path::new))
                .map_err(Into::into),
        )?;
    }
    storage_info()
}

// ---- moving the data ----------------------------------------------------------------------

static CANCEL: AtomicBool = AtomicBool::new(false);

/// Look at the data of an earlier version or move it: one at a time, so that
/// none takes back the cancel of another, and not once the engine has
/// started.
fn with_old_data<T>(work: impl FnOnce() -> Result<T>) -> Result<T> {
    state::before_init(|| {
        CANCEL.store(false, Ordering::SeqCst);
        // Left by a start that failed; it would look like another window.
        *OLD_FOLDER.lock() = None;
        work()
    })
}

/// The data of an earlier version that has to move; none when there is
/// nothing to do or the engine has started. Changes nothing.
pub fn relocation_plan() -> Result<Option<RelocationPlanDto>> {
    let planned = with_old_data(look);
    if state::get().is_ok() {
        return Ok(None);
    }
    planned
}

fn look() -> Result<Option<RelocationPlanDto>> {
    let folders = folders_for(None)?;
    let Some(plan) = hds_relocate::plan(&folders, &runtime_control(), &CANCEL)? else {
        return Ok(None);
    };
    let status = hds_relocate::status(&folders.target);
    let bytes: u64 = plan.projects.iter().map(|p| p.bytes).sum();
    let files: u64 = plan.projects.iter().map(|p| p.files).sum();
    Ok(Some(RelocationPlanDto {
        from: display(&plan.from.paths.data_dir),
        to: display(&plan.to.data_dir),
        projects_to: display(&plan.to.projects_dir),
        bytes: signed(plan.data_bytes.saturating_add(bytes)),
        files: signed(plan.data_files.saturating_add(files)),
        project_names: plan.projects.into_iter().map(|p| p.name).collect(),
        environments: plan.environments,
        linked: displays(&plan.linked),
        blocked_kind: plan.blocked.as_ref().map(|b| b.kind().into()),
        blocked: plan.blocked.map(|b| b.to_string()),
        auto_start: status.starts_by_itself(),
        last_problem: status.problem,
    }))
}

/// Move the data of an earlier version. It has to be called before
/// `init_engine`, and refuses afterwards. The original is not changed. After
/// an error the app can go on with the old folder.
pub fn run_relocation(sink: StreamSink<RelocationProgressDto>) {
    run_relocation_with(&mut |p| {
        let _ = sink.add(p);
    });
}

/// `run_relocation` with events passed to `emit` (used by tests).
#[frb(ignore)]
pub fn run_relocation_with(emit: &mut dyn FnMut(RelocationProgressDto)) {
    let mut last = progress_dto(Progress {
        phase: hds_relocate::Phase::Checking,
        done_bytes: 0,
        total_bytes: 0,
        item: String::new(),
    });
    let moved = with_old_data(|| {
        let folders = folders_for(None)?;
        let host = runtime_control();
        let Some(plan) = hds_relocate::plan(&folders, &host, &CANCEL)? else {
            return Ok(());
        };
        hds_relocate::run(plan, &host, &CANCEL, &mut |p| {
            last.phase = p.phase.as_str().into();
            emit(progress_dto(p));
        })?;
        Ok(())
    });
    last.finished = true;
    if let Err(e) = moved {
        match e.downcast_ref::<RelocateError>() {
            Some(RelocateError::Cancelled) => last.cancelled = true,
            Some(RelocateError::Blocked(b)) => last.blocked_kind = Some(Blocked::kind(b).into()),
            _ => {}
        }
        if !last.cancelled {
            last.error = Some(format!("{e:#}"));
        }
    }
    emit(last);
}

fn progress_dto(p: Progress) -> RelocationProgressDto {
    RelocationProgressDto {
        phase: p.phase.as_str().into(),
        done_bytes: signed(p.done_bytes),
        total_bytes: signed(p.total_bytes),
        item: p.item,
        finished: false,
        error: None,
        blocked_kind: None,
        cancelled: false,
    }
}

/// Stop looking at the data or moving it. Nothing is lost: what was copied
/// is used by the next attempt.
pub fn cancel_relocation() {
    CANCEL.store(true, Ordering::SeqCst);
}

/// Let the app move the data by itself again at its next start.
pub fn retry_relocation_at_next_start() -> Result<()> {
    let f = folders()?;
    if f.pending.is_some() {
        hds_relocate::try_again_at_next_start(&f.target)?;
    }
    Ok(())
}

/// Forget what earlier attempts copied, so that the next one begins anew.
/// Returns copies of projects that are already in the new projects folder:
/// they stay, because they may have been used since.
pub fn relocation_start_over() -> Result<Vec<String>> {
    Ok(displays(&hds_relocate::start_over(&folders()?)?))
}

/// Held while the receipt is changed, so that no change is lost.
static RECEIPT: Mutex<()> = Mutex::new(());

/// The person has seen the notice about the move.
pub fn acknowledge_relocation() -> Result<()> {
    let f = folders()?;
    if !f.is_override {
        let _guard = RECEIPT.lock();
        hds_relocate::acknowledge(&f.paths)?;
    }
    Ok(())
}

/// After each start: do what could not be done when the data was moved.
/// Beside the start, because it runs Python and `systemctl`.
pub(crate) fn finish_move() {
    let opened = OPENED.lock().clone();
    let Some(opened) = opened.filter(|o| !o.is_override && o.pending.is_none()) else {
        return;
    };
    std::thread::spawn(move || {
        let _guard = RECEIPT.lock();
        match hds_relocate::finish(&opened.paths, &runtime_control()) {
            Ok(None) => {}
            Ok(Some(_)) => tracing::info!("the move of the data was finished"),
            Err(e) => tracing::warn!("the move of the data is not finished yet: {e}"),
        }
    });
}

fn receipt_dto(r: Receipt) -> RelocationReceiptDto {
    RelocationReceiptDto {
        old_folder_needed: r.old_folder_needed(),
        finished_at: r.finished_at,
        app_version: r.app_version,
        from: display(&r.from),
        to: display(&r.to),
        files: signed(r.files),
        bytes: signed(r.bytes),
        projects: r
            .projects
            .into_iter()
            .map(|p| RelocationItemDto {
                name: p.name,
                state: match p.state {
                    ProjectState::Copied => "copied",
                    ProjectState::Kept => "kept",
                    ProjectState::Linked => "linked",
                }
                .into(),
                detail: display(match p.state {
                    ProjectState::Kept => &p.from,
                    ProjectState::Copied | ProjectState::Linked => &p.to,
                }),
            })
            .collect(),
        environments: r
            .environments
            .into_iter()
            .map(|e| RelocationItemDto {
                name: e.name,
                state: match e.state {
                    EnvironmentState::Unchecked => "unchecked",
                    EnvironmentState::Ok => "ok",
                    EnvironmentState::NeedsRecreate => "needs_recreate",
                }
                .into(),
                detail: e.detail,
            })
            .collect(),
        left_behind: r.left_behind,
        linked: r.linked,
        still_pointing: r
            .still_pointing
            .into_iter()
            .map(|s| RelocationPointerDto {
                what: s.what,
                path: s.path,
            })
            .collect(),
        still_pointing_more: signed(r.still_pointing_more),
        paused_schedules: r.paused_schedules.into_iter().map(|s| s.name).collect(),
        set_aside: displays(&r.set_aside),
        earlier_copies: displays(&r.earlier_copies),
        notes: r.notes,
        unit: match r.unit {
            UnitResult::None => "none",
            UnitResult::Done => "done",
            UnitResult::Pending => "pending",
        }
        .into(),
        unit_problem: r.unit_problem,
        seen: r.seen,
    }
}
