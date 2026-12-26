//! Correcting the paths kept in the copied data. Only what the app wrote
//! itself is changed. SQL, notebooks, recipes and pipelines are the user's:
//! what of them still names the old folder is reported.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use chrono::Utc;
use hds_core::fs_guard;
use hds_governance::quality::store;
use hds_metadata::app_store::APP_MIGRATIONS;
use hds_metadata::{AppStore, MetadataError, migrate};
use hds_project::{Project, ProjectError};
use hds_scheduler::ledger::RUNTIME_MIGRATIONS;
use hds_warehouse::WarehouseStore;
use rusqlite::{Connection, OpenFlags, OptionalExtension, Transaction, params};
use serde_json::Value;

use crate::copy::{Meter, Tree};
use crate::error::{RelocateError, Result, at};
use crate::files::{below, exists, for_programs, patiently, plain, write_json};
use crate::map::PathMap;
use crate::scan::{Entry, Kind, PROJECTS, Source, project_folders};
use crate::state::{PausedSchedule, StillPointing};

const APP_DB: &str = "app.sqlite";
const RUNTIME_DB: &str = "runtime.sqlite";
const PROJECT_DB: &str = "metadata.sqlite";
/// The files with project or notebook paths as keys.
const KEYED: [&str; 2] = ["trusted-notebooks.json", "python-envs/bindings.json"];
/// Larger files of a project are not searched for the old folder.
const MAX_SEARCHED: u64 = 4 * 1024 * 1024;
const MAX_LISTED: usize = 200;

/// For the receipt.
#[derive(Debug, Default)]
pub(crate) struct Report {
    pub(crate) still_pointing: Vec<StillPointing>,
    pub(crate) more: u64,
    pub(crate) paused: Vec<PausedSchedule>,
    pub(crate) notes: Vec<String>,
}

impl Report {
    pub(crate) fn points(&mut self, what: impl Into<String>, path: impl Into<String>) {
        let found = StillPointing {
            what: what.into(),
            path: path.into(),
        };
        if self.still_pointing.contains(&found) {
            return;
        }
        if self.still_pointing.len() < MAX_LISTED {
            self.still_pointing.push(found);
        } else {
            self.more += 1;
        }
    }
}

/// The copied data and where everything goes.
pub(crate) struct Update<'a> {
    pub(crate) map: &'a PathMap,
    pub(crate) trees: &'a [Tree],
    pub(crate) report: Report,
    /// There is no approval key, so there must be nothing it signed.
    no_key: bool,
}

/// Refuse data that cannot be corrected safely, before anything is copied.
pub(crate) fn check_source(source: &Source) -> Result<()> {
    let refused = |what: &Path| {
        RelocateError::Refused(format!(
            "{} in the old folder is a link; put the file itself there to move the data",
            what.display()
        ))
    };
    let is_link = |entries: &[Entry], rel: &Path| {
        entries
            .iter()
            .any(|e| e.rel == rel && matches!(e.kind, Kind::Link(_)))
    };
    // The copy would be a link to the original, and be changed. The same
    // holds for the files SQLite keeps beside a database.
    let beside = |entries: &[Entry], db: &Path| {
        ["-wal", "-shm", "-journal"].into_iter().find_map(|end| {
            let mut file = db.as_os_str().to_owned();
            file.push(end);
            let file = PathBuf::from(file);
            is_link(entries, &file).then_some(file)
        })
    };
    for name in [APP_DB, RUNTIME_DB, "approval.key"].iter().chain(&KEYED) {
        if is_link(&source.data, Path::new(name)) {
            return Err(refused(Path::new(name)));
        }
    }
    for db in [APP_DB, RUNTIME_DB] {
        if let Some(file) = beside(&source.data, Path::new(db)) {
            return Err(refused(&file));
        }
    }
    let data = (PathBuf::new(), &source.data);
    let items = source
        .items
        .iter()
        .map(|(name, entries)| (Path::new(PROJECTS).join(name), entries));
    for (root, entries) in std::iter::once(data).chain(items) {
        for project in project_folders(entries) {
            if let Some(file) = beside(entries, &project.join(PROJECT_DB)) {
                return Err(refused(&root.join(file)));
            }
        }
    }
    Ok(())
}

impl<'a> Update<'a> {
    pub(crate) fn new(map: &'a PathMap, trees: &'a [Tree]) -> Self {
        Self {
            map,
            trees,
            report: Report::default(),
            no_key: false,
        }
    }

