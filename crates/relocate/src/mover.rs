//! The procedure: look, copy, verify, correct, switch, finish.

use std::collections::BTreeMap;
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::time::{Duration, Instant};

use chrono::{SecondsFormat, Utc};
use hds_core::AppPaths;
use hds_core::paths::LegacyInstall;
use hds_kernel::relocate::{Repair, repair_copy, verify_moved};
use hds_kernel::{Package, python};
use hds_metadata::{AppStore, AuditEvent};
use hds_service::UnitState;

use crate::copy::{self, Meter, STAGING, Staging, Tree};
use crate::error::{Blocked, RelocateError, Result, at};
use crate::files::{
    below, existing_part, exists, for_programs, make_dirs, patiently, plain, real, remove_file,
    rename, sync_dir, write_json,
};
use crate::host::RuntimeControl;
use crate::map::{PathMap, Style};
use crate::probe::{self, RuntimeLock};
use crate::scan::{self, Entry, Kind, PROJECTS, Source};
use crate::state::{
    self, EnvironmentState, FORMAT, MovedEnvironment, MovedProject, ProjectState, RECEIPT, REST,
    Receipt, Rest, RuntimeBefore, Status, UnitResult,
};
use crate::update::{Report, Update, check_source};
use crate::{Phase, Plan, PlannedProject, Progress, fail};

/// Kept free beyond the data itself, for the databases to work in.
const SPARE: u64 = 256 * 1024 * 1024;

/// What tests replace.
pub(crate) struct Limits {
    /// Free bytes at a folder that exists.
    pub(crate) free: fn(&Path) -> std::io::Result<u64>,
    /// How often to look again at what is waited for.
    pub(crate) poll: Duration,
    /// How long the runtime may take to stop.
    pub(crate) stop: Duration,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            free: |p| fs4::available_space(p),
            poll: Duration::from_secs(1),
            stop: Duration::from_secs(90),
        }
    }
}

/// Where things are and go, with every link followed.
struct Places {
    old: PathBuf,
    data: PathBuf,
    data_parent: PathBuf,
    projects: PathBuf,
}

fn text(path: &Path) -> Result<&str> {
    path.to_str()
        .ok_or_else(|| RelocateError::about(path, "the path has characters that are no text"))
}

fn places(from: &LegacyInstall, to: &AppPaths) -> Result<Places> {
    let old = std::fs::canonicalize(&from.paths.data_dir).map_err(at(&from.paths.data_dir))?;
    let data = real(&to.data_dir)?;
    let projects = real(&to.projects_dir)?;
    for path in [
        &old,
        &data,
        &projects,
        &from.paths.data_dir,
        &to.data_dir,
        &to.projects_dir,
    ] {
        text(path)?;
    }
    if data.starts_with(&old) || old.starts_with(&data) {
        return Err(RelocateError::about(
            &to.data_dir,
            "the new folder and the old one are inside each other",
        ));
    }
    let data_parent = data
        .parent()
        .ok_or_else(|| RelocateError::about(&data, "it is no folder for data"))?
        .to_path_buf();
    Ok(Places {
        old,
        data,
        data_parent,
        projects,
    })
}

/// The databases to look at for a process that has them open.
fn project_databases(old: &Path, source: &Source) -> Vec<PathBuf> {
    let of = |root: PathBuf, entries: &[Entry]| -> Vec<PathBuf> {
        scan::project_folders(entries)
            .into_iter()
            .map(|p| root.join(p).join("metadata.sqlite"))
            .collect()
    };
    let mut out = of(old.to_path_buf(), &source.data);
    for (name, entries) in &source.items {
        out.extend(of(old.join(PROJECTS).join(name), entries));
    }
    out
}

fn bytes(entries: &[Entry]) -> u64 {
    entries.iter().map(Entry::size).sum()
}

fn files(entries: &[Entry]) -> u64 {
    entries
        .iter()
        .filter(|e| matches!(e.kind, Kind::File { .. }))
        .count() as u64
}

/// Folders directly in the old one that are links.
fn linked(source: &Source) -> Vec<PathBuf> {
    source
        .data
        .iter()
        .filter(|e| e.rel.components().count() == 1 && matches!(e.kind, Kind::Link(_)))
        .map(|e| e.rel.clone())
        .collect()
}

/// Environments whose folder is really there. One behind a link is shared
/// with the old folder and must not be changed.
fn environments(source: &Source) -> Vec<String> {
    source
        .data
        .iter()
        .filter(|e| e.kind == Kind::Dir && e.rel.parent() == Some(Path::new("python-envs")))
        .filter_map(|e| e.rel.file_name()?.to_str().map(str::to_string))
        .filter(|name| hds_kernel::env::validate_name(name).is_ok())
        .collect()
}

