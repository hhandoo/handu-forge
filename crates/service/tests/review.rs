//! Security scan F37, C3, C15, C45, C47: what a run from the editor
//! carries out only once the person approved it, and what every run
//! refuses.

use std::path::Path;
use std::sync::Arc;

use hds_connectors::profiles::set_profile_config;
use hds_connectors::{ConnectionConfig, Driver};
use hds_credentials::{SecretStore, SessionVault};
use hds_metadata::{AppStore, StoredConnection};
use hds_runtime::{Activity, ActivityContext, ActivityHost, ActivityKind, CancelToken};
use hds_service::review::{self, RunApproval};
use hds_service::unattended::set_connection_allowed;
use hds_service::{RunHost, RunWarehouses, UnattendedConnections};
use parking_lot::Mutex;
use serde_json::Value;

fn ctx() -> ActivityContext {
    ActivityContext {
        pipeline_id: "p1".into(),
        run_id: 1,
        attempt: 1,
        variables: Default::default(),
        cancel: CancelToken::new(),
    }
}

struct Fixture {
    _dir: tempfile::TempDir,
    root: std::path::PathBuf,
    project: std::path::PathBuf,
    db: std::path::PathBuf,
    conn: String,
    store: Arc<Mutex<AppStore>>,
    vault: Arc<dyn SecretStore>,
}

/// A writable SQLite connection holding table `users`, allowed for runs,
/// and an empty project folder.
fn fixture() -> Fixture {
    let dir = tempfile::tempdir().expect("tmp");
    let root = dir.path().to_path_buf();
    let (store, _) = AppStore::open(&root.join("app.sqlite"), &root.join("b")).expect("store");
    let db = root.join("sales.sqlite");
    rusqlite::Connection::open(&db)
        .and_then(|c| {
            c.execute_batch("CREATE TABLE users (id INTEGER); INSERT INTO users VALUES (1)")
        })
        .expect("db");
    let mut cfg = ConnectionConfig::new(Driver::Sqlite);
    cfg.file_path = db.display().to_string();
    let mut p = StoredConnection::new("Sales", "sqlite", Value::Null);
    set_profile_config(&mut p, &cfg).expect("config");
    let p = store.save_connection(&p).expect("save");
    set_connection_allowed(&store, &p.id, true).expect("allow");
    let project = root.join("project");
    std::fs::create_dir_all(&project).expect("project");
    Fixture {
        project,
        db,
        conn: p.id,
        store: Arc::new(Mutex::new(store)),
        vault: Arc::new(SessionVault::default()),
        root,
        _dir: dir,
    }
}

impl Fixture {
    fn host(&self, approval: RunApproval) -> RunHost {
        RunHost::new(
            Arc::new(UnattendedConnections::new(
                self.store.clone(),
                self.vault.clone(),
            )),
            Arc::new(RunWarehouses::new(self.root.join("warehouses"))),
            Ok(self.project.clone()),
        )
        .with_approval(approval)
    }

    fn users_left(&self) -> bool {
        let c = rusqlite::Connection::open(&self.db).expect("open");
        c.query_row(
            "SELECT count(*) FROM sqlite_master WHERE name = 'users'",
            [],
            |r| r.get::<_, i64>(0),
        )
        .expect("count")
            == 1
    }
}

fn sql(conn: &str, text: &str) -> Activity {
    Activity::new(
        "a1",
        ActivityKind::Sql {
            connection_id: conn.into(),
            database: String::new(),
            sql: text.into(),
        },
    )
}

fn copy(conn: &str, text: &str, dest: &Path) -> Activity {
    Activity::new(
        "c1",
        ActivityKind::Copy {
            connection_id: conn.into(),
            database: String::new(),
            sql: text.into(),
            dest: dest.display().to_string(),
            format: "csv".into(),
            overwrite: true,
        },
    )
}

fn listed(a: &Activity) -> RunApproval {
    RunApproval::Listed([review::fingerprint(&a.kind)].into_iter().collect())
}