    pub(crate) fn run(&mut self, meter: &Meter<'_>) -> Result<()> {
        let trees = self.trees;
        let Some(data) = trees.iter().find(|t| t.key == "data") else {
            return Err(RelocateError::Refused("there is no data to move".into()));
        };
        self.load_key(&data.stage)?;
        let app = data.stage.join(APP_DB);
        let chain = audit_chain(&app)?;
        change(&app, Some(APP_MIGRATIONS.latest_version()), |tx| {
            self.app(tx)
        })?;
        if audit_chain(&app)? != chain {
            return Err(RelocateError::about(&app, "the audit log is not whole"));
        }
        meter.check()?;
        if data.has_file(Path::new(RUNTIME_DB)) {
            let latest = Some(RUNTIME_MIGRATIONS.latest_version());
            change(&data.stage.join(RUNTIME_DB), latest, |tx| self.runtime(tx))?;
        }
        for name in KEYED {
            if data.has_file(Path::new(name)) {
                self.keys(&data.stage.join(name), name)?;
            }
        }
        for tree in trees {
            for project in project_folders(&tree.entries) {
                meter.check()?;
                self.project(tree, &project)?;
            }
            self.search_files(tree, meter)?;
        }
        self.warehouses(data, meter)
    }

    /// The key must be there before any mark is looked at: without it a
    /// random one would be used, and every approval lost without a word.
    fn load_key(&mut self, data: &Path) -> Result<()> {
        let path = data.join("approval.key");
        let key = hds_core::paths::read_key(&path)
            .map_err(|e| RelocateError::Refused(format!("this computer's approval key: {e}")))?;
        match key {
            Some(key) => {
                store::set_approval_key(key);
                if !store::approval_key_is(&key) {
                    return Err(RelocateError::Refused(
                        "another approval key is already in use; start the app again".into(),
                    ));
                }
            }
            // Versions before 0.2 had none, and signed nothing.
            None => self.no_key = true,
        }
        Ok(())
    }

    /// Where the copy of `path`, a path at the new place, is now.
    fn staged(&self, path: &Path) -> Option<PathBuf> {
        // On Windows one of them can have `\\?\` and the other not.
        let path = plain(path);
        self.trees.iter().find_map(|t| {
            [&t.new, &t.real_new]
                .into_iter()
                .find_map(|new| path.strip_prefix(plain(new)).ok())
                .map(|rel| below(&t.stage, rel))
        })
    }

    /// The new place of a path in the old folder, if it was copied. One
    /// that was not, say in the logs, stays as it is and is reported.
    fn moved(&mut self, path: &str, what: &str) -> Option<String> {
        let to = self.map.map(path)?;
        let copied = match fs::canonicalize(path) {
            // There is nothing at the old place either.
            Err(_) => true,
            Ok(real) => match real.to_str().and_then(|r| self.map.map(r)) {
                Some(to) => self.staged(Path::new(&to)).is_none_or(|p| exists(&p)),
                None => true,
            },
        };
        if copied {
            Some(to)
        } else {
            self.report.points(what, path);
            None
        }
    }

    /// Correct the text at `pointer` in `json`. Returns whether it changed.
    fn correct(&mut self, json: &mut Value, pointer: &str, what: &str) -> bool {
        let Some(Value::String(path)) = json.pointer_mut(pointer) else {
            return false;
        };
        match self.moved(path, what) {
            Some(to) => {
                *path = to;
                true
            }
            None => false,
        }
    }

