//! What a move does, from the outside.

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use chrono::Duration;
use hds_governance::quality::{ProjectQualityRuns, QualityFiles, store};
use hds_kernel::{Notebook, TrustStore};
use hds_metadata::AppStore;
use hds_project::Project;
use hds_runtime::QualityRuns;
use hds_scheduler::Schedule;
use hds_service::Bindings;
use hds_warehouse::WarehouseStore;
use serde_json::{Value, json};

use super::fixture::{NOTEBOOK, clock, file, jobs};
use super::{
    Host, World, at as native, can_test_links, file_url, limits, link, links_allowed, old_name,
    same, slashes, snapshot,
};
use crate::fail;
use crate::files::{remove_file, rename};
use crate::state::{EnvironmentState, ProjectState, UnitResult};
use crate::{Blocked, Phase, RelocateError};

/// Windows has no permissions of this kind: the user's folders there are
/// closed to others by the folder of the user.
#[track_caller]
fn has_mode(path: &Path, mode: u32) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let there = std::fs::metadata(path).expect("meta").permissions().mode();
        assert_eq!(there & 0o777, mode, "{}", path.display());
    }
    #[cfg(windows)]
    let _ = (path, mode);
}

/// Everything arrives and works, also what was only in the write-ahead
/// logs, and the old folder is byte for byte what it was.
#[test]
fn a_whole_install_moves() {
    let w = World::new();
    let old = w.old();
    for db in [
        "app.sqlite",
        "runtime.sqlite",
        "projects/Sales.hdw/metadata.sqlite",
    ] {
        let wal = std::fs::metadata(old.join(format!("{db}-wal"))).expect("wal");
        assert!(wal.len() > 0, "{db} has rows that are only in its log");
    }
    let before = snapshot(&old);
    let plan = w.plan(&Host::none());
    assert_eq!(plan.blocked, None);
    let names: Vec<&str> = plan.projects.iter().map(|p| p.name.as_str()).collect();
    assert_eq!(names, ["Sales.hdw", "Zweites Büro.hdw", "notes.txt"]);
    assert!(plan.data_bytes > 0 && plan.projects[0].bytes > 0);
    same(&before, &snapshot(&old));
    assert!(w.staging().is_empty() && !w.to().data_dir.exists());

    let mut phases = Vec::new();
    let receipt = crate::mover::run(
        plan,
        &Host::none(),
        &AtomicBool::new(false),
        &mut |p| {
            assert!(p.done_bytes <= p.total_bytes);
            if phases.last() != Some(&p.phase) {
                phases.push(p.phase);
            }
        },
        &limits(),
    )
    .expect("move");
    assert_eq!(
        phases,
        [
            Phase::Checking,
            Phase::Copying,
            Phase::Verifying,
            Phase::Updating,
            Phase::Switching,
            Phase::Finishing
        ]
    );
    same(&before, &snapshot(&old));
    assert!(w.staging().is_empty(), "{:?}", w.staging());

    let r = w.resolved();
    assert!(r.pending.is_none());
    let to = r.paths;
    assert_eq!(to, w.to());
    assert_eq!(crate::receipt(&to), Some(receipt.clone()));
    let at = |rel: &str| native(&to.data_dir, rel);
    let project = to.projects_dir.join("Sales.hdw");
    let sales = project.display().to_string();
    let text = std::fs::read_to_string(to.data_dir.join("relocation.json")).expect("receipt");
    assert!(!text.contains("SELECT"), "no SQL in the receipt: {text}");

    // ---- the app's own records ----
    let (app, report) = AppStore::open(&to.app_database(), &to.backups_dir()).expect("app");
    assert!(report.backup_path.is_none(), "nothing to migrate");
    let mut recent: Vec<String> = app
        .recent_projects(10)
        .expect("recent")
        .into_iter()
        .map(|p| p.path)
        .collect();
    recent.sort();
    let outside = native(&w.home, "Documents/Outside.hdw");
    let mut expected = vec![
        sales.clone(),
        to.projects_dir
            .join("Zweites Büro.hdw")
            .display()
            .to_string(),
        outside,
    ];
    expected.sort();
    assert_eq!(recent, expected);
    let connections = app.list_connections().expect("connections");
    assert_eq!(
        connections[0].config,
        json!({
            "file_path": at("files/local.duckdb"),
            "host": "db",
            "tls": { "ca_cert_path": at("certs/ca.pem"), "client_key_path": "/etc/key.pem" },
        })
    );
    let in_logs = native(&old, "logs/kept.duckdb");
    assert_eq!(
        connections[1].config["file_path"],
        json!(in_logs),
        "what was not copied is still used where it is"
    );
    let pref = |key: &str| app.get_pref::<Value>(key).expect("pref").expect("set");
    assert_eq!(
        pref("python.interpreter"),
        json!(at("runtimes/python/abc/bin/python3"))
    );
    assert_eq!(pref("theme"), json!("dark"));
    assert_eq!(
        pref("git_local_remotes"),
        json!({ &sales: [file_url(&at("remotes/sales.git")), "/srv/x.git"] })
    );
    let tabs = pref("workbench.open_tabs");
    assert_eq!(
        tabs["explorer"]["tabs"][0]["path"],
        json!(native(&project, "data/a.csv"))
    );
    let sql = tabs["explorer"]["tabs"][1]["sql"].as_str().expect("sql");
    assert!(sql.contains(&old_name()), "SQL is the user's: {sql}");
    let audit = app.audit_verify().expect("audit");
    assert_eq!(audit.first_broken_id, None);
    let entries = app
        .audit_list(&hds_metadata::AuditFilter {
            category: None,
            text: Some("moved the app".into()),
            before_id: None,
            limit: 10,
        })
        .expect("audit");
    assert_eq!(entries.len(), 1);

    // ---- the project ----
    let p = Project::open(&project).expect("project");
    let mut sources: Vec<(String, String)> = p
        .datasets()
        .expect("datasets")
        .into_iter()
        .map(|d| (d.name, d.source_path))
        .collect();
    sources.sort();
    assert_eq!(sources[0], ("a".into(), native(&project, "data/a.csv")));
    assert_eq!(
        sources[1].1,
        w.home.join("elsewhere.csv").display().to_string()
    );
    let rules = QualityFiles::new(p.root()).rules().expect("rules");
    let approved = store::approved_rules(p.database(), &rules).expect("approved");
    let good = rules.iter().find(|r| r.name == "good").expect("rule");
    assert_eq!(approved.into_iter().collect::<Vec<_>>(), [&*good.id]);
    let runs = ProjectQualityRuns
        .finished_since(p.root(), chrono::Utc::now() - Duration::hours(1), 10)
        .expect("runs");
    assert_eq!(runs.len(), 1, "a run recorded here still counts");
    let trust = TrustStore::new(to.trusted_notebooks_file());
    let notebook = Notebook::parse(NOTEBOOK).expect("notebook");
    assert!(
        trust
            .is_trusted(&project.join("notebooks/n.ipynb"), &notebook)
            .expect("trust")
    );
    assert_eq!(
        Bindings::new(&to).resolve(&project, "etl"),
        Ok("mine".into())
    );

    // ---- files ----
    for (rel, line) in &before {
        let Ok(rel) = rel.strip_prefix("projects/Sales.hdw/data") else {
            continue;
        };
        if rel.extension().is_some() {
            let now = snapshot(&project.join("data"));
            assert_eq!(now.get(rel), Some(line), "time and content are kept");
        }
    }
    has_mode(&to.data_dir, 0o700);
    has_mode(&project, 0o700);
    has_mode(&project.join("run.sh"), 0o755);
    has_mode(&to.approval_key_file(), 0o600);
    has_mode(&to.data_dir.join("relocation.json"), 0o600);
    let stored = project.join(".git/objects/ab/cdef");
    assert!(
        std::fs::metadata(stored)
            .expect("meta")
            .permissions()
            .readonly()
    );
    let d = &to.data_dir;
    if links_allowed() {
        links_lead_to_the_new_place(d, &project);
    } else {
        eprintln!("skipped: links in the data: Windows does not let this user make links");
    }
    assert!(d.join("notes-shm").is_file(), "not SQLite's");
    // Kernels lock a private copy of Python there.
    has_mode(&d.join("runtimes/python/.locks"), 0o700);
    assert!(receipt.notes.is_empty(), "{:?}", receipt.notes);
    let left: Vec<String> = receipt.left_behind.iter().map(|l| slashes(l)).collect();
    for gone in ["logs", "kernels", "hosts", "bin", "python-sdk", "runtime"] {
        assert!(left.contains(&gone.to_string()), "{gone}");
    }
    let no_files: &[&str] = if cfg!(unix) {
        &["a-pipe", "a-socket"]
    } else {
        &[]
    };
    for gone in no_files.iter().chain(&["warehouses/.deleted"]) {
        assert!(left.contains(&gone.to_string()), "{gone}");
        assert!(!d.join(gone).exists(), "{gone}");
    }
    assert!(!d.join(crate::copy::JOURNAL).exists() && !d.join(crate::state::REST).exists());

    // ---- what is the user's to change ----
    let whats: Vec<String> = receipt
        .still_pointing
        .iter()
        .map(|s| slashes(&s.what))
        .collect();
    assert_eq!(
        whats,
        [
            "connection Stays",
            "schedule Schedule pinned, its pipeline",
            "schedule Schedule pinned-off, its pipeline",
            "project Sales, saved query all",
            "project Sales, file notebooks/old path.py",
            "warehouse w, external table main.inside",
        ]
    );
    assert!(receipt.old_folder_needed());
    assert_eq!(receipt.unit, UnitResult::None);
    let house = WarehouseStore::new(to.warehouses_dir())
        .open_read_only("w")
        .expect("warehouse");
    assert_eq!(house.objects().expect("objects").len(), 3);
    drop((app, p, house));

    // ---- schedules ----
    let paused: Vec<&str> = receipt
        .paused_schedules
        .iter()
        .map(|p| p.id.as_str())
        .collect();
    assert_eq!(paused, ["pinned"]);
    let time = clock();
    time.advance(Duration::minutes(5));
    let svc = jobs(&to, &time);
    let mut on: Vec<(String, bool)> = svc
        .triggers()
        .expect("schedules")
        .into_iter()
        .map(|t| (t.trigger.id, t.trigger.enabled))
        .collect();
    on.sort();
    let on: Vec<(&str, bool)> = on.iter().map(|(i, e)| (i.as_str(), *e)).collect();
    assert_eq!(
        on,
        [
            ("files", true),
            ("good", true),
            ("off", false),
            ("pinned", false),
            ("pinned-off", false)
        ]
    );
    for _ in 0..3 {
        let step = svc.step().expect("step");
        assert!(
            step.started.is_empty() && step.detected.is_empty(),
            "{step:?}"
        );
        time.advance(Duration::minutes(1));
    }
    // It does watch the new folder.
    file(&project.join("data/new.csv"), "a\n");
    let mut started = 0;
    for _ in 0..3 {
        started += svc.step().expect("step").started.len();
        time.advance(Duration::minutes(1));
    }
    assert_eq!(started, 1);
    svc.stop(std::time::Duration::from_secs(5));
    let ledger = hds_scheduler::Ledger::open(&to.runtime_database(), &to.backups_dir());
    let ledger = ledger.expect("ledger");
    assert_eq!(
        ledger
            .target("files")
            .expect("target")
            .expect("set")
            .project_path,
        sales
    );
    match ledger
        .trigger("files")
        .expect("trigger")
        .definition
        .schedule
    {
        Schedule::FileArrival { folder, .. } => assert_eq!(folder, native(&project, "data")),
        other => panic!("{other:?}"),
    }

    // The rule of 0.2.1 on Linux: the folder of the new name, if it is there.
    if cfg!(target_os = "linux") {
        assert!(w.home.join(".local/share/handuforge/app.sqlite").is_file());
    }
    same(&before, &snapshot(&old));
}

