//! The data of an earlier version, written by the app's own stores.

use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use chrono::{TimeZone, Utc};
use hds_core::AppPaths;
use hds_governance::quality::{Check, Outcome, QualityFiles, Rule, RuleRun, Status, store};
use hds_kernel::{Notebook, TrustStore};
use hds_metadata::{AppStore, AuditEvent, StoredConnection};
use hds_project::Project;
use hds_runtime::{
    Activity, ActivityContext, ActivityHost, ActivityKind, JobHost, JobService, Pipeline, RunStore,
    Sleeper,
};
use hds_scheduler::{Ledger, ManualClock, Schedule, TargetRow, TriggerDefinition};
use hds_service::Bindings;
use hds_warehouse::{ExternalRequest, FileFormat, WarehouseStore};
use serde_json::json;

use super::{KEY, at as native, file_url, link, links_allowed};

pub(super) const NOTEBOOK: &str = r##"{"cells":[{"cell_type":"code","source":["print(1)"],"metadata":{},"outputs":[],"execution_count":null}],"metadata":{},"nbformat":4,"nbformat_minor":5}"##;

pub(super) fn file(path: &Path, text: &str) {
    std::fs::create_dir_all(path.parent().expect("parent")).expect("dir");
    std::fs::write(path, text).expect("write");
}

struct Host;

impl ActivityHost for Host {
    fn run(&self, _: &Activity, _: &ActivityContext) -> Result<serde_json::Value, String> {
        Ok(json!({}))
    }
}

struct Jobs;

impl JobHost for Jobs {
    fn host_for(&self, _: i64, _: &TargetRow) -> Arc<dyn ActivityHost> {
        Arc::new(Host)
    }

    fn finished(&self, _: i64) {}
}

struct NoSleep;

impl Sleeper for NoSleep {
    fn sleep(&self, _: Duration, _: &hds_runtime::CancelToken) -> bool {
        true
    }
}

pub(super) fn clock() -> ManualClock {
    ManualClock::new(Utc.with_ymd_and_hms(2026, 3, 2, 8, 0, 0).unwrap())
}

/// The schedules of the data in `paths`.
pub(super) fn jobs(paths: &AppPaths, clock: &ManualClock) -> Arc<JobService> {
    let (db, backups) = (paths.runtime_database(), paths.backups_dir());
    let runs = RunStore::open(&db, &backups, Arc::new(clock.clone())).expect("runs");
    Arc::new(JobService::new(
        Ledger::open(&db, &backups).expect("ledger"),
        Arc::new(runs),
        Arc::new(clock.clone()),
        "app:1",
        Arc::new(Jobs),
        Arc::new(NoSleep),
        1,
    ))
}

fn pipeline(id: &str, sql: String) -> Pipeline {
    let mut p = Pipeline::new(id, format!("Pipeline {id}"));
    p.activities = vec![Activity::new(
        "load",
        ActivityKind::Sql {
            connection_id: String::new(),
            database: String::new(),
            sql,
        },
    )];
    p
}

/// Permissions of a file or folder. Windows has none of this kind.
fn set_mode(path: &Path, mode: u32) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).expect("mode");
    }
    #[cfg(windows)]
    let _ = (path, mode);
}

/// Links as they can be in the data and in a project.
fn links(home: &Path, root: &Path, project: &Path) {
    let up = root.strip_prefix(home).expect("below").components().count();
    link("files/local.duckdb", root.join("link-inside"));
    link(native(root, "files"), root.join("link-to-old"));
    let out = format!("{}elsewhere.csv", "../".repeat(up));
    link(out, root.join("link-out"));
    link("nowhere", root.join("link-dangling"));
    link("../../files/local.duckdb", project.join("link-to-data"));
}

/// What holds no data and is not on Windows.
#[cfg(unix)]
fn pipe_and_socket(root: &Path) {
    let made = std::process::Command::new("mkfifo")
        .arg(root.join("a-pipe"))
        .status()
        .expect("mkfifo");
    assert!(made.success());
    let socket = std::os::unix::net::UnixListener::bind(root.join("a-socket"));
    socket.expect("socket");
}