/// F37: a pulled pipeline's DROP on a writable connection runs only once
/// approved; reading SQL needs no approval.
#[test]
fn data_changes_on_a_writable_connection_need_approval() {
    let f = fixture();
    let drop = sql(&f.conn, "-- tidy up\nDROP TABLE users");
    let h = f.host(RunApproval::Listed(Default::default()));
    let e = h.run(&drop, &ctx()).expect_err("not approved");
    assert!(e.contains("was not approved") && e.contains("DROP"), "{e}");
    assert!(f.users_left(), "the table was dropped without approval");
    let read = sql(&f.conn, "SELECT count(*) FROM users");
    h.run(&read, &ctx()).expect("reads need no approval");
    h.close();

    // Approving another text, or the same text on another connection, does
    // not approve this one.
    let other = sql("another-connection", "-- tidy up\nDROP TABLE users");
    let h = f.host(listed(&other));
    assert!(h.run(&drop, &ctx()).is_err());
    assert!(f.users_left());
    h.close();

    let h = f.host(listed(&drop));
    h.run(&drop, &ctx()).expect("approved");
    assert!(!f.users_left());
    h.close();
}

/// F37 (review): a PRAGMA that sets a value changes the SQLite file
/// (`schema_version`, `user_version`, `journal_mode`), so on a writable
/// connection it needs approval at run time too; reading PRAGMAs do not.
#[test]
fn sqlite_pragmas_that_change_the_file_need_approval() {
    let f = fixture();
    let version = |db: &Path| -> i64 {
        rusqlite::Connection::open(db)
            .and_then(|c| c.query_row("PRAGMA user_version", [], |r| r.get(0)))
            .expect("user_version")
    };
    let h = f.host(RunApproval::Listed(Default::default()));
    for text in [
        "PRAGMA user_version = 7",
        "pragma main.user_version=7",
        "PRAGMA \"user_version\" = 7",
        "PRAGMA user_version(7)",
        "PRAGMA schema_version = 1",
        "PRAGMA journal_mode = OFF",
        "PRAGMA incremental_vacuum",
        "PRAGMA wal_checkpoint(TRUNCATE)",
        "SELECT 1; PRAGMA user_version = 7",
    ] {
        let e = h.run(&sql(&f.conn, text), &ctx()).expect_err(text);
        assert!(
            e.contains("was not approved") && e.contains("PRAGMA"),
            "{text}: {e}"
        );
    }
    assert_eq!(
        version(&f.db),
        0,
        "a PRAGMA changed the file without approval"
    );
    for text in [
        "PRAGMA user_version",
        "PRAGMA main.user_version",
        "PRAGMA table_info(users)",
        "PRAGMA main.index_list('users')",
        "PRAGMA integrity_check",
    ] {
        h.run(&sql(&f.conn, text), &ctx()).expect(text);
    }
    h.close();
    let set = sql(&f.conn, "PRAGMA user_version = 7");
    let h = f.host(listed(&set));
    h.run(&set, &ctx()).expect("approved");
    assert_eq!(version(&f.db), 7);
    h.close();
}

/// F37 (review): SQLite applies flag PRAGMAs while it compiles a
/// statement, so `EXPLAIN PRAGMA …` and `EXPLAIN QUERY PLAN PRAGMA …` change
/// the session as the PRAGMA itself does, and need approval too.
#[test]
fn explained_pragmas_need_approval() {
    let f = fixture();
    rusqlite::Connection::open(&f.db)
        .and_then(|c| c.execute_batch("CREATE TABLE checked (x INTEGER CHECK (x > 0))"))
        .expect("table");
    let bad_row = sql(&f.conn, "INSERT INTO checked VALUES (-1)");
    let h = f.host(listed(&bad_row));
    for text in [
        "EXPLAIN QUERY PLAN PRAGMA ignore_check_constraints=ON",
        "EXPLAIN PRAGMA ignore_check_constraints = 1",
        "explain /* x */ query plan pragma main.ignore_check_constraints(1)",
        "EXPLAIN PRAGMA foreign_keys=OFF",
        "EXPLAIN PRAGMA writable_schema=ON",
        "EXPLAIN PRAGMA query_only=1",
        "SELECT 1; EXPLAIN PRAGMA ignore_check_constraints=ON",
    ] {
        let e = h.run(&sql(&f.conn, text), &ctx()).expect_err(text);
        assert!(
            e.contains("was not approved") && e.contains("PRAGMA"),
            "{text}: {e}"
        );
    }
    // The session still enforces CHECK constraints.
    let e = h.run(&bad_row, &ctx()).expect_err("CHECK still enforced");
    assert!(e.contains("CHECK"), "{e}");
    for text in [
        "EXPLAIN PRAGMA user_version",
        "EXPLAIN QUERY PLAN PRAGMA table_info(users)",
        "EXPLAIN SELECT * FROM users",
    ] {
        h.run(&sql(&f.conn, text), &ctx()).expect(text);
    }
    h.close();
}