/// Projects below a projects folder that is a link.
fn linked_projects(from: &LegacyInstall, to: &AppPaths, source: &Source) -> Vec<PlannedProject> {
    let is_link = source
        .data
        .iter()
        .any(|e| e.rel == Path::new(PROJECTS) && matches!(e.kind, Kind::Link(_)));
    if !is_link {
        return Vec::new();
    }
    let mut names: Vec<OsString> = std::fs::read_dir(from.paths.data_dir.join(PROJECTS))
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.file_name())
        .filter(|n| Path::new(n).extension().is_some_and(|e| e == "hdw"))
        .collect();
    names.sort();
    names
        .into_iter()
        .map(|name| PlannedProject {
            from: from.paths.data_dir.join(PROJECTS).join(&name),
            to: to.data_dir.join(PROJECTS).join(&name),
            name: name.to_string_lossy().into_owned(),
            bytes: 0,
            files: 0,
            state: ProjectState::Linked,
        })
        .collect()
}

/// Which disk a folder is on.
fn volume(path: &Path) -> Option<String> {
    let there = std::fs::canonicalize(existing_part(path)).ok()?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        Some(std::fs::metadata(there).ok()?.dev().to_string())
    }
    #[cfg(not(unix))]
    Some(
        there
            .components()
            .next()?
            .as_os_str()
            .to_string_lossy()
            .to_lowercase(),
    )
}

/// Whether there is space for the data, and for the projects too.
struct Space {
    free_data: u64,
    free_projects: u64,
    needed: u64,
    data_fits: bool,
    projects_fit: bool,
}

/// `have` is what earlier attempts already copied, of the data and of the
/// projects.
fn space(places: &Places, source: &Source, have: (u64, u64), limits: &Limits) -> Result<Space> {
    let free = |p: &Path| {
        let there = existing_part(p);
        (limits.free)(&for_programs(there)).map_err(at(there))
    };
    let with_reserve = |bytes: u64| {
        if bytes == 0 {
            0
        } else {
            bytes.saturating_add(bytes / 10).saturating_add(SPARE)
        }
    };
    let (free_data, free_projects) = (free(&places.data_parent)?, free(&places.projects)?);
    let data = with_reserve(bytes(&source.data).saturating_sub(have.0).max(1));
    let items: u64 = source.items.iter().map(|(_, e)| bytes(e)).sum();
    let items = with_reserve(items.saturating_sub(have.1));
    let data_fits = data <= free_data;
    let together = volume(&places.data_parent) == volume(&places.projects);
    let projects_fit = if together {
        data.saturating_add(items) <= free_data
    } else {
        items <= free_projects
    };
    Ok(Space {
        free_data,
        free_projects,
        needed: data,
        data_fits,
        projects_fit: data_fits && projects_fit,
    })
}

/// Bytes in a staging folder.
fn staged_bytes(dir: &Path) -> u64 {
    walkdir::WalkDir::new(dir)
        .into_iter()
        .flatten()
        .filter(|e| e.file_type().is_file())
        .filter_map(|e| e.metadata().ok())
        .map(|m| m.len())
        .sum()
}

/// What the attempt with the staging folder `dir` put in the projects
/// folder.
fn put_in_place(places: &Places, dir: &Path) -> Vec<PathBuf> {
    let items = places.projects.join(dir.file_name().unwrap_or_default());
    copy::placed_in(dir)
        .into_iter()
        .filter(|(key, to)| !is_staged(&items, key) && exists(to))
        .map(|(_, to)| to)
        .collect()
}

/// Whether the item `key` waits in the staging folder `items`.
fn is_staged(items: &Path, key: &str) -> bool {
    let name = key.strip_prefix(PROJECTS).and_then(|k| k.strip_prefix('/'));
    name.is_some_and(|n| exists(&items.join(n)))
}

fn already_copied(places: &Places) -> Result<(u64, u64)> {
    let found = Staging::find(&places.data_parent, text(&places.old)?, text(&places.data)?);
    Ok(found.map_or((0, 0), |dir| {
        let items = places.projects.join(dir.file_name().unwrap_or_default());
        let placed: u64 = put_in_place(places, &dir)
            .iter()
            .map(|p| staged_bytes(p))
            .sum();
        (staged_bytes(&dir), staged_bytes(&items) + placed)
    }))
}

/// Why the projects stay in the old folder, if they do.
fn keeps_projects(places: &Places, fits: bool) -> Option<String> {
    if places.projects.starts_with(&places.old) {
        Some("the folder for new projects is inside the old folder".into())
    } else if places.projects.starts_with(&places.data) {
        // That one is put in place as a whole.
        Some("the folder for new projects is inside the app's own data folder".into())
    } else if !fits {
        Some(format!(
            "there is not enough space at {}",
            plain(&places.projects).display()
        ))
    } else {
        None
    }
}

