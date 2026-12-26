//! Databases for the tests. SQLite and DuckDB always; PostgreSQL and MySQL
//! or MariaDB when `HDS_TEST_PG` / `HDS_TEST_MYSQL` are set (format in
//! docs/development/testing.md), as for the connector tests.
#![allow(dead_code)] // Not every test file uses all of it.

use hds_connectors::{ConnectionConfig, Connector, Driver, Password, TlsMode, connect};
use hds_core::NetworkPolicy;
use hds_modeler::*;

pub struct Target {
    pub conn: Box<dyn Connector>,
    pub database: String,
    pub schema: Option<String>,
    _dir: Option<tempfile::TempDir>,
}

impl Target {
    pub fn dialect(&self) -> Dialect {
        Dialect::from_driver(self.conn.driver()).expect("supported")
    }

    /// `name` quoted for this database.
    pub fn q(&self, name: &str) -> String {
        quote(self.dialect(), name)
    }

    pub fn run(&mut self, sql: &str) {
        self.conn
            .execute_script(Some(&self.database), sql, 0)
            .unwrap_or_else(|e| panic!("{sql}\n{e}"));
    }

    pub fn value(&mut self, sql: &str) -> Option<String> {
        let out = self
            .conn
            .execute_script(Some(&self.database), sql, 1)
            .unwrap_or_else(|e| panic!("{sql}\n{e}"));
        out.result.rows.first().and_then(|r| r[0].clone())
    }

    /// Import `tables` of the default schema.
    pub fn import(&mut self, tables: &[&str]) -> ImportReport {
        let tables: Vec<String> = tables.iter().map(|t| t.to_string()).collect();
        let report = reverse_engineer(
            self.conn.as_mut(),
            &self.database,
            self.schema.as_deref(),
            Some(&tables),
            "m",
            "Test",
        )
        .expect("import");
        assert_eq!(report.model.entities.len(), tables.len());
        report
    }

    pub fn read(&mut self, model: &DataModel, opts: DiffOptions) -> LiveSchema {
        read_live(
            self.conn.as_mut(),
            &self.database,
            self.schema.as_deref(),
            model,
            opts,
            &mut |_| true,
        )
        .expect("read")
    }

    /// The plan without the line about tables of other tests.
    pub fn plan(&mut self, model: &DataModel) -> MigrationPlan {
        let live = self.read(model, DiffOptions::default());
        let mut plan = diff_live(model, &live, DiffOptions::default()).expect("valid");
        plan.manual.retain(|m| !m.contains("not in the model and"));
        plan
    }

    /// Run every step, then check that nothing is left to do.
    pub fn apply(&mut self, model: &DataModel) -> MigrationPlan {
        let plan = self.plan(model);
        for step in &plan.steps {
            self.run(&step.sql);
        }
        let again = self.plan(model);
        assert!(
            again.steps.is_empty(),
            "{}: still differs after applying:\n{}",
            self.conn.driver().label(),
            again.script()
        );
        plan
    }
}

pub fn sqlite() -> Target {
    let dir = tempfile::tempdir().expect("tmp");
    let path = dir.path().join("m.db");
    rusqlite::Connection::open(&path).expect("create");
    let mut cfg = ConnectionConfig::new(Driver::Sqlite);
    cfg.file_path = path.display().to_string();
    Target {
        conn: connect(&cfg, &Password::none(), &NetworkPolicy::default()).expect("open"),
        database: "main".into(),
        schema: None,
        _dir: Some(dir),
    }
}

pub fn duckdb() -> Target {
    let dir = tempfile::tempdir().expect("tmp");
    let path = dir.path().join("mig.duckdb");
    duckdb::Connection::open(&path).expect("create");
    let mut cfg = ConnectionConfig::new(Driver::DuckDb);
    cfg.file_path = path.display().to_string();
    Target {
        conn: connect(&cfg, &Password::none(), &NetworkPolicy::default()).expect("open"),
        database: "mig".into(),
        schema: Some("main".into()),
        _dir: Some(dir),
    }
}

fn server(var: &str, driver: Driver) -> Option<Target> {
    let Ok(raw) = std::env::var(var) else {
        eprintln!("{var} not set; skipped");
        return None;
    };
    let mut c = ConnectionConfig::new(driver);
    let mut pw = String::new();
    for (k, v) in raw.split_whitespace().filter_map(|kv| kv.split_once('=')) {
        match k {
            "host" => c.host = v.into(),
            "port" => c.port = v.parse().expect("port"),
            "user" => c.username = v.into(),
            "password" => pw = v.into(),
            "dbname" => c.database = v.into(),
            _ => {}
        }
    }
    c.tls.mode = TlsMode::Disable;
    Some(Target {
        conn: connect(&c, &Password::new(pw), &NetworkPolicy::default()).expect("connect"),
        database: c.database.clone(),
        schema: None,
        _dir: None,
    })
}

pub fn postgres() -> Option<Target> {
    let t = server("HDS_TEST_PG", Driver::Postgres)?;
    Some(Target {
        schema: Some("public".into()),
        ..t
    })
}

pub fn mysql() -> Option<Target> {
    server("HDS_TEST_MYSQL", Driver::MySql)
}

/// A name no other test run uses.
pub fn unique(name: &str) -> String {
    format!("mig{}_{name}", std::process::id())
}