/// The links of the fixture.
fn links_lead_to_the_new_place(d: &Path, project: &Path) {
    let link = |p: &Path| std::fs::read_link(p).expect("link");
    assert_eq!(
        link(&d.join("link-inside")),
        Path::new("files/local.duckdb")
    );
    assert_eq!(
        std::fs::read_to_string(d.join("link-inside")).expect("inside"),
        "a file"
    );
    assert_eq!(link(&d.join("link-to-old")), d.join("files"));
    assert!(d.join("link-to-old/local.duckdb").is_file());
    assert_eq!(
        std::fs::read_to_string(d.join("link-out")).expect("outside"),
        "a\n1\n"
    );
    assert_eq!(link(&d.join("link-dangling")), Path::new("nowhere"));
    assert_eq!(
        link(&project.join("link-to-data")),
        d.join("files/local.duckdb")
    );
}

/// Another window that started at the same time waits, and then finds the
/// new folder.
#[test]
fn two_windows_at_once() {
    let w = Arc::new(World::new());
    let other = Arc::clone(&w);
    let _hook = fail::on(move |place| {
        if place == "copy-done" {
            let out = other.child("move").output().expect("run");
            let said = String::from_utf8_lossy(&out.stdout).into_owned();
            assert!(
                said.contains("another handuFORGE window is moving"),
                "{said}"
            );
            let err = crate::use_old_folder(&other.resolved(), &Host::none());
            assert!(matches!(
                err,
                Err(RelocateError::Blocked(Blocked::BeingMoved))
            ));
        }
        Ok(())
    });
    let plan = w.plan(&Host::none());
    let first = w.run().expect("move");
    // One that made its plan before asks to move again.
    let again = crate::mover::run(
        plan,
        &Host::none(),
        &AtomicBool::new(false),
        &mut |_| {},
        &limits(),
    );
    assert_eq!(again.expect("the same receipt").id, first.id);
    assert!(w.resolved().pending.is_none());
}