    fn app(&mut self, tx: &Transaction<'_>) -> Result<Rows> {
        let fail = |e: rusqlite::Error| RelocateError::about(APP_DB, e);
        let mut rows = Rows::new();
        if has_table(tx, "recent_projects").map_err(fail)? {
            let recent: Vec<(String, String)> = all(
                tx,
                "SELECT path, last_opened_at FROM recent_projects ORDER BY path",
            )
            .map_err(fail)?;
            for (path, opened) in recent {
                let Some(to) = self.moved(&path, "a recent project").filter(|t| *t != path) else {
                    continue;
                };
                let there: Option<String> = tx
                    .query_row(
                        "SELECT last_opened_at FROM recent_projects WHERE path = ?1",
                        [&to],
                        |r| r.get(0),
                    )
                    .optional()
                    .map_err(fail)?;
                // One project under two names: the later visit counts.
                if let Some(other) = there {
                    let gone = if other >= opened { &path } else { &to };
                    tx.execute("DELETE FROM recent_projects WHERE path = ?1", [gone])
                        .map_err(fail)?;
                    *rows.entry("recent_projects".into()).or_default() -= 1;
                }
                tx.execute(
                    "UPDATE recent_projects SET path = ?2 WHERE path = ?1",
                    params![path, to],
                )
                .map_err(fail)?;
            }
        }
        if has_table(tx, "connections").map_err(fail)? {
            let saved: Vec<(String, String, String)> = all(
                tx,
                "SELECT id, name, config FROM connections ORDER BY name, id",
            )
            .map_err(fail)?;
            for (id, name, text) in saved {
                let Ok(mut config) = serde_json::from_str::<Value>(&text) else {
                    continue;
                };
                let what = format!("connection {name}");
                let mut changed = false;
                for pointer in [
                    "/file_path",
                    "/tls/ca_cert_path",
                    "/tls/client_cert_path",
                    "/tls/client_key_path",
                ] {
                    changed |= self.correct(&mut config, pointer, &what);
                }
                if changed {
                    tx.execute(
                        "UPDATE connections SET config = ?2 WHERE id = ?1",
                        params![id, config.to_string()],
                    )
                    .map_err(fail)?;
                }
            }
        }
        self.preferences(tx).map_err(fail)?;
        Ok(rows)
    }

    fn preferences(&mut self, tx: &Transaction<'_>) -> rusqlite::Result<()> {
        if !has_table(tx, "preferences")? {
            return Ok(());
        }
        let edit = |key: &str, edit: &mut dyn FnMut(&mut Value) -> bool| {
            let text: Option<String> = tx
                .query_row("SELECT value FROM preferences WHERE key = ?1", [key], |r| {
                    r.get(0)
                })
                .optional()?;
            if let Some(mut value) = text.and_then(|t| serde_json::from_str::<Value>(&t).ok())
                && edit(&mut value)
            {
                tx.execute(
                    "UPDATE preferences SET value = ?2 WHERE key = ?1",
                    params![key, value.to_string()],
                )?;
            }
            Ok::<_, rusqlite::Error>(())
        };
        edit("python.interpreter", &mut |v| {
            self.correct(v, "", "the Python chosen for notebooks")
        })?;
        edit("workbench.open_tabs", &mut |v| {
            let tabs = v
                .pointer("/explorer/tabs")
                .and_then(Value::as_array)
                .map_or(0, Vec::len);
            // Not the SQL in them.
            let mut changed = false;
            for i in 0..tabs {
                changed |= self.correct(v, &format!("/explorer/tabs/{i}/path"), "an open tab");
            }
            changed
        })?;
        // Project folder to the remotes in folders the user chose for it.
        edit("git_local_remotes", &mut |v| {
            let Value::Object(old) = &*v else {
                return false;
            };
            let mut new = serde_json::Map::new();
            for (project, remotes) in old {
                let project = self.map.map(project).unwrap_or_else(|| project.clone());
                let list = new
                    .entry(project)
                    .or_insert_with(|| Value::Array(Vec::new()));
                for remote in remotes.as_array().into_iter().flatten() {
                    let remote = match remote.as_str().and_then(|r| self.map.map_url(r)) {
                        Some(to) => Value::String(to),
                        None => remote.clone(),
                    };
                    if let Value::Array(list) = list
                        && !list.contains(&remote)
                    {
                        list.push(remote);
                    }
                }
            }
            let new = Value::Object(new);
            let changed = *v != new;
            *v = new;
            changed
        })
    }