pub(crate) fn plan(
    from: LegacyInstall,
    to: AppPaths,
    host: &dyn RuntimeControl,
    cancel: &AtomicBool,
    limits: &Limits,
) -> Result<Plan> {
    let places = places(&from, &to)?;
    let source = scan::source(&places.old, cancel)?;
    let space = space(&places, &source, already_copied(&places)?, limits)?;
    let kept = keeps_projects(&places, space.projects_fit).is_some();
    let mut taken = Vec::new();
    let mut projects = linked_projects(&from, &to, &source);
    for (name, entries) in &source.items {
        let old = from.paths.data_dir.join(PROJECTS).join(name);
        let (new, state) = if kept {
            (old.clone(), ProjectState::Kept)
        } else {
            let new = scan::free_name(&places.projects, name, &taken);
            taken.push(new.clone());
            (to.projects_dir.join(new), item_state(entries))
        };
        projects.push(PlannedProject {
            name: name.to_string_lossy().into_owned(),
            from: old,
            to: new,
            bytes: bytes(entries),
            files: files(entries),
            state,
        });
    }
    let blocked = blocked_now(&from, &to, &places, &source, host)?.or_else(|| {
        (!space.data_fits).then(|| Blocked::NoSpace {
            folder: plain(&places.data_parent),
            needed: space.needed,
            free: space.free_data,
        })
    });
    Ok(Plan {
        data_bytes: bytes(&source.data),
        data_files: files(&source.data),
        projects,
        environments: environments(&source),
        linked: linked(&source),
        free_data: space.free_data,
        free_projects: space.free_projects,
        blocked,
        from,
        to,
    })
}

fn item_state(entries: &[Entry]) -> ProjectState {
    match entries.first().map(|e| &e.kind) {
        Some(Kind::Link(_)) => ProjectState::Linked,
        _ => ProjectState::Copied,
    }
}

/// What a look tells. The background runtime is not stopped for it, so its
/// locks hide those of others: [`run`] looks again.
fn blocked_now(
    from: &LegacyInstall,
    to: &AppPaths,
    places: &Places,
    source: &Source,
    host: &dyn RuntimeControl,
) -> Result<Option<Blocked>> {
    if to.state_dir.is_dir() {
        if probe::moving(to)?.is_none() {
            return Ok(Some(Blocked::BeingMoved));
        }
        if probe::old_folder(to, false)?.is_none() {
            return Ok(Some(Blocked::AppOpen { pid: None }));
        }
    }
    let running = host.running(&from.paths).map_err(RelocateError::Refused)?;
    if let Some(r) = running
        && r.runs > 0
    {
        return Ok(Some(Blocked::RunsInProgress { count: r.runs }));
    }
    let databases = project_databases(&places.old, source);
    match probe::nobody_uses(&places.old, &databases, running.is_none()) {
        Ok(()) => Ok(None),
        Err(RelocateError::Blocked(Blocked::AppOpen { pid }))
            if running.is_some() && pid == running.and_then(|r| r.pid) =>
        {
            Ok(None)
        }
        Err(RelocateError::Blocked(b)) => Ok(Some(b)),
        Err(e) => Err(e),
    }
}

pub(crate) fn start_over(from: &LegacyInstall, to: &AppPaths) -> Result<Vec<PathBuf>> {
    let Some(_moving) = probe::moving(to)? else {
        return Err(RelocateError::Blocked(Blocked::BeingMoved));
    };
    let places = places(from, to)?;
    let (old, new) = (text(&places.old)?, text(&places.data)?);
    let left = Staging::find(&places.data_parent, old, new)
        .map(|dir| put_in_place(&places, &dir))
        .unwrap_or_default();
    let left = left.iter().map(|p| plain(p)).collect();
    copy::discard(&places.data_parent, &places.projects, old, new)?;
    state::try_again_at_next_start(to)?;
    Ok(left)
}

pub(crate) fn run(
    plan: Plan,
    host: &dyn RuntimeControl,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(Progress),
    limits: &Limits,
) -> Result<Receipt> {
    let (from, to) = (plan.from, plan.to);
    let Some(_moving) = probe::moving(&to)? else {
        return Err(RelocateError::Blocked(Blocked::BeingMoved));
    };
    let Some(_nobody) = probe::old_folder(&to, false)? else {
        return Err(RelocateError::Blocked(Blocked::AppOpen { pid: None }));
    };
    if to.app_database().is_file() {
        // Another window was faster.
        return state::receipt(&to).ok_or_else(|| {
            RelocateError::about(&to.data_dir, "the new folder already has data in it")
        });
    }
    let mut status = state::status(&to);
    let failures = status.failures;
    status.failures += 1;
    status.problem = Some("the app ended while it moved the data".into());
    status.write(&to)?;

    let mut mover = Mover {
        from: &from,
        to: &to,
        host,
        limits,
        meter: Meter::new(cancel, progress),
        status,
        runtime: None,
        packages: BTreeMap::new(),
    };
    let moved = mover.move_data();
    let Mover {
        mut status,
        runtime,
        meter,
        ..
    } = mover;
    let error = match moved {
        Ok(()) => {
            // The new folder is in use from here on: nothing after this may
            // look like a failed move.
            if let Err(e) = Status::default().write(&to) {
                tracing::warn!("the state of the move was not written: {e}");
            }
            (meter.report)(Progress {
                phase: Phase::Finishing,
                done_bytes: 0,
                total_bytes: 0,
                item: String::new(),
            });
            let receipt = complete(&to, host);
            drop(runtime);
            return match receipt {
                Ok(r) => Ok(r),
                Err(e) => {
                    tracing::warn!("the move is to be finished at the next start: {e}");
                    state::receipt(&to).ok_or(e)
                }
            };
        }
        Err(e) => e,
    };
    match &error {
        RelocateError::Cancelled => (status.failures, status.problem) = (failures, None),
        RelocateError::Blocked(b) => {
            (status.failures, status.problem) = (failures, Some(b.to_string()));
        }
        e => status.problem = Some(e.to_string()),
    }
    // The old folder stays in use, and its schedules have to run.
    drop(runtime);
    if status.runtime.is_some_and(|r| r.active) {
        match host.start_entry() {
            Ok(()) => status.runtime = None,
            Err(e) => {
                tracing::warn!("the background runtime was not started again: {e}");
                let why = status.problem.take().unwrap_or_default();
                status.problem = Some(
                    format!("{why} The background runtime was not started again: {e}")
                        .trim()
                        .to_string(),
                );
            }
        }
    }
    if let Err(e) = status.write(&to) {
        tracing::warn!("the state of the move was not written: {e}");
    }
    Err(error)
}