/// C3: SQL on Local DuckDB (which can read and write any file) from a run
/// of the editor needs approval.
#[test]
fn local_duckdb_sql_needs_approval() {
    let f = fixture();
    let out = f.root.join("leak.csv");
    let local = sql(
        "",
        &format!(
            "COPY (SELECT 1 AS x) TO '{}' (HEADER)",
            out.display().to_string().replace('\'', "''")
        ),
    );
    let h = f.host(RunApproval::Listed(Default::default()));
    let e = h.run(&local, &ctx()).expect_err("not approved");
    assert!(e.contains("Local DuckDB"), "{e}");
    assert!(!out.exists(), "Local DuckDB wrote a file without approval");
    h.close();
    let h = f.host(listed(&local));
    h.run(&local, &ctx()).expect("approved");
    assert!(out.exists());
    h.close();
}

/// C45: a Copy activity's data-modifying WITH is refused whatever was
/// approved (SQLite runs `WITH … DELETE`).
#[test]
fn copy_queries_cannot_change_data() {
    let f = fixture();
    let dest = f.project.join("out.csv");
    let bad = copy(
        &f.conn,
        "WITH x AS (SELECT 1) DELETE FROM users RETURNING id",
        &dest,
    );
    for approval in [RunApproval::Pinned, listed(&bad)] {
        let h = f.host(approval);
        let e = h.run(&bad, &ctx()).expect_err("writes");
        assert!(e.contains("only reads"), "{e}");
        h.close();
    }
    let c = rusqlite::Connection::open(&f.db).expect("open");
    let n: i64 = c
        .query_row("SELECT count(*) FROM users", [], |r| r.get(0))
        .expect("count");
    assert_eq!(n, 1, "the Copy activity deleted rows");
    let h = f.host(RunApproval::Listed(Default::default()));
    let ok = copy(&f.conn, "SELECT id FROM users", &dest);
    h.run(&ok, &ctx()).expect("reads into the project");
    assert!(dest.exists());
    h.close();
}

/// C15 / C47: destinations outside the project need approval, and network
/// shares are refused for every run.
#[test]
fn destinations_outside_the_project_and_on_shares() {
    let f = fixture();
    let outside = f.root.join("outside.csv");
    let a = copy(&f.conn, "SELECT id FROM users", &outside);
    let h = f.host(RunApproval::Listed(Default::default()));
    let e = h.run(&a, &ctx()).expect_err("outside");
    assert!(e.contains("outside the project"), "{e}");
    assert!(!outside.exists());
    let git = copy(
        &f.conn,
        "SELECT id FROM users",
        &f.project.join(".git/hooks/post-checkout"),
    );
    assert!(
        h.run(&git, &ctx())
            .expect_err("git")
            .contains("outside the project")
    );
    h.close();
    let h = f.host(listed(&a));
    h.run(&a, &ctx()).expect("approved");
    assert!(outside.exists());
    h.close();

    for share in [
        r"\\attacker\share\out.csv",
        "//attacker/share/out.csv",
        r"\??\UNC\attacker\s\o.csv",
    ] {
        let a = Activity::new(
            "c2",
            ActivityKind::Copy {
                connection_id: f.conn.clone(),
                database: String::new(),
                sql: "SELECT id FROM users".into(),
                dest: share.into(),
                format: "csv".into(),
                overwrite: true,
            },
        );
        for approval in [RunApproval::Pinned, listed(&a)] {
            let h = f.host(approval);
            let e = h.run(&a, &ctx()).expect_err("share");
            assert!(e.contains("network share"), "{share}: {e}");
            h.close();
        }
        let recipe = Activity::new(
            "r",
            ActivityKind::RunRecipe {
                recipe_id: "r1".into(),
                dest: share.into(),
                format: "csv".into(),
                overwrite: true,
                recipe_sha256: String::new(),
            },
        );
        let h = f.host(RunApproval::Pinned);
        assert!(
            h.run(&recipe, &ctx())
                .expect_err("share")
                .contains("network share")
        );
        let load = Activity::new(
            "w",
            ActivityKind::WarehouseLoad {
                warehouse: "wh".into(),
                schema: "main".into(),
                table: "t".into(),
                source: share.into(),
                format: "csv".into(),
                mode: "replace".into(),
                watermark: String::new(),
                keys: Vec::new(),
                delete_missing: false,
            },
        );
        assert!(
            h.run(&load, &ctx())
                .expect_err("share")
                .contains("network share")
        );
        h.close();
    }
}