    fn runtime(&mut self, tx: &Transaction<'_>) -> Result<Rows> {
        let fail = |e: rusqlite::Error| RelocateError::about(RUNTIME_DB, e);
        let mut rows = Rows::new();
        if !has_table(tx, "triggers").map_err(fail)? {
            return Ok(rows);
        }
        let triggers: Vec<(String, String, String)> =
            all(tx, "SELECT id, name, definition FROM triggers ORDER BY id").map_err(fail)?;
        for (id, name, text) in triggers {
            let Ok(mut definition) = serde_json::from_str::<Value>(&text) else {
                continue;
            };
            let what = format!("schedule {name}, the folder it watches");
            if self.correct(&mut definition, "/schedule/folder", &what) {
                tx.execute(
                    "UPDATE triggers SET definition = ?2 WHERE id = ?1",
                    params![id, definition.to_string()],
                )
                .map_err(fail)?;
            }
        }
        // Before version 3 nothing started a pipeline by itself.
        if !has_table(tx, "trigger_targets").map_err(fail)? {
            return Ok(rows);
        }
        let targets: Vec<(String, String)> = all(
            tx,
            "SELECT trigger_id, project_path FROM trigger_targets ORDER BY trigger_id",
        )
        .map_err(fail)?;
        for (id, path) in targets {
            if let Some(to) = self.moved(&path, "a schedule's project") {
                tx.execute(
                    "UPDATE trigger_targets SET project_path = ?2 WHERE trigger_id = ?1",
                    params![id, to],
                )
                .map_err(fail)?;
            }
        }
        // The published pipeline itself cannot be changed: it is what was
        // approved.
        let pinned: Vec<(String, String, String, String)> = all(
            tx,
            "SELECT t.id, t.name, s.document, g.project_path FROM triggers t
             JOIN trigger_targets g ON g.trigger_id = t.id
             JOIN pipeline_snapshots s ON s.id = g.snapshot_id
             WHERE t.deleted_at IS NULL ORDER BY t.name, t.id",
        )
        .map_err(fail)?;
        for (id, name, document, project) in pinned {
            let old = match serde_json::from_str::<Value>(&document) {
                Ok(v) => self.names_old(&v),
                Err(_) => self.map.mentions(&document).then_some(String::new()),
            };
            let Some(old) = old else {
                continue;
            };
            let place = if old.is_empty() { project } else { old };
            let paused = hds_scheduler::ledger::pause_by_move(
                tx,
                &id,
                "Turned off because the app's data was moved and the pipeline still names the old \
                 folder. Open the pipeline, correct the path and save the schedule again.",
                Utc::now(),
            )
            .map_err(|e| RelocateError::about(RUNTIME_DB, e))?;
            if paused {
                *rows.entry("scheduler_events".into()).or_default() += 1;
                self.report.paused.push(PausedSchedule {
                    id,
                    name: name.clone(),
                });
            } else {
                // Runs that wait start even when the schedule is off.
                tx.execute(
                    "UPDATE execution_requests SET state = 'cancelled'
                     WHERE trigger_id = ?1 AND state = 'queued'",
                    [&id],
                )
                .map_err(fail)?;
            }
            self.report
                .points(format!("schedule {name}, its pipeline"), place);
        }
        Ok(rows)
    }

    /// The first text in `json` that names the old folder.
    fn names_old(&self, json: &Value) -> Option<String> {
        match json {
            Value::String(s) if self.map.map_url(s).is_some() => Some(s.clone()),
            // SQL is not shown.
            Value::String(s) => self.map.mentions(s).then(String::new),
            Value::Array(list) => list.iter().find_map(|v| self.names_old(v)),
            Value::Object(map) => map.values().find_map(|v| self.names_old(v)),
            _ => None,
        }
    }

    /// A JSON object whose keys are paths.
    fn keys(&mut self, file: &Path, name: &str) -> Result<()> {
        let text = patiently(|| fs::read(file)).map_err(at(file))?;
        let Ok(old) = serde_json::from_slice::<serde_json::Map<String, Value>>(&text) else {
            self.report.notes.push(format!(
                "{name} was damaged before the move and was copied as it is"
            ));
            return Ok(());
        };
        let mut new = serde_json::Map::new();
        let mut moved = Vec::new();
        for (path, value) in &old {
            match self.map.map(path) {
                Some(to) => moved.push((to, value.clone())),
                None => {
                    new.insert(path.clone(), value.clone());
                }
            }
        }
        for (path, value) in moved {
            // What is recorded for the new place already stays.
            new.entry(path).or_insert(value);
        }
        if new != old {
            write_json(file, &new)?;
        }
        Ok(())
    }