/// A window that stays with the old folder for a session.
#[test]
fn not_now() {
    let w = World::new();
    let first = crate::use_old_folder(&w.resolved(), &Host::none()).expect("use");
    let second = crate::use_old_folder(&w.resolved(), &Host::none()).expect("together");
    assert!(first.is_some() && second.is_some());
    assert_eq!(
        w.plan(&Host::none()).blocked,
        Some(Blocked::AppOpen { pid: None })
    );
    assert!(matches!(
        w.run(),
        Err(RelocateError::Blocked(Blocked::AppOpen { pid: None }))
    ));
    drop((first, second));
    w.run().expect("move");
    assert!(
        crate::use_old_folder(&w.resolved(), &Host::none())
            .expect("nothing to do")
            .is_none()
    );
}

/// `HDS_DATA_DIR` is where the user wants the data.
#[test]
fn chosen_folders_are_never_moved() {
    let w = World::new();
    let mut r = w.resolved();
    r.is_override = true;
    let none = AtomicBool::new(false);
    assert!(
        crate::plan(&r, &Host::none(), &none)
            .expect("plan")
            .is_none()
    );
    r = w.resolved();
    assert!(
        crate::plan(&r, &Host::none(), &none)
            .expect("plan")
            .is_some()
    );
    r.pending = None;
    assert!(
        crate::plan(&r, &Host::none(), &none)
            .expect("plan")
            .is_none()
    );
}