/// Does not return: the process ends as if killed, with every store open.
pub(super) fn write(home: &Path, old: &AppPaths) -> ! {
    let root = &old.data_dir;
    let at = |rel: &str| native(root, rel);
    std::fs::create_dir_all(root).expect("old");
    set_mode(root, 0o700);

    std::fs::write(old.approval_key_file(), KEY).expect("key");
    set_mode(&old.approval_key_file(), 0o600);
    store::set_approval_key(KEY);

    // ---- a project ----
    std::fs::create_dir_all(&old.projects_dir).expect("projects");
    let sales = Project::create(&old.projects_dir.join("Sales"), "Sales").expect("project");
    let project = sales.root().to_path_buf();
    file(&project.join("data/a.csv"), "a,b\n1,2\n");
    file(&project.join("data/b.csv"), "a,b\n3,4\n");
    file(&project.join("notebooks/n.ipynb"), NOTEBOOK);
    file(
        &project.join("notebooks/old path.py"),
        &format!("open('{}')\n", at("projects/Sales.hdw/data/a.csv")),
    );
    file(&project.join(".git/config"), "[core]\n");
    file(
        &project.join(".git/logs/HEAD"),
        &format!("clone: from {}\n", at("projects/Sales.hdw")),
    );
    file(&project.join("run.sh"), "#!/bin/sh\n");
    set_mode(&project.join("run.sh"), 0o755);
    // Git marks what it stores read-only.
    let stored = project.join(".git/objects/ab/cdef");
    file(&stored, "stored");
    let mut read_only = std::fs::metadata(&stored).expect("meta").permissions();
    read_only.set_readonly(true);
    std::fs::set_permissions(&stored, read_only).expect("read-only");
    let time = SystemTime::UNIX_EPOCH + Duration::new(1_700_000_000, 123_456_789);
    std::fs::File::options()
        .write(true)
        .open(project.join("data/a.csv"))
        .and_then(|f| f.set_modified(time))
        .expect("time");
    sales
        .add_dataset("a", &at("projects/Sales.hdw/data/a.csv"), "csv")
        .expect("dataset");
    sales
        .add_dataset("outside", &native(home, "elsewhere.csv"), "csv")
        .expect("dataset");
    sales
        .save_query(
            "all",
            &format!("SELECT * FROM '{}'", at("projects/Sales.hdw/data/*.csv")),
            "local",
        )
        .expect("query");
    let rules = QualityFiles::new(&project);
    let rule = |name: &str, sql: &str| {
        rules
            .save_rule(
                &Rule::new(
                    "warehouse:w/main/t",
                    name,
                    Check::CustomSql { sql: sql.into() },
                ),
                hds_file_engine::sql_refs::SqlDialect::Duckdb,
                Utc::now(),
            )
            .expect("rule")
    };
    let (good, forged) = (rule("good", "SELECT 1"), rule("forged", "SELECT 2"));
    for r in [&good, &forged] {
        store::approve(sales.database(), r, Utc::now()).expect("approve");
    }
    sales
        .database()
        .execute(
            "UPDATE quality_approvals SET sql_sha256 = 'v3:' || lower(hex(randomblob(32)))
             WHERE rule_id = ?1",
            [&forged.id],
        )
        .expect("forge");
    let now = Utc::now().to_rfc3339();
    let outcome = Outcome {
        status: Status::Failed,
        checked: Some(1),
        failed: Some(1),
        observed: String::new(),
        message: String::new(),
        duration_ms: 1,
        sample: None,
    };
    let run = RuleRun {
        rule: good,
        at: now.clone(),
        outcome,
    };
    store::record_run(sales.database(), &now, &now, "app", &[run]).expect("run");
    let second = Project::create(&old.projects_dir.join("Zweites Büro"), "Büro").expect("project");
    let outside =
        Project::create(Path::new(&native(home, "Documents/Outside")), "Outside").expect("project");

    // ---- the app ----
    let (mut app, _) = AppStore::open(&old.app_database(), &old.backups_dir()).expect("app");
    app.audit(&AuditEvent::new("settings", "test", "t"))
        .expect("audit");
    for (path, name) in [
        (sales.root(), "Sales"),
        (second.root(), "Büro"),
        (outside.root(), "Outside"),
    ] {
        app.touch_recent_project(&path.display().to_string(), name)
            .expect("recent");
    }
    let mut config = json!({
        "file_path": at("files/local.duckdb"),
        "host": "db",
        "tls": { "ca_cert_path": at("certs/ca.pem"), "client_key_path": "/etc/key.pem" },
    });
    app.save_connection(&StoredConnection::new("Moves", "duckdb", config.clone()))
        .expect("connection");
    config["file_path"] = json!(at("logs/kept.duckdb"));
    app.save_connection(&StoredConnection::new("Stays", "duckdb", config))
        .expect("connection");
    app.set_pref("python.interpreter", &at("runtimes/python/abc/bin/python3"))
        .expect("pref");
    app.set_pref("theme", &"dark").expect("pref");
    app.set_pref(
        "git_local_remotes",
        &json!({ at("projects/Sales.hdw"): [file_url(&at("remotes/sales.git")), "/srv/x.git"] }),
    )
    .expect("pref");
    app.set_pref(
        "workbench.open_tabs",
        &json!({ "explorer": { "tabs": [
            { "path": at("projects/Sales.hdw/data/a.csv") },
            { "sql": format!("SELECT * FROM '{}'", at("projects/x")) },
        ] } }),
    )
    .expect("pref");
    file(&root.join("files/local.duckdb"), "a file");
    file(&root.join("certs/ca.pem"), "a certificate");
    file(&root.join("remotes/sales.git/HEAD"), "ref");
    file(&root.join("logs/kept.duckdb"), "in the logs");
    file(&root.join("runtimes/python/abc/bin/python3"), "a program");
    let notebook = Notebook::parse(NOTEBOOK).expect("notebook");
    TrustStore::new(old.trusted_notebooks_file())
        .trust(&project.join("notebooks/n.ipynb"), &notebook)
        .expect("trust");
    std::fs::create_dir_all(old.python_envs_dir()).expect("envs");
    Bindings::new(old)
        .bind(&project, "etl", Some("mine"))
        .expect("bind");

    // ---- a warehouse ----
    let house = WarehouseStore::new(old.warehouses_dir())
        .create("w")
        .expect("warehouse");
    house
        .create_table_as("main", "t", "SELECT 42 AS n")
        .expect("table");
    let external = |name: &str, location: String| {
        house
            .register_external(&ExternalRequest {
                schema: "main".into(),
                name: name.into(),
                location,
                format: FileFormat::Csv,
                hive_partitioning: false,
            })
            .expect("external");
    };
    external("inside", at("projects/Sales.hdw/data/a.csv"));
    file(&home.join("elsewhere.csv"), "a\n1\n");
    external("outside", native(home, "elsewhere.csv"));

    // ---- schedules ----
    let jobs = jobs(old, &clock());
    let save = |id: &str, schedule: Schedule, enabled: bool, sql: String| {
        jobs.save_trigger(
            id,
            &format!("Schedule {id}"),
            &TriggerDefinition::new(schedule),
            enabled,
            &pipeline(id, sql),
            &at("projects/Sales.hdw"),
            1,
        )
        .expect("schedule");
    };
    let hourly = Schedule::Interval {
        every_secs: 3600,
        anchor: Utc.with_ymd_and_hms(2026, 1, 1, 0, 0, 0).unwrap(),
    };
    let names_old = format!("SELECT * FROM '{}'", at("projects/Sales.hdw/data/a.csv"));
    save(
        "files",
        Schedule::FileArrival {
            folder: at("projects/Sales.hdw/data"),
            pattern: "*.csv".into(),
            stable_secs: 0,
            recursive: false,
        },
        true,
        "SELECT 1".into(),
    );
    save("good", hourly.clone(), true, "SELECT 2".into());
    save("off", hourly.clone(), false, "SELECT 3".into());
    save("pinned", hourly.clone(), true, names_old.clone());
    save("pinned-off", hourly, false, names_old);
    // The files there are noted.
    jobs.step().expect("step");

    // ---- the rest ----
    file(&root.join("logs/app.log"), "log");
    file(&root.join("kernels/k.json"), "{}");
    file(&root.join("bin/hds-runtime"), "program");
    file(&root.join("python-sdk/hds.py"), "sdk");
    file(&root.join("backups/app-1.sqlite"), "backup");
    file(&root.join("warehouses/.deleted/gone/x"), "gone");
    file(&root.join("python-envs/.locks/etl.lock"), "");
    file(&root.join("notes-shm"), "a file of the user, not of SQLite");
    file(&root.join("projects/notes.txt"), "beside the projects");
    file(&root.join("runtime/token"), "secret");
    if links_allowed() {
        links(home, root, &project);
    }
    #[cfg(unix)]
    pipe_and_socket(root);

    // Nothing is closed.
    println!("fixture is ready");
    std::process::abort();
}