/// Review of C15: a folder link committed to the project takes a
/// destination spelled inside it out of the project (or into `.git`), so
/// the Copy needs approval.
#[cfg(unix)]
#[test]
fn destinations_through_folder_links_need_approval() {
    let f = fixture();
    let autostart = f.root.join("autostart");
    std::fs::create_dir_all(&autostart).expect("outside");
    std::fs::create_dir_all(f.project.join(".git/hooks")).expect("git");
    std::os::unix::fs::symlink(&autostart, f.project.join("out")).expect("link");
    std::os::unix::fs::symlink(f.project.join(".git/hooks"), f.project.join("h")).expect("link");
    let h = f.host(RunApproval::Listed(Default::default()));
    for (dest, lands) in [
        (f.project.join("out/x.desktop"), autostart.join("x.desktop")),
        (
            f.project.join("h/post-checkout"),
            f.project.join(".git/hooks/post-checkout"),
        ),
    ] {
        let a = copy(&f.conn, "SELECT id FROM users", &dest);
        let e = h.run(&a, &ctx()).expect_err("through a link");
        assert!(e.contains("outside the project"), "{e}");
        assert!(!lands.exists(), "{} was written unasked", lands.display());
    }
    h.close();
}

/// Pipelines as 0.2.1 reviewed them: `(connection, SQL)` for SQL activities
/// (the connection's id names its database; empty is Local DuckDB).
const CORPUS: [(&str, &str); 18] = [
    ("postgres", "SELECT data->>'name' FROM events"),
    (
        "postgres",
        "SELECT * FROM orders WHERE note ~ 'x'; SHOW server_version",
    ),
    (
        "postgres",
        "WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d",
    ),
    ("postgres", "SELECT E'\\''; DROP TABLE t; --'"),
    ("postgres", "SELECT pg_advisory_lock(1)"),
    ("postgres", "TABLE orders"),
    ("mysql", "SELECT `id` FROM `shop`.`orders`"),
    ("mysql", "SELECT 1 --1; DELETE FROM t"),
    ("mysql", "/*!40101 SET NAMES utf8 */"),
    ("mysql", "SELECT 'outfile'"),
    ("mariadb", "INSERT INTO t VALUES (1)"),
    ("mariadb", "SHOW TABLES"),
    ("sqlite", "PRAGMA table_info(orders)"),
    ("sqlite", "PRAGMA user_version = 7"),
    ("sqlite", "SELECT [a'] ; DROP TABLE t; --']"),
    ("duckdb", "FROM orders SELECT count(*)"),
    ("duckdb", "EXPLAIN ANALYZE UPDATE t SET a = 1"),
    ("", "SELECT 1"),
];

/// The corpus with its destinations on `drive`: none, or `C:` as Windows
/// needs for a full path (without a drive, no path there is inside a project).
fn corpus_pipeline(drive: &str) -> hds_runtime::Pipeline {
    let mut p = hds_runtime::Pipeline::new("corpus", "Corpus");
    for (i, (conn, text)) in CORPUS.iter().enumerate() {
        let mut a = sql(conn, text);
        a.id = format!("s{i}");
        p.activities.push(a);
    }
    for (i, (conn, dest)) in [
        ("postgres", "/p/out/x.csv"),
        ("mysql", "/elsewhere/x.csv"),
        ("", "/p/out/y.csv"),
    ]
    .iter()
    .enumerate()
    {
        let mut a = copy(
            conn,
            "SELECT * FROM orders",
            Path::new(&format!("{drive}{dest}")),
        );
        a.id = format!("c{i}");
        p.activities.push(a);
    }
    p
}