/// Names that are taken, and a folder that is in the way.
#[test]
fn nothing_is_overwritten() {
    let w = World::new();
    let to = w.to();
    file(&to.projects_dir.join("sales.hdw/mine"), "mine");
    file(&to.projects_dir.join("Sales (2).hdw"), "mine too");
    file(&to.data_dir.join("something/else"), "not of the app");
    // Where names that differ only in case are one name, both are taken.
    let expected = match to.projects_dir.join("Sales.hdw").exists() {
        true => "Sales (3).hdw",
        false => "Sales.hdw",
    };
    let before = (snapshot(&to.projects_dir), snapshot(&w.old()));
    let receipt = w.run().expect("move");
    let after = snapshot(&to.projects_dir);
    for (path, line) in before.0.iter().filter(|(p, _)| !p.as_os_str().is_empty()) {
        assert_eq!(after.get(path), Some(line), "{path:?}");
    }
    let sales = &receipt.projects[0];
    assert_eq!(sales.to, to.projects_dir.join(expected));
    let p = Project::open(&sales.to).expect("project");
    let rules = QualityFiles::new(p.root()).rules().expect("rules");
    assert_eq!(
        store::approved_rules(p.database(), &rules)
            .expect("approved")
            .len(),
        1
    );
    let path = sales.to.display().to_string();
    let (app, _) = AppStore::open(&to.app_database(), &to.backups_dir()).expect("app");
    let recent = app.recent_projects(10).expect("recent");
    assert!(recent.iter().any(|r| r.path == path));
    let [aside] = &receipt.set_aside[..] else {
        panic!("{:?}", receipt.set_aside);
    };
    assert_eq!(
        std::fs::read_to_string(aside.join("something/else")).expect("aside"),
        "not of the app"
    );
    same(&before.1, &snapshot(&w.old()));
}