struct Mover<'a> {
    from: &'a LegacyInstall,
    to: &'a AppPaths,
    host: &'a dyn RuntimeControl,
    limits: &'a Limits,
    meter: Meter<'a>,
    status: Status,
    /// Keeps a runtime off the old folder until the end.
    runtime: Option<RuntimeLock>,
    /// What the old environments hold, or why that is not known.
    packages: BTreeMap<String, std::result::Result<Vec<Package>, String>>,
}

impl Mover<'_> {
    fn move_data(&mut self) -> Result<()> {
        self.meter.begin(Phase::Checking, 0);
        let places = places(self.from, self.to)?;
        // Before the runtime is stopped for nothing.
        probe::nobody_hosts_runs(&places.old, false)?;
        self.quiet(&places.old)?;
        let mut source = scan::source(&places.old, self.meter.cancel)?;
        check_source(&source)?;
        self.nobody(&places, &source)?;

        let space = space(&places, &source, already_copied(&places)?, self.limits)?;
        if !space.data_fits {
            return Err(RelocateError::Blocked(Blocked::NoSpace {
                folder: plain(&places.data_parent),
                needed: space.needed,
                free: space.free_data,
            }));
        }
        let kept = keeps_projects(&places, space.projects_fit);
        let (mut staging, items) = self.staging(&places, &source, kept.is_some())?;
        copy::check_links(&source, kept.is_none(), &staging.dir)?;
        // Projects that an earlier attempt put in place, and that now stay
        // where they were, or were deleted there.
        let unused: Vec<PathBuf> = staging
            .placed
            .iter()
            .filter(|(key, placed)| {
                let here = source
                    .items
                    .iter()
                    .any(|(n, _)| **key == format!("{PROJECTS}/{}", n.to_string_lossy()));
                (kept.is_some() || !here) && !is_staged(&items, key) && exists(&placed.to)
            })
            .map(|(_, placed)| placed.to.clone())
            .collect();
        copy::keep_items(&items, |name| {
            kept.is_none() && source.items.iter().any(|(n, _)| n == name)
        })?;
        fail::point("staging")?;

        let mut changed = PathBuf::new();
        for _ in 0..2 {
            self.look_at_environments(&places, &source)?;
            let mut earlier = unused.clone();
            let trees = self.trees(
                &places,
                &source,
                &staging,
                &items,
                kept.is_some(),
                &mut earlier,
            )?;
            let map = self.map(&places, &trees, &source, kept.is_some())?;
            copy::copy(&trees, &mut staging, &map, &mut self.meter)?;
            fail::point("copy-done")?;
            copy::verify(&trees, &staging, &mut self.meter)?;
            fail::point("verified")?;
            if let Some(what) = self.changed(&places, &mut source)? {
                changed = what;
                continue;
            }

            self.meter.begin(Phase::Updating, 0);
            let mut update = Update::new(&map, &trees);
            update.run(&self.meter)?;
            let mut report = update.report;
            if let Some(why) = &kept
                && !source.items.is_empty()
            {
                report
                    .notes
                    .push(format!("The projects are still in the old folder: {why}"));
            }
            let environments = self.repair_environments(&places, &trees, &map)?;
            if let Some(locks) = scan::copy_locks(&trees[0].entries)
                && let Err(e) = make_dirs(&trees[0].stage.join(locks))
            {
                // The first kernel on a copy makes it too.
                tracing::warn!("the folder of the locks was not made: {e}");
            }
            fail::point("updated")?;
            copy::sync_folders(&trees)?;
            // It took a while: is it still a copy of what is there?
            if let Some(what) = self.changed(&places, &mut source)? {
                changed = what;
                continue;
            }
            let receipt = self.receipt(
                &places,
                &source,
                &staging,
                &trees,
                environments,
                report,
                earlier,
            );
            let rest = self.rest(&items);
            self.meter.check()?;
            return self.switch(&places, &mut staging, &trees, receipt, &rest);
        }
        Err(RelocateError::Changed(
            self.from.paths.data_dir.join(changed),
        ))
    }

    fn nobody(&self, places: &Places, source: &Source) -> Result<()> {
        probe::nobody_uses(&places.old, &project_databases(&places.old, source), true)
    }

    /// What is no longer as in `source`, which then is as it is now.
    fn changed(&self, places: &Places, source: &mut Source) -> Result<Option<PathBuf>> {
        let now = scan::source(&places.old, self.meter.cancel)?;
        check_source(&now)?;
        self.nobody(places, &now)?;
        let what = source.difference(&now);
        *source = now;
        Ok(what)
    }

    /// Wait for background runs, stop the runtime, and keep it off.
    fn quiet(&mut self, old: &Path) -> Result<()> {
        let legacy = &self.from.paths;
        let mut waited = false;
        let running = loop {
            self.meter.check()?;
            let running = self.host.running(legacy).map_err(RelocateError::Refused)?;
            match running {
                Some(r) if r.runs > 0 => {
                    if !waited {
                        self.meter.begin(Phase::Waiting, 0);
                        waited = true;
                    }
                    self.meter.item(match r.runs {
                        1 => "1 background run".to_string(),
                        n => format!("{n} background runs"),
                    });
                    std::thread::sleep(self.limits.poll);
                }
                other => break other,
            }
        };
        // How it was before the first attempt counts: a later one finds the
        // runtime stopped.
        let entry = match self.host.entry() {
            Ok(UnitState::Ours { enabled, active }) => Some(RuntimeBefore { enabled, active }),
            Ok(UnitState::Absent | UnitState::Foreign) => None,
            // It is there, and cannot be asked about.
            Err(_) => Some(RuntimeBefore {
                enabled: false,
                active: running.is_some(),
            }),
        };
        let before = self.status.runtime;
        self.status.runtime = entry.map(|e| RuntimeBefore {
            enabled: e.enabled || before.is_some_and(|b| b.enabled),
            active: e.active || before.is_some_and(|b| b.active),
        });
        self.status.write(self.to)?;
        if running.is_some() {
            self.host.drain(legacy).map_err(RelocateError::Refused)?;
            fail::point("drained")?;
        }
        let started = Instant::now();
        loop {
            match probe::runtime_lock(old)? {
                RuntimeLock::Held => {}
                lock => {
                    self.runtime = Some(lock);
                    break;
                }
            }
            if !waited {
                self.meter.begin(Phase::Waiting, 0);
                self.meter.item("the background runtime");
                waited = true;
            }
            if started.elapsed() > self.limits.stop {
                return Err(RelocateError::Blocked(Blocked::RuntimeWontStop {
                    pid: running.and_then(|r| r.pid),
                }));
            }
            self.meter.check()?;
            std::thread::sleep(self.limits.poll.min(Duration::from_millis(200)));
        }
        if waited {
            self.meter.begin(Phase::Checking, 0);
        }
        Ok(())
    }

    /// Make or find the staging folders: for the data, and for the items of
    /// the projects folder. That they can be made says that there can be
    /// written.
    fn staging(&self, places: &Places, source: &Source, kept: bool) -> Result<(Staging, PathBuf)> {
        let refused = |folder: &Path, why: &dyn std::fmt::Display| {
            RelocateError::Blocked(Blocked::NotWritable {
                folder: plain(folder),
                why: why.to_string(),
            })
        };
        let parent = &places.data_parent;
        make_dirs(parent).map_err(|e| refused(parent, &e))?;
        let (old, new) = (text(&places.old)?, text(&places.data)?);
        let found = Staging::find(parent, old, new);
        let staging = Staging::open(parent, found, old, new).map_err(|e| match e {
            RelocateError::Io { source, .. }
                if source.kind() == std::io::ErrorKind::PermissionDenied
                    || source.kind() == std::io::ErrorKind::ReadOnlyFilesystem =>
            {
                refused(parent, &source)
            }
            e => e,
        })?;
        let items = places.projects.join(format!("{STAGING}{}", staging.id));
        if !kept && !source.items.is_empty() {
            make_dirs(&places.projects)
                .and_then(|()| make_dirs(&items))
                .map_err(|e| refused(&places.projects, &e))?;
        }
        Ok((staging, items))
    }

    /// Ask each old environment for its packages while it is whole. Its
    /// Python writes nothing (`-I -B`).
    fn look_at_environments(&mut self, places: &Places, source: &Source) -> Result<()> {
        for name in environments(source) {
            self.meter.check()?;
            self.meter.item(format!("python-envs/{name}"));
            if self.packages.contains_key(&name) {
                continue;
            }
            // Not through `EnvStore`, which makes its lock folder.
            let env = for_programs(&places.old.join("python-envs").join(&name));
            let found = hds_kernel::ops::list_packages(&python::interpreter_in(&env))
                .map_err(|e| e.to_string());
            self.packages.insert(name, found);
        }
        Ok(())
    }

    fn trees(
        &self,
        places: &Places,
        source: &Source,
        staging: &Staging,
        items: &Path,
        kept: bool,
        earlier: &mut Vec<PathBuf>,
    ) -> Result<Vec<Tree>> {
        let mut out = vec![Tree {
            key: "data".into(),
            old: places.old.clone(),
            new: self.to.data_dir.clone(),
            real_new: places.data.clone(),
            stage: staging.dir.clone(),
            entries: source.data.clone(),
            in_place: false,
        }];
        if kept {
            return Ok(out);
        }
        let mut taken: Vec<OsString> = Vec::new();
        for (name, entries) in &source.items {
            let mut tree = Tree {
                key: format!("{PROJECTS}/{}", name.to_string_lossy()),
                old: places.old.join(PROJECTS).join(name),
                new: PathBuf::new(),
                real_new: PathBuf::new(),
                stage: items.join(name),
                entries: entries.clone(),
                in_place: false,
            };
            let mut new_name = None;
            // Put in place by an attempt that did not get to the end. As
            // long as the copy is in the staging folder, what has its name
            // now is something else.
            if let Some(placed) = staging.placed.get(&tree.key)
                && !exists(&tree.stage)
                && exists(&placed.to)
            {
                if placed.state == tree.state() {
                    new_name = placed.to.file_name().map(OsString::from);
                    tree.in_place = true;
                } else {
                    earlier.push(placed.to.clone());
                }
            }
            let new_name =
                new_name.unwrap_or_else(|| scan::free_name(&places.projects, name, &taken));
            taken.push(new_name.clone());
            tree.new = self.to.projects_dir.join(&new_name);
            tree.real_new = places.projects.join(&new_name);
            if tree.in_place {
                tree.stage = tree.real_new.clone();
            }
            out.push(tree);
        }
        Ok(out)
    }

    fn map(&self, places: &Places, trees: &[Tree], source: &Source, kept: bool) -> Result<PathMap> {
        let spelled = &self.from.paths.data_dir;
        // Both ways of writing the old folder, each to its own new form.
        let mut moves: Vec<(String, Option<String>)> = Vec::new();
        let mut add = |rel: &Path, new: Option<(&Path, &Path)>| {
            for (old, to) in [(spelled, new.map(|n| n.0)), (&places.old, new.map(|n| n.1))] {
                // Names that are no text are in none of the app's records.
                if let Some(old) = below(old, rel).to_str() {
                    let to = to.and_then(Path::to_str).map(str::to_string);
                    moves.push((old.to_string(), to));
                }
            }
        };
        add(Path::new(""), Some((&self.to.data_dir, &places.data)));
        let is_folder = !source.data.iter().any(|e| e.rel == Path::new(PROJECTS));
        if kept {
            add(Path::new(PROJECTS), None);
        } else if is_folder {
            add(
                Path::new(PROJECTS),
                Some((&self.to.projects_dir, &places.projects)),
            );
        }
        for tree in trees.iter().filter(|t| t.key != "data") {
            let name = tree.old.file_name().unwrap_or_default();
            add(
                &Path::new(PROJECTS).join(name),
                Some((&tree.new, &tree.real_new)),
            );
        }
        Ok(PathMap::new(Style::current(), moves))
    }

    /// Give the copied environments the paths they will have.
    fn repair_environments(
        &self,
        places: &Places,
        trees: &[Tree],
        map: &PathMap,
    ) -> Result<Vec<MovedEnvironment>> {
        let mut out = Vec::new();
        for (name, packages) in &self.packages {
            let staged = trees[0].stage.join("python-envs").join(name);
            if !staged.is_dir() {
                continue;
            }
            let repair = |old: &Path, new: &Path| {
                let env = |root: &Path| root.join("python-envs").join(name);
                repair_copy(&staged, &env(old), &env(new), &|p| map.map(p))
                    .map_err(|e| RelocateError::about(&staged, e))
            };
            let spelled = &self.from.paths.data_dir;
            let mut done = repair(spelled, &self.to.data_dir)?;
            if *spelled != places.old {
                // Programs name the folder in either way.
                done = repair(&places.old, &places.data)?;
            }
            let (state, detail) = match (packages, done) {
                (Err(why), _) => (
                    EnvironmentState::NeedsRecreate,
                    format!("it did not work before the move either: {why}"),
                ),
                (_, Repair::Unusable(why)) => (EnvironmentState::NeedsRecreate, why),
                _ => (EnvironmentState::Unchecked, String::new()),
            };
            out.push(MovedEnvironment {
                name: name.clone(),
                state,
                detail,
            });
        }
        Ok(out)
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "one for each part of the receipt"
    )]
    fn receipt(
        &self,
        places: &Places,
        source: &Source,
        staging: &Staging,
        trees: &[Tree],
        environments: Vec<MovedEnvironment>,
        mut report: Report,
        earlier: Vec<PathBuf>,
    ) -> Receipt {
        let old = &self.from.paths.data_dir;
        let mut projects: Vec<MovedProject> = linked_projects(self.from, self.to, source)
            .into_iter()
            .map(|p| MovedProject {
                name: p.name,
                from: p.from,
                to: p.to,
                state: p.state,
            })
            .collect();
        for (name, entries) in &source.items {
            let from = old.join(PROJECTS).join(name);
            let tree = trees
                .iter()
                .find(|t| t.old == places.old.join(PROJECTS).join(name));
            projects.push(MovedProject {
                name: name.to_string_lossy().into_owned(),
                to: tree.map_or(from.clone(), |t| t.new.clone()),
                state: tree.map_or(ProjectState::Kept, |_| item_state(entries)),
                from,
            });
        }
        if self.status.runtime.is_none() && matches!(self.host.entry(), Ok(UnitState::Foreign)) {
            report.points(
                "the start-up entry of the background runtime, which the app did not write",
                "hds-runtime.service",
            );
        }
        Receipt {
            format: FORMAT,
            id: staging.id.clone(),
            finished_at: now(),
            app_version: hds_core::APP_VERSION.into(),
            from: old.clone(),
            to: self.to.data_dir.clone(),
            files: trees.iter().map(|t| files(&t.entries)).sum(),
            bytes: trees.iter().map(Tree::bytes).sum(),
            projects,
            environments,
            left_behind: source.left.clone(),
            linked: linked(source)
                .iter()
                .map(|p| p.display().to_string())
                .collect(),
            still_pointing: report.still_pointing,
            still_pointing_more: report.more,
            paused_schedules: report.paused,
            set_aside: Vec::new(),
            earlier_copies: earlier.iter().map(|p| plain(p)).collect(),
            notes: report.notes,
            unit: match self.status.runtime {
                Some(_) => UnitResult::Pending,
                None => UnitResult::None,
            },
            unit_problem: None,
            seen: false,
        }
    }

    fn rest(&self, items: &Path) -> Rest {
        Rest {
            format: FORMAT,
            runtime: self.status.runtime,
            packages: self
                .packages
                .iter()
                .filter_map(|(name, found)| {
                    let list = found.as_ref().ok()?;
                    let pairs = list.iter().map(|p| (p.name.clone(), p.version.clone()));
                    Some((name.clone(), pairs.collect()))
                })
                .collect(),
            audited: false,
            staging: exists(items).then(|| items.to_path_buf()),
        }
    }

    /// Put everything in place. The last rename is the one that counts.
    fn switch(
        &mut self,
        places: &Places,
        staging: &mut Staging,
        trees: &[Tree],
        mut receipt: Receipt,
        rest: &Rest,
    ) -> Result<()> {
        self.meter.begin(Phase::Switching, 0);
        fail::point("switch")?;
        let mut aside = None;
        let mut placed: Vec<&Tree> = Vec::new();
        let done = (|| {
            self.make_way(&places.data, staging, &mut aside)?;
            // One of an earlier attempt may have been given its name back.
            receipt.set_aside = staging.set_aside.iter().map(|p| plain(p)).collect();
            receipt.set_aside.retain(|p| exists(p));
            write_json(&staging.dir.join(REST), rest)?;
            write_json(&staging.dir.join(RECEIPT), &receipt)?;
            for tree in trees.iter().filter(|t| t.key != "data" && !t.in_place) {
                staging.placing(&tree.key, &tree.real_new, tree.state())?;
                fail::point("placing")?;
                if exists(&tree.real_new) {
                    // Made in the last moments; a rename could replace it.
                    return Err(RelocateError::about(
                        &tree.real_new,
                        "something else has this name now",
                    ));
                }
                placed.push(tree);
                rename(&tree.stage, &tree.real_new)?;
                fail::point("placed")?;
            }
            staging.close()?;
            fail::point("before-switch")?;
            rename(&staging.dir, &places.data)
        })();
        if let Err(e) = done {
            if places.data.join("app.sqlite").is_file() {
                // The rename went through, and only making it last did not.
                tracing::warn!("after the switch: {e}");
                return Ok(());
            }
            // Leave no second copies where people look for their projects.
            for tree in placed.into_iter().rev() {
                if !exists(&tree.stage)
                    && let Err(e) = rename(&tree.real_new, &tree.stage)
                        .and_then(|()| staging.withdrawn(&tree.key))
                {
                    tracing::warn!("a copied project stays at its new place: {e}");
                }
            }
            if let Some(aside) = aside
                && exists(&aside)
                && !exists(&places.data)
                && let Err(e) = rename(&aside, &places.data)
            {
                tracing::warn!("a folder that was set aside stays there: {e}");
            }
            return Err(e);
        }
        fail::point("switched")?;
        tracing::info!(
            files = receipt.files,
            bytes = receipt.bytes,
            "the app's data was moved"
        );
        Ok(())
    }

    /// Free the name of the new folder. An empty folder goes; anything else
    /// that has no data of the app is set aside, never deleted or mixed in.
    /// `aside` is what has to have its name back if the switch fails.
    fn make_way(
        &self,
        data: &Path,
        staging: &mut Staging,
        aside: &mut Option<PathBuf>,
    ) -> Result<()> {
        if !exists(data) {
            return Ok(());
        }
        if exists(&data.join("app.sqlite")) {
            return Err(RelocateError::about(
                data,
                "the new folder already has data in it",
            ));
        }
        if data.is_dir() && patiently(|| std::fs::remove_dir(data)).is_ok() {
            return Ok(());
        }
        let parent = data.parent().unwrap_or(data);
        let mut name = data.file_name().unwrap_or_default().to_os_string();
        name.push(format!(".set-aside-{}", Utc::now().format("%Y%m%d-%H%M%S")));
        let to = parent.join(scan::free_name(parent, &name, &[]));
        staging.setting_aside(&to)?;
        *aside = Some(to.clone());
        rename(data, &to)?;
        fail::point("set-aside")
    }
}