    /// The project in the folder `rel` of `tree`.
    fn project(&mut self, tree: &Tree, rel: &Path) -> Result<()> {
        let rel_db = rel.join(PROJECT_DB);
        let staged = tree.stage.join(&rel_db);
        // One that is in its place was corrected before it was put there.
        // Doing it again changes nothing, and finds again what to report.
        if tree.in_place && !staged.is_file() {
            return Ok(());
        }
        let old_db = tree.old.join(&rel_db);
        let new_db = tree.real_new.join(&rel_db);
        let shown = shown_project(tree, rel);
        if let Err(ProjectError::Metadata(MetadataError::NewerSchema { .. })) =
            Project::database_at(&tree.stage.join(rel))
        {
            return Err(newer(&old_db));
        }
        change(&staged, None, |tx| {
            let fail = |e: rusqlite::Error| RelocateError::about(&old_db, e);
            if has_table(tx, "datasets").map_err(fail)? {
                let sets: Vec<(String, String, String)> = all(
                    tx,
                    "SELECT id, name, source_path FROM datasets ORDER BY name, id",
                )
                .map_err(fail)?;
                for (id, name, path) in sets {
                    let what = format!("project {shown}, dataset {name}");
                    if let Some(to) = self.moved(&path, &what) {
                        let n = tx
                            .execute(
                                "UPDATE OR IGNORE datasets SET source_path = ?2 WHERE id = ?1",
                                params![id, to],
                            )
                            .map_err(fail)?;
                        if n == 0 {
                            // Two datasets of one file: this one still
                            // names the old copy of it.
                            self.report.points(what, path);
                        }
                    }
                }
            }
            if has_table(tx, "saved_queries").map_err(fail)? {
                let queries: Vec<(String, String)> =
                    all(tx, "SELECT name, sql FROM saved_queries ORDER BY name").map_err(fail)?;
                for (name, sql) in queries {
                    if self.map.mentions(&sql) {
                        self.report.points(
                            format!("project {shown}, saved query {name}"),
                            below(&tree.new, rel).display().to_string(),
                        );
                    }
                }
            }
            if self.no_key {
                return if signed(tx).map_err(fail)? {
                    Err(RelocateError::Refused(format!(
                        "approval.key is missing from the old folder, and project {shown} has \
                         approvals made with it, which would be lost"
                    )))
                } else {
                    Ok(Rows::new())
                };
            }
            let done = store::rebind_marks(tx, &old_db, &new_db)
                .map_err(|e| RelocateError::about(&old_db, e))?;
            if let Some(why) = done.rules_unreadable {
                self.report.notes.push(format!(
                    "The approvals of the data-quality rules in project {shown} have to be given \
                     again, because its rules cannot be read: {why}"
                ));
            }
            Ok(Rows::new())
        })
    }

    /// Files of projects that name the old folder.
    fn search_files(&mut self, tree: &Tree, meter: &Meter<'_>) -> Result<()> {
        let projects = project_folders(&tree.entries);
        // By project; none for an item that is no project.
        let mut unsearched: BTreeMap<Option<&PathBuf>, Vec<String>> = BTreeMap::new();
        for entry in &tree.entries {
            meter.check()?;
            let project = projects.iter().find(|p| entry.rel.starts_with(p));
            let of_user = matches!(entry.kind, Kind::File { .. })
                && (tree.key != "data" || project.is_some())
                && !is_git_internal(&entry.rel);
            if !of_user {
                continue;
            }
            let mut not_searched = || {
                // The project's database was looked into in another way.
                if !project.is_some_and(|p| is_database(&entry.rel, p)) {
                    let base = project.map_or(Path::new(""), PathBuf::as_path);
                    let name = match entry.rel.strip_prefix(base).unwrap_or(&entry.rel) {
                        // The item is a file itself.
                        rel if rel.as_os_str().is_empty() => below(&tree.new, rel)
                            .file_name()
                            .unwrap_or_default()
                            .to_string_lossy()
                            .into_owned(),
                        rel => rel.display().to_string(),
                    };
                    unsearched.entry(project).or_default().push(name);
                }
            };
            if entry.size() > MAX_SEARCHED {
                not_searched();
                continue;
            }
            let file = below(&tree.stage, &entry.rel);
            let bytes = match patiently(|| fs_guard::open_regular_nofollow(&file))
                .and_then(|f| fs_guard::read_bounded(f, MAX_SEARCHED))
            {
                Ok(Some(b)) => b,
                // Changed since by the user, in a project put in place
                // before.
                _ if tree.in_place => continue,
                // The log of a database, which is in the database now.
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
                Ok(None) => {
                    not_searched();
                    continue;
                }
                Err(e) => return Err(RelocateError::io(&file, e)),
            };
            if bytes.contains(&0) {
                not_searched();
                continue;
            }
            if !self.map.mentions(&String::from_utf8_lossy(&bytes)) {
                continue;
            }
            let what = match project {
                Some(p) => format!(
                    "project {}, file {}",
                    shown_project(tree, p),
                    entry.rel.strip_prefix(p).unwrap_or(&entry.rel).display()
                ),
                None => format!("file {}", below(&tree.new, &entry.rel).display()),
            };
            self.report
                .points(what, below(&tree.new, &entry.rel).display().to_string());
        }
        for (project, names) in unsearched {
            let place = match project {
                Some(p) => format!("Project {}", shown_project(tree, p)),
                None => "Projects folder".into(),
            };
            self.report.notes.push(not_searched_note(&place, &names));
        }
        Ok(())
    }