/// Too little space for the projects: they stay, and are used, where they
/// are.
#[test]
fn projects_stay_when_there_is_no_space() {
    let w = World::new();
    let old = w.old();
    let before = snapshot(&old);
    let mut few = limits();
    // The data with its reserve fits; the projects with theirs do not.
    few.free = |_| Ok(400 * 1024 * 1024);
    let plan = w.plan_with(&Host::none(), &few);
    assert_eq!(plan.blocked, None);
    assert!(
        plan.projects
            .iter()
            .all(|p| p.state == ProjectState::Kept && p.from == p.to)
    );
    let receipt = w.run_with(&Host::none(), &few).expect("move");
    assert!(
        receipt
            .projects
            .iter()
            .all(|p| p.state == ProjectState::Kept)
    );
    assert!(receipt.old_folder_needed());
    assert!(
        receipt
            .notes
            .iter()
            .any(|n| n.contains("still in the old folder"))
    );
    same(&before, &snapshot(&old));
    assert!(!w.to().projects_dir.exists());
    let to = w.to();
    let (app, _) = AppStore::open(&to.app_database(), &to.backups_dir()).expect("app");
    let recent = app.recent_projects(10).expect("recent");
    let sales = old.join("projects/Sales.hdw");
    assert!(recent.iter().any(|r| Path::new(&r.path) == sales));
    let trust = TrustStore::new(to.trusted_notebooks_file());
    let notebook = Notebook::parse(NOTEBOOK).expect("notebook");
    assert!(
        trust
            .is_trusted(&sales.join("notebooks/n.ipynb"), &notebook)
            .expect("trust")
    );
    assert!(receipt.paused_schedules.is_empty(), "their paths are right");

    let w = World::new();
    few.free = |_| Ok(1024 * 1024);
    let before = snapshot(&w.old());
    let plan = w.plan_with(&Host::none(), &few);
    assert!(matches!(
        plan.blocked,
        Some(Blocked::NoSpace {
            free: 1_048_576,
            ..
        })
    ));
    let err = w.run_with(&Host::none(), &few).expect_err("no space");
    assert!(matches!(
        err,
        RelocateError::Blocked(Blocked::NoSpace { .. })
    ));
    assert!(w.staging().is_empty() && crate::status(&w.to()).failures == 0);
    same(&before, &snapshot(&w.old()));
}

/// Folders that are links: the old one itself, its projects, one of them,
/// the warehouses.
#[test]
fn folders_that_are_links() {
    if !can_test_links("folders that are links") {
        return;
    }
    let w = World::new();
    let (old, disk) = (w.old(), w.home.join("disk"));
    std::fs::create_dir(&disk).expect("disk");
    let away = |name: &str| {
        let to = disk.join(Path::new(name).file_name().expect("name"));
        rename(&old.join(name), &to).expect("away");
        link(&to, old.join(name));
    };
    away("warehouses");
    away("projects/Zweites Büro.hdw");
    rename(&old, &disk.join("the data")).expect("away");
    link(disk.join("the data"), &old);
    let before = (snapshot(&old), snapshot(&disk));
    let receipt = w.run().expect("move");
    same(&before.0, &snapshot(&old));
    same(&before.1, &snapshot(&disk));
    let to = w.to();
    assert!(
        !std::fs::symlink_metadata(&to.data_dir)
            .expect("meta")
            .is_symlink()
    );
    assert_eq!(
        std::fs::read_link(to.warehouses_dir()).expect("link"),
        disk.join("warehouses")
    );
    assert!(receipt.linked.contains(&"warehouses".to_string()));
    let linked = &receipt.projects[1];
    assert_eq!(linked.state, ProjectState::Linked);
    Project::open(&linked.to).expect("opens at its new name");
    // Recorded under both names of the old folder.
    let (app, _) = AppStore::open(&to.app_database(), &to.backups_dir()).expect("app");
    let recent = app.recent_projects(10).expect("recent");
    assert!(
        recent
            .iter()
            .all(|r| !r.path.contains(&old_name()) && !r.path.contains("the data"))
    );
    let sales = to.projects_dir.join("Sales.hdw");
    let p = Project::open(&sales).expect("project");
    let rules = QualityFiles::new(p.root()).rules().expect("rules");
    // They were given while the folder had its first name.
    let approved = store::approved_rules(p.database(), &rules).expect("approved");
    assert!(approved.is_empty());

    // The projects folder as a whole.
    let w = World::new();
    let (old, disk) = (w.old(), w.home.join("disk"));
    std::fs::create_dir(&disk).expect("disk");
    rename(&old.join("projects"), &disk.join("projects")).expect("away");
    link(disk.join("projects"), old.join("projects"));
    let before = snapshot(&disk);
    let receipt = w.run().expect("move");
    same(&before, &snapshot(&disk));
    assert_eq!(receipt.projects.len(), 2);
    assert!(
        receipt
            .projects
            .iter()
            .all(|p| p.state == ProjectState::Linked)
    );
    let sales = w.to().data_dir.join("projects/Sales.hdw");
    assert_eq!(receipt.projects[0].to, sales);
    assert!(sales.is_dir() && !w.to().projects_dir.exists());
}