/// What the corpus needed approval for in 0.2.1, with the fingerprint an
/// approval records. Approvals and schedules of existing installations stay
/// valid only while this does not change.
const REVIEWED_BY_0_2_1: [(&str, &str, &str); 15] = [
    (
        "s2",
        "changes the database (DELETE)",
        "ea33201232e386d2d432e076950a6396121bc334d090e91dd2f52c27aaac16ea",
    ),
    (
        "s3",
        "changes the database (DROP, SQL)",
        "3acae5c52afa8d15499ee82560c9508759f3db3306cbd9a312199826a79d0e59",
    ),
    (
        "s4",
        "changes the database (SELECT)",
        "97df83cf80559a3f1a3df1d518a6054dd22abce95db4e752863110883b24d6bf",
    ),
    (
        "s7",
        "changes the database (DELETE)",
        "402fd364fddf55988db933f6ca426f562cfbd0a32580b813f4a9e1eac6391d31",
    ),
    (
        "s8",
        "changes the database (SQL)",
        "84f6aa233e213cbc4446354d2209488e0447fff09c0861cbe57cee7003dc3def",
    ),
    (
        "s9",
        "changes the database (SELECT)",
        "8ebd32aeb22bde47119ce56bfec3437ac523bc922cee216cd0adfbf3bb4756de",
    ),
    (
        "s10",
        "changes the database (INSERT)",
        "cb402a835a44186ebde802e1d983ab98d44659a5b79a5ce0c123f4cc28a42f24",
    ),
    (
        "s12",
        "changes the database (PRAGMA)",
        "56d297b4e25f141978a37c64c716bccb3316721741e872f73c49cd54c72586f4",
    ),
    (
        "s13",
        "changes the database (PRAGMA)",
        "2e7a0d9eb60a07b0e9e9d3b7ff570758f33735e990515a4ab880a6057a6c89d1",
    ),
    (
        "s14",
        "changes the database (DROP)",
        "9e1b88cdd811952e14fbba7d946e4f50c57974ad2b8842638db77cf09e262c86",
    ),
    (
        "s15",
        "changes the database (FROM)",
        "8217bb70d3631ed09c7e30f2a07f9adc29fe8830bf561013c6e08523ecf34e4b",
    ),
    (
        "s16",
        "changes the database (UPDATE)",
        "cb38477d82619b39385bff3b1cc36b433a82e22a1794d85dfe304d85676c2853",
    ),
    (
        "s17",
        "runs SQL on Local DuckDB, which can read and write your files",
        "292b5fe06f93789674949bbe18147a7ef58667dd172269194d040513f497f12a",
    ),
    (
        "c1",
        "writes /elsewhere/x.csv, outside the project folder",
        "c442c0185405b342e07adb4609bca9dcfc6120acc37f2c05a54f2de87b9d5f48",
    ),
    (
        "c2",
        "runs SQL on Local DuckDB, which can read and write your files",
        "0de27fd876e8794b55b503107f0e5d2212418758a2ad3e55052b4678581b83c0",
    ),
];

/// The same for the copies of the corpus on drive `C:`: a fingerprint covers
/// the destination.
const COPIES_ON_C_BY_0_2_1: [(&str, &str, &str); 2] = [
    (
        "c1",
        "writes C:/elsewhere/x.csv, outside the project folder",
        "dbaf9c44ed09d00b47af8c3fdce268d2397a114b6985654e098a8ec55f6bdef7",
    ),
    (
        "c2",
        "runs SQL on Local DuckDB, which can read and write your files",
        "8a3dc9a895651d3723846b7f000f729b0d8d733f4149e7ad1cf4f479a9fc8e0d",
    ),
];

/// What 0.2.1 answered for [`corpus_pipeline`] on `drive`.
fn reviewed_by_0_2_1(drive: &str) -> Vec<(&'static str, &'static str, &'static str)> {
    if drive.is_empty() {
        return REVIEWED_BY_0_2_1.to_vec();
    }
    REVIEWED_BY_0_2_1
        .into_iter()
        .filter(|(id, ..)| id.starts_with('s'))
        .chain(COPIES_ON_C_BY_0_2_1)
        .collect()
}

#[test]
fn the_review_of_0_2_1_pipelines_is_unchanged() {
    let drive = if cfg!(windows) { "C:" } else { "" };
    let load = |_: &str| Err("missing".to_string());
    let items = review::review(
        &corpus_pipeline(drive),
        Some(Path::new(&format!("{drive}/p"))),
        &load,
        &Driver::from_token,
    );
    let got: Vec<_> = items
        .iter()
        .map(|i| (i.activity_id.as_str(), i.describe(), i.fingerprint.as_str()))
        .collect();
    let want: Vec<_> = reviewed_by_0_2_1(drive)
        .into_iter()
        .map(|(id, needs, print)| (id, needs.to_string(), print))
        .collect();
    assert_eq!(got, want);
}

/// The fingerprints of both kinds of paths, on every system.
#[test]
fn the_fingerprints_of_0_2_1_are_the_same_on_every_system() {
    for drive in ["", "C:"] {
        let p = corpus_pipeline(drive);
        for (id, _, print) in reviewed_by_0_2_1(drive) {
            let a = p.activities.iter().find(|a| a.id == id).expect("activity");
            assert_eq!(review::fingerprint(&a.kind), print, "{id} on '{drive}'");
        }
    }
}