fn now() -> String {
    Utc::now().to_rfc3339_opts(SecondsFormat::Millis, true)
}

/// Do what can only be done at the new place: look at the environments,
/// write the start-up entry anew, note the move in the audit log. For each
/// start of the app, before or after it opens its data; whatever does not
/// work is tried again at the next one. `None` when there is nothing to do.
pub fn finish(paths: &AppPaths, host: &dyn RuntimeControl) -> Result<Option<Receipt>> {
    if !paths.data_dir.join(REST).is_file() {
        return Ok(None);
    }
    // Another window is at it.
    let Some(_moving) = probe::moving(paths)? else {
        return Ok(None);
    };
    let done = complete(paths, host)?;
    // The app may have ended between the switch and this.
    if state::status(paths) != Status::default() {
        Status::default().write(paths)?;
    }
    Ok(Some(done))
}

fn complete(paths: &AppPaths, host: &dyn RuntimeControl) -> Result<Receipt> {
    let (receipt_file, rest_file) = (paths.data_dir.join(RECEIPT), paths.data_dir.join(REST));
    let missing = |f: &Path| RelocateError::about(f, "it is missing or damaged");
    let mut receipt: Receipt = state::read(&receipt_file).ok_or_else(|| missing(&receipt_file))?;
    if !rest_file.is_file() {
        return Ok(receipt);
    }
    let mut rest: Rest = state::read(&rest_file).ok_or_else(|| missing(&rest_file))?;

    for i in 0..receipt.environments.len() {
        let env = &mut receipt.environments[i];
        if env.state != EnvironmentState::Unchecked {
            continue;
        }
        let expected: Vec<Package> = rest
            .packages
            .get(&env.name)
            .into_iter()
            .flatten()
            .map(|(name, version)| Package {
                name: name.clone(),
                version: version.clone(),
                local: true,
                summary: String::new(),
                required_by: Vec::new(),
            })
            .collect();
        let found = verify_moved(&paths.python_envs_dir().join(&env.name), &expected);
        (env.state, env.detail) = match found {
            Ok(Repair::Repaired) => (EnvironmentState::Ok, String::new()),
            Ok(Repair::ScriptsStale(which)) => (
                EnvironmentState::Ok,
                format!("these programs do not work in a terminal: {which}"),
            ),
            Ok(Repair::Unusable(why)) => (EnvironmentState::NeedsRecreate, why),
            Err(e) => (EnvironmentState::NeedsRecreate, e.to_string()),
        };
        write_json(&receipt_file, &receipt)?;
        fail::point("environment")?;
    }

    if !rest.audited {
        match note_in_audit_log(paths, &receipt.id) {
            Ok(()) => {
                rest.audited = true;
                write_json(&rest_file, &rest)?;
            }
            Err(e) => tracing::warn!("the move is not in the audit log yet: {e}"),
        }
    }

    if let (UnitResult::Pending, Some(before)) = (receipt.unit, rest.runtime) {
        let mut was = before;
        // systemd may not have answered before the switch. That the entry is
        // on is written down first, because a failure below turns it off.
        if let Ok(UnitState::Ours { enabled, active }) = host.entry() {
            was.active |= active;
            let now = RuntimeBefore {
                enabled: was.enabled || enabled,
                ..was
            };
            rest.runtime = Some(now);
            if now == before {
                // Nothing new.
            } else if let Err(e) = write_json(&rest_file, &rest) {
                tracing::warn!("the state of the start-up entry was not written down: {e}");
            } else {
                was = now;
            }
        }
        let was = UnitState::Ours {
            enabled: was.enabled,
            active: was.active,
        };
        match host.rewrite_entry(paths, was) {
            Ok(()) => (receipt.unit, receipt.unit_problem) = (UnitResult::Done, None),
            Err(e) => {
                tracing::warn!("the start-up entry is not written anew yet");
                receipt.unit_problem = Some(e);
            }
        }
        write_json(&receipt_file, &receipt)?;
        fail::point("unit")?;
    }

    // Empty once everything was put in place.
    if let Some(dir) = &rest.staging
        && dir
            .file_name()
            .is_some_and(|n| n.to_string_lossy().starts_with(STAGING))
    {
        let _ = patiently(|| std::fs::remove_dir(dir));
    }
    let journal = paths.data_dir.join(copy::JOURNAL);
    if journal.is_file() {
        remove_file(&journal)?;
    }
    if receipt.unit != UnitResult::Pending && rest.audited {
        remove_file(&rest_file)?;
        sync_dir(&paths.data_dir)?;
    }
    Ok(receipt)
}

/// Once, also when the app ended just after the entry was made.
fn note_in_audit_log(
    paths: &AppPaths,
    id: &str,
) -> std::result::Result<(), hds_metadata::MetadataError> {
    let (mut store, _) = AppStore::open(&paths.app_database(), &paths.backups_dir())?;
    let there = store.audit_list(&hds_metadata::AuditFilter {
        category: Some("settings".into()),
        text: Some(id.into()),
        before_id: None,
        limit: 1,
    })?;
    if there.is_empty() {
        store.audit(
            &AuditEvent::new("settings", "moved the app's data folder", "data folder")
                .detail(format!("move {id}")),
        )?;
    }
    Ok(())
}