/// The next free number, as the plan said.
#[test]
fn a_taken_name() {
    let w = World::new();
    let projects = w.to().projects_dir;
    file(&projects.join("Sales.hdw/mine"), "mine");
    file(&projects.join("Sales (2).hdw"), "mine too");
    let sales = projects.join("Sales (3).hdw");
    assert_eq!(w.plan(&Host::none()).projects[0].to, sales);
    assert_eq!(w.run().expect("move").projects[0].to, sales);
    assert!(sales.join("project.json").is_file());
    assert_eq!(
        std::fs::read_dir(projects.join("Sales.hdw"))
            .expect("mine")
            .count(),
        1
    );
}

/// A database that is a link would be changed through it.
#[test]
fn a_database_that_is_a_link_is_refused() {
    if !can_test_links("a database that is a link") {
        return;
    }
    let w = World::new();
    let old = w.old();
    rename(&old.join("runtime.sqlite"), &w.home.join("r.sqlite")).expect("away");
    link(w.home.join("r.sqlite"), old.join("runtime.sqlite"));
    let before = snapshot(&w.home.join("r.sqlite"));
    assert!(matches!(w.run(), Err(RelocateError::Refused(_))));
    same(&before, &snapshot(&w.home.join("r.sqlite")));
    assert!(w.staging().is_empty());
}

/// SQLite follows the files beside a database too, and would write into the
/// user's own file through them.
#[test]
fn a_log_that_is_a_link_is_refused() {
    if !can_test_links("a log that is a link") {
        return;
    }
    for (db, end) in [
        ("app.sqlite", "-wal"),
        ("runtime.sqlite", "-journal"),
        ("projects/Sales.hdw/metadata.sqlite", "-wal"),
        ("projects/Sales.hdw/metadata.sqlite", "-shm"),
    ] {
        let w = World::new();
        let log = w.old().join(format!("{db}{end}"));
        let mine = w.home.join("mine");
        std::fs::write(&mine, "the user's own file").expect("mine");
        if log.exists() {
            remove_file(&log).expect("away");
        }
        link(&mine, &log);
        let result = w.run();
        assert_eq!(
            std::fs::read_to_string(&mine).expect("mine"),
            "the user's own file",
            "{db}{end}"
        );
        assert!(
            matches!(&result, Err(RelocateError::Refused(why)) if why.contains(end)),
            "{db}{end}: {result:?}"
        );
        assert!(w.staging().is_empty(), "{db}{end}");
    }
}

/// What a warehouse needs is not known when it cannot be looked into: the
/// old folder must not be called unneeded then.
#[test]
fn a_warehouse_that_cannot_be_looked_into() {
    let w = World::new();
    std::fs::write(
        w.old().join("warehouses/w/warehouse.duckdb"),
        "no database at all",
    )
    .expect("damage");
    let receipt = w.run().expect("move");
    assert!(
        receipt
            .still_pointing
            .iter()
            .any(|s| s.what.starts_with("warehouse w, ")),
        "{:?}",
        receipt.still_pointing
    );
}

/// A run that waits in the queue starts even when its schedule is off, and
/// would work on the old folder.
#[test]
fn a_waiting_run_of_a_schedule_that_is_off() {
    let w = World::new();
    let db = rusqlite::Connection::open(w.old().join("runtime.sqlite")).expect("open");
    for (n, id) in [(9001, "pinned-off"), (9002, "off")] {
        db.execute(
            "INSERT INTO occurrences (id, trigger_id, occurrence_key, scheduled_for, detected_at, decision, reason)
             VALUES (?1, ?2, 'by hand', '2026-03-02', '2026-03-02', 'run', 'by hand')",
            rusqlite::params![n, id],
        )
        .expect("occurrence");
        db.execute(
            "INSERT INTO execution_requests (occurrence_id, trigger_id, created_at) VALUES (?1, ?2, '2026-03-02')",
            rusqlite::params![n, id],
        )
        .expect("request");
    }
    drop(db);
    let receipt = w.run().expect("move");
    assert_eq!(receipt.paused_schedules.len(), 1);
    let db = rusqlite::Connection::open(w.to().runtime_database()).expect("open");
    let state = |id: &str| -> String {
        db.query_row(
            "SELECT state FROM execution_requests WHERE trigger_id = ?1",
            [id],
            |r| r.get(0),
        )
        .expect("request")
    };
    assert_eq!(state("pinned-off"), "cancelled");
    assert_eq!(state("off"), "queued", "it does not name the old folder");
}