    /// External tables that read files in the old folder.
    fn warehouses(&mut self, data: &Tree, meter: &Meter<'_>) -> Result<()> {
        let names = data.entries.iter().filter_map(|e| {
            let mut parts = e.rel.iter().map(|p| p.to_str());
            match (parts.next(), parts.next(), parts.next(), parts.next()) {
                (
                    Some(Some("warehouses")),
                    Some(Some(name)),
                    Some(Some("warehouse.duckdb")),
                    None,
                ) if matches!(e.kind, Kind::File { .. })
                    && WarehouseStore::validate_name(name).is_ok() =>
                {
                    Some(name)
                }
                _ => None,
            }
        });
        for name in names {
            meter.check()?;
            // Only the copy is opened, and nothing is written to it.
            let tables = WarehouseStore::new(for_programs(&data.stage).join("warehouses"))
                .open_read_only(name)
                .and_then(|w| w.objects());
            match tables {
                Ok(tables) => {
                    for t in tables {
                        if let Some(place) = t
                            .location
                            .filter(|l| self.map.map(l).is_some() || self.map.mentions(l))
                        {
                            self.report.points(
                                format!("warehouse {name}, external table {}.{}", t.schema, t.name),
                                place,
                            );
                        }
                    }
                }
                // The app may still be able to say more about it.
                Err(e) => {
                    tracing::warn!("a copied warehouse could not be looked into: {e}");
                    self.report.notes.push(format!(
                        "Warehouse {name} was copied but could not be looked into, so it is not \
                         known whether its external tables name the old folder"
                    ));
                    // Until that is known the old folder must stay.
                    let file = data.new.join("warehouses").join(name);
                    self.report.points(
                        format!("warehouse {name}, which could not be looked into"),
                        file.display().to_string(),
                    );
                }
            }
        }
        Ok(())
    }
}

fn shown_project(tree: &Tree, rel: &Path) -> String {
    below(&tree.new, rel)
        .file_stem()
        .unwrap_or_default()
        .to_string_lossy()
        .into_owned()
}

/// Whether `rel` is the database of the project in `project`, or one of the
/// files SQLite keeps beside it.
fn is_database(rel: &Path, project: &Path) -> bool {
    rel.parent() == Some(project)
        && rel
            .file_name()
            .and_then(|n| n.to_str())
            .and_then(|n| n.strip_prefix(PROJECT_DB))
            .is_some_and(|end| ["", "-wal", "-shm", "-journal"].contains(&end))
}

/// That files were not searched for the old folder, with some of their
/// names.
fn not_searched_note(place: &str, names: &[String]) -> String {
    const SHOWN: usize = 3;
    let (files, they) = match names.len() {
        1 => ("1 file was".to_string(), "it is"),
        n => (format!("{n} files were"), "they are"),
    };
    let mut list = names[..names.len().min(SHOWN)].join(", ");
    if names.len() > SHOWN {
        list.push_str(&format!(" and {} more", names.len() - SHOWN));
    }
    format!(
        "{place}: {files} not searched for the old folder, because {they} larger than {} MB or \
         not text: {list}",
        MAX_SEARCHED / 1024 / 1024
    )
}

/// Git's own files, but for its settings.
fn is_git_internal(rel: &Path) -> bool {
    let mut parts = rel.iter().skip_while(|p| *p != ".git").skip(1);
    match (parts.next(), parts.next()) {
        (None, _) => false,
        (Some(p), None) => p != "config",
        _ => true,
    }
}