/// The folder for new projects was chosen inside the new data folder, which
/// is put in place as a whole.
#[test]
fn a_projects_folder_inside_the_new_one() {
    let w = World::new();
    let r = w.resolved();
    let mut to = r.target;
    to.projects_dir = to.data_dir.join("mine");
    std::fs::create_dir_all(&to.projects_dir).expect("chosen");
    let host = Host::none();
    let none = AtomicBool::new(false);
    let plan = crate::mover::plan(r.pending.expect("data"), to, &host, &none, &limits());
    let receipt =
        crate::mover::run(plan.expect("plan"), &host, &none, &mut |_| {}, &limits()).expect("move");
    assert!(
        receipt
            .projects
            .iter()
            .all(|p| p.state == ProjectState::Kept)
    );
    assert!(receipt.old_folder_needed());
}

/// Windows renames no folder while a file in it is open, not even one that
/// this process has open. Only Linux tells which files those are; on
/// Windows every other test would fail.
#[cfg(target_os = "linux")]
#[test]
fn no_file_is_open_when_folders_are_renamed() {
    let w = World::new();
    let home = w.home.clone();
    let seen = Arc::new(std::sync::atomic::AtomicU32::new(0));
    let count = Arc::clone(&seen);
    let _hook = fail::on(move |place| {
        if place == "before-switch" {
            count.fetch_add(1, Ordering::Relaxed);
            let open: Vec<_> = std::fs::read_dir("/proc/self/fd")
                .expect("files")
                .flatten()
                .filter_map(|e| std::fs::read_link(e.path()).ok())
                .filter(|p| p.starts_with(&home))
                .filter(|p| p.display().to_string().contains(crate::copy::STAGING))
                .collect();
            assert!(open.is_empty(), "{open:?}");
        }
        Ok(())
    });
    w.run().expect("move");
    assert_eq!(seen.load(Ordering::Relaxed), 1);
}

/// The first alphas had no approval key; later data without its key would
/// lose every approval.
#[test]
fn a_missing_approval_key() {
    let w = World::new();
    remove_file(&w.old().join("approval.key")).expect("remove");
    let err = w.run().expect_err("approvals would be lost").to_string();
    assert!(err.contains("approval.key"), "{err}");
    assert!(w.resolved().pending.is_some());

    let w = World::new();
    remove_file(&w.old().join("approval.key")).expect("remove");
    let db = rusqlite::Connection::open(w.old().join("projects/Sales.hdw/metadata.sqlite"));
    db.expect("open")
        .execute_batch("DELETE FROM quality_approvals; UPDATE quality_runs SET mark = '';")
        .expect("as an old one");
    w.run().expect("move");
    assert!(!w.to().approval_key_file().exists(), "none is made up");

    let w = World::new();
    std::fs::write(w.old().join("approval.key"), "short").expect("damage");
    assert!(w.run().is_err());
}

/// Cancelling at any time before the switch leaves the old folder in use,
/// and the next attempt keeps what was copied.
#[test]
fn cancelled() {
    for place in ["copied", "verified", "updated"] {
        let w = World::new();
        let before = snapshot(&w.old());
        let cancel = Arc::new(AtomicBool::new(false));
        let set = Arc::clone(&cancel);
        let hook = fail::on(move |p| {
            if p == place {
                set.store(true, Ordering::Relaxed);
            }
            Ok(())
        });
        let host = Host::none();
        let result = crate::mover::run(w.plan(&host), &host, &cancel, &mut |_| {}, &limits());
        assert!(matches!(result, Err(RelocateError::Cancelled)), "{place}");
        drop(hook);
        same(&before, &snapshot(&w.old()));
        assert_eq!(crate::status(&w.to()).failures, 0);
        assert!(w.resolved().pending.is_some() && !w.to().data_dir.exists());

        let id = w.staging()[0].clone();
        if place == "copied" {
            // The files of that attempt are not read again.
            crate::start_over(&w.resolved()).expect("start over");
            assert!(w.staging().is_empty());
            same(&before, &snapshot(&w.old()));
        }
        let receipt = w.run().expect("move");
        let same_attempt = id.to_string_lossy().ends_with(&receipt.id);
        assert_eq!(same_attempt, place != "copied");
    }
}

/// The notice, once seen.
#[test]
fn the_notice_is_seen_once() {
    let w = World::new();
    assert!(!w.run().expect("move").seen);
    crate::acknowledge(&w.to()).expect("seen");
    assert!(crate::receipt(&w.to()).expect("receipt").seen);
    assert!(
        crate::finish(&w.to(), &Host::none())
            .expect("finish")
            .is_none()
    );
    assert!(
        crate::receipt(&w.to())
            .expect("receipt")
            .environments
            .iter()
            .all(|e| e.state != EnvironmentState::Unchecked)
    );
}

/// Data of a version before schedules had pipelines, or of a newer one.
#[test]
fn other_versions() {
    let w = World::empty();
    let old = w.old();
    file(&old.join("projects/readme.txt"), "hello");
    let db = rusqlite::Connection::open(old.join("app.sqlite")).expect("open");
    db.execute_batch(
        "CREATE TABLE recent_projects (path TEXT PRIMARY KEY, name TEXT, last_opened_at TEXT);
         PRAGMA user_version = 1;",
    )
    .expect("old schema");
    db.execute(
        "INSERT INTO recent_projects VALUES (?1, 'x', '2026-01-01')",
        [native(&old, "projects/x.hdw")],
    )
    .expect("row");
    drop(db);
    // The old one was a real version 1, so the audit entry has to wait
    // until the app migrated it; nothing here does.
    let copy = |w: &World| {
        let db = rusqlite::Connection::open(w.to().app_database()).expect("open");
        db.query_row("SELECT path FROM recent_projects", [], |r| {
            r.get::<_, String>(0)
        })
        .expect("row")
    };
    w.run().expect("move");
    assert_eq!(
        copy(&w),
        w.to().projects_dir.join("x.hdw").display().to_string()
    );

    for (db, what) in [
        ("app.sqlite", "app"),
        ("runtime.sqlite", "runtime"),
        ("projects/Sales.hdw/metadata.sqlite", "project"),
    ] {
        let w = World::new();
        rusqlite::Connection::open(w.old().join(db))
            .and_then(|c| c.execute_batch("PRAGMA user_version = 9999"))
            .expect("newer");
        let err = w.run().expect_err(what).to_string();
        assert!(err.contains("newer version"), "{what}: {err}");
        assert!(w.resolved().pending.is_some());
    }
}

/// Files that are too large, or no text, are not searched for the old
/// folder, and the receipt says which.
#[test]
fn files_that_are_not_searched_are_named() {
    let w = World::new();
    let project = w.old().join("projects/Sales.hdw");
    let large = std::fs::File::create(project.join("data/large.csv")).expect("large");
    large.set_len(4 * 1024 * 1024 + 1).expect("size");
    for name in ["1.png", "2.png", "3.png"] {
        std::fs::write(project.join("assets").join(name), b"\x89PNG\0").expect("binary");
    }
    std::fs::write(project.join(".git/index"), b"DIRC\0").expect("Git's own");
    std::fs::write(w.old().join("projects/scan.pdf"), b"%PDF\0").expect("binary");
    let receipt = w.run().expect("move");
    let notes: Vec<String> = receipt.notes.iter().map(|n| slashes(n)).collect();
    assert_eq!(
        notes,
        [
            "Project Sales: 4 files were not searched for the old folder, because they are larger \
             than 4 MB or not text: assets/1.png, assets/2.png, assets/3.png and 1 more",
            "Projects folder: 1 file was not searched for the old folder, because it is larger \
             than 4 MB or not text: scan.pdf",
        ]
    );
}

/// A folder of copies that is a link stays where it is, and nothing is made
/// in it.
#[test]
fn a_linked_folder_of_python_copies_is_left_alone() {
    if !can_test_links("a linked folder of Python copies") {
        return;
    }
    let w = World::new();
    let elsewhere = w.home.join("elsewhere");
    rename(&w.old().join("runtimes"), &elsewhere).expect("away");
    link(&elsewhere, w.old().join("runtimes"));
    let before = snapshot(&elsewhere);
    w.run().expect("move");
    same(&before, &snapshot(&elsewhere));
}

/// Deeper than the 260 characters that Windows had once.
#[test]
fn long_paths() {
    let w = World::new();
    let deep = Path::new("data")
        .join("a folder with a long name ".repeat(3).trim())
        .join("and another one below it ".repeat(4).trim())
        .join("and one more, to be sure ".repeat(4).trim())
        .join("numbers.csv");
    let name = w.old().join("projects/Sales.hdw").join(&deep);
    assert!(name.as_os_str().len() > 300);
    file(&name, "n\n1\n");
    let before = snapshot(&w.old());
    let receipt = w.run().expect("move");
    same(&before, &snapshot(&w.old()));
    let text = std::fs::read_to_string(receipt.projects[0].to.join(&deep));
    assert_eq!(text.expect("read"), "n\n1\n");
}