/// Whether the project database has marks made with the approval key.
fn signed(db: &Connection) -> rusqlite::Result<bool> {
    for (table, column, form) in [
        ("quality_runs", "mark", "v1:%"),
        ("quality_approvals", "sql_sha256", "v3:%"),
    ] {
        let there: bool = db.query_row(
            "SELECT EXISTS (SELECT 1 FROM pragma_table_info(?1) WHERE name = ?2)",
            params![table, column],
            |r| r.get(0),
        )?;
        if there
            && db.query_row(
                &format!("SELECT EXISTS (SELECT 1 FROM {table} WHERE {column} LIKE ?1)"),
                [form],
                |r| r.get(0),
            )?
        {
            return Ok(true);
        }
    }
    Ok(false)
}

/// How many rows a change adds (or removes), by table.
type Rows = BTreeMap<String, i64>;

fn newer(path: &Path) -> RelocateError {
    RelocateError::about(
        path,
        "it was written by a newer version of handuFORGE; update the app to move it",
    )
}

/// Change a copied database in one transaction, look at it, and leave all
/// of it in the one file. A database of a version after `latest` is
/// refused, one of an older version is not migrated here.
fn change(
    path: &Path,
    latest: Option<u32>,
    edit: impl FnOnce(&Transaction<'_>) -> Result<Rows>,
) -> Result<()> {
    let fail = |e: rusqlite::Error| RelocateError::about(path, e);
    let sound = |db: &Connection| {
        migrate::validate(db, &path.display().to_string())
            .map_err(|e| RelocateError::Refused(e.to_string()))
    };
    let mut db = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(fail)?;
    let version = user_version(&db).map_err(fail)?;
    if latest.is_some_and(|l| version > l) {
        return Err(newer(path));
    }
    sound(&db)?;
    let mut expected = row_counts(&db).map_err(fail)?;
    let tx = db.transaction().map_err(fail)?;
    let changes = edit(&tx)?;
    tx.commit().map_err(fail)?;
    for (table, n) in changes {
        *expected.entry(table).or_default() += n;
    }
    sound(&db)?;
    if row_counts(&db).map_err(fail)? != expected || user_version(&db).map_err(fail)? != version {
        return Err(RelocateError::about(
            path,
            "the copy does not hold as much as before",
        ));
    }
    let busy: i64 = db
        .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |r| r.get(0))
        .map_err(fail)?;
    db.close().map_err(|(_, e)| fail(e))?;
    let mut wal = path.as_os_str().to_owned();
    wal.push("-wal");
    if busy != 0 || fs::metadata(&wal).is_ok_and(|m| m.len() > 0) {
        return Err(RelocateError::about(path, "it is in use"));
    }
    Ok(())
}

fn user_version(db: &Connection) -> rusqlite::Result<u32> {
    db.query_row("PRAGMA user_version", [], |r| r.get(0))
}

fn has_table(db: &Connection, name: &str) -> rusqlite::Result<bool> {
    db.query_row(
        "SELECT EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1)",
        [name],
        |r| r.get(0),
    )
}

fn row_counts(db: &Connection) -> rusqlite::Result<Rows> {
    let tables: Vec<(String,)> = all(
        db,
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
    )?;
    tables
        .into_iter()
        .map(|(name,)| {
            let quoted = name.replace('"', "\"\"");
            let n = db.query_row(&format!("SELECT count(*) FROM \"{quoted}\""), [], |r| {
                r.get(0)
            })?;
            Ok((name, n))
        })
        .collect()
}

fn all<T>(db: &Connection, sql: &str) -> rusqlite::Result<Vec<T>>
where
    T: for<'r> TryFrom<&'r rusqlite::Row<'r>, Error = rusqlite::Error>,
{
    db.prepare(sql)?
        .query_map([], |r| T::try_from(r))?
        .collect()
}

/// Whether the audit log's chain holds, if the database is of this version.
fn audit_chain(path: &Path) -> Result<Option<(u64, Option<i64>)>> {
    let fail = |e: rusqlite::Error| RelocateError::about(path, e);
    let version = Connection::open(path)
        .and_then(|db| user_version(&db))
        .map_err(fail)?;
    if version != APP_MIGRATIONS.latest_version() {
        return Ok(None);
    }
    // Nothing to migrate, so this only opens it.
    AppStore::open(path, path.parent().unwrap_or(path))
        .and_then(|(store, _)| store.audit_verify())
        .map(|v| Some((v.entries, v.first_broken_id)))
        .map_err(|e| RelocateError::about(path, e))
}
