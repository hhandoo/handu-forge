//! Database connectors.
//!
//! Every database is reached through the [`Connector`] trait. A connector
//! reports its [`Capabilities`] instead of pretending that every database
//! supports the same operations: the UI builds its navigator and menus from
//! those capabilities, never from the driver name.
//!
//! Rules every connector follows:
//!
//! * Remote connections are opened only after
//!   [`NetworkPolicy::check`](hds_core::NetworkPolicy::check) allows
//!   [`NetworkPurpose::UserDatabaseConnection`].
//! * Passwords arrive as [`Password`], whose `Debug` output is redacted, and
//!   are never logged.
//! * Query results are bounded by `max_rows`; the remainder is not fetched
//!   into memory (the server-side query is cancelled once the limit is hit).
//! * Read-only connections are enforced by the server or engine (read-only
//!   transactions, read-only open modes) *and* by a client-side statement
//!   allowlist ([`check_read_only`]).

mod adapters;
mod duckdb_views;
mod engines;
pub mod profiles;
pub mod registry;
mod tls;
mod util;

use hds_core::{NetworkPolicy, NetworkPurpose};
use hds_file_engine::sql_text::{Dialect, leading_keyword_in, split_statements_in};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;
use thiserror::Error;

pub use registry::Driver;

pub use hds_file_engine::cells::{ColumnMeta, RowSet};
pub use hds_file_engine::export::{ExportFormat, ExportOptions, ExportOutcome};
use hds_file_engine::export::{RowFileWriter, not_written};
use std::path::Path;

/// Result of running a script.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct QueryOutcome {
    /// Rows of the last statement (empty columns when it returned no rows).
    pub result: RowSet,
    /// More rows existed than were fetched.
    pub truncated: bool,
    pub statements_executed: u32,
    /// Rows affected by the last statement, when the engine reports it.
    pub rows_affected: Option<u64>,
    pub elapsed_ms: u64,
}

// ---- configuration ----------------------------------------------------------

/// What a connector can do. The navigator hierarchy and available actions
/// are derived from this.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Capabilities {
    /// More than one database (catalog) can be browsed.
    pub multiple_databases: bool,
    /// Databases contain schemas (otherwise objects live directly in a database).
    pub schemas: bool,
    pub views: bool,
    pub materialized_views: bool,
    pub functions: bool,
    pub procedures: bool,
    /// A routine's `detail` lists its arguments.
    #[serde(default)]
    pub routine_arguments: bool,
    pub sequences: bool,
    pub indexes: bool,
    pub foreign_keys: bool,
    pub check_constraints: bool,
    /// The engine can produce a table's DDL natively.
    pub table_ddl: bool,
    pub tls: bool,
    /// TLS "prefer" (opportunistic) mode is available.
    pub tls_prefer: bool,
    pub cancel: bool,
    pub read_only: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TlsMode {
    /// Plain TCP.
    Disable,
    /// Use TLS when the server offers it, otherwise plain TCP (PostgreSQL only).
    Prefer,
    /// Encrypt, but do not verify the server certificate.
    Require,
    /// Encrypt and verify the certificate chain and host name. The default:
    /// the other modes send the password to a server whose identity is not
    /// checked.
    #[default]
    VerifyFull,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TlsConfig {
    pub mode: TlsMode,
    /// PEM file with trusted CA certificates. When empty, PostgreSQL uses
    /// the operating system's trust store and MySQL/MariaDB the Mozilla root
    /// set built into the driver. The MySQL driver also keeps the Mozilla
    /// roots when a file is given, so the file adds trust there rather than
    /// narrowing it.
    #[serde(default)]
    pub ca_cert_path: String,
    /// PEM client certificate chain for certificate authentication.
    #[serde(default)]
    pub client_cert_path: String,
    /// PEM private key for `client_cert_path`.
    #[serde(default)]
    pub client_key_path: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConnectionConfig {
    pub driver: Driver,
    #[serde(default)]
    pub host: String,
    #[serde(default)]
    pub port: u16,
    /// Initial database. For SQLite/DuckDB unused (see `file_path`).
    #[serde(default)]
    pub database: String,
    #[serde(default)]
    pub username: String,
    /// Database file for SQLite and DuckDB.
    #[serde(default)]
    pub file_path: String,
    #[serde(default)]
    pub tls: TlsConfig,
    #[serde(default)]
    pub read_only: bool,
    /// Seconds to wait for the connection to open.
    #[serde(default = "default_connect_timeout")]
    pub connect_timeout_secs: u32,
    /// Seconds after which a running query is cancelled; 0 = no limit.
    #[serde(default)]
    pub query_timeout_secs: u32,
    /// How to sign in: the token of one of the engine's methods
    /// ([`registry::AuthMethod`]). Not written when it is `password`, so
    /// settings of the engines that have only that stay as older versions
    /// read them.
    #[serde(default = "default_auth", skip_serializing_if = "is_default_auth")]
    pub auth: String,
    /// Settings only this engine has, by the key of their form field
    /// ([`registry::FieldKey::Option`]). Never a password or token.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub options: BTreeMap<String, String>,
}

fn default_connect_timeout() -> u32 {
    15
}

fn default_auth() -> String {
    registry::AUTH_PASSWORD.into()
}

fn is_default_auth(auth: &str) -> bool {
    auth == registry::AUTH_PASSWORD
}

impl ConnectionConfig {
    /// The settings a new profile starts with.
    pub fn new(driver: Driver) -> Self {
        let host = driver
            .fields
            .iter()
            .find(|f| f.key == registry::FieldKey::Host)
            .map_or("", |f| f.default);
        Self {
            driver,
            host: host.into(),
            port: driver.default_port(),
            database: String::new(),
            username: String::new(),
            file_path: String::new(),
            tls: TlsConfig::default(),
            read_only: false,
            connect_timeout_secs: default_connect_timeout(),
            query_timeout_secs: 0,
            auth: driver
                .auth
                .first()
                .map_or_else(default_auth, |m| m.token.into()),
            options: BTreeMap::new(),
        }
    }

    fn connect_timeout(&self) -> Duration {
        Duration::from_secs(u64::from(self.connect_timeout_secs.max(1)))
    }
}

/// A password held in memory for the duration of a connection attempt.
/// `Debug` is redacted, and the buffer (of every clone) is zeroed on drop.
#[derive(Clone)]
pub struct Password(zeroize::Zeroizing<String>);

impl Default for Password {
    fn default() -> Self {
        Self::none()
    }
}

impl Password {
    pub fn new(value: impl Into<String>) -> Self {
        Self(zeroize::Zeroizing::new(value.into()))
    }
    pub fn none() -> Self {
        Self::new(String::new())
    }
    pub fn expose(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Debug for Password {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Password(<redacted>)")
    }
}

// ---- metadata -----------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ObjectKind {
    Table,
    View,
    MaterializedView,
    Function,
    Procedure,
    Sequence,
}

impl ObjectKind {
    /// Kinds whose rows can be previewed and whose structure can be inspected.
    pub fn is_relation(self) -> bool {
        matches!(
            self,
            ObjectKind::Table | ObjectKind::View | ObjectKind::MaterializedView
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DbObject {
    pub name: String,
    pub kind: ObjectKind,
    /// Extra detail (e.g. a routine's signature), may be empty.
    pub detail: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ColumnInfo {
    pub name: String,
    pub data_type: String,
    pub nullable: bool,
    /// The default as a column definition writes it: text is quoted
    /// (`'abc'`), an expression is not. `None` for a generated column.
    pub default_value: Option<String>,
    pub primary_key: bool,
    /// Empty when there is none.
    #[serde(default)]
    pub comment: String,
    #[serde(default)]
    pub identity: Option<Identity>,
    #[serde(default)]
    pub generated: Option<Generated>,
    /// Only when it is not the default of the table (or, on PostgreSQL, of
    /// the type), as SQL names it: quoted where the engine needs that.
    #[serde(default)]
    pub collation: Option<String>,
    /// MySQL and MariaDB: what an update sets, `CURRENT_TIMESTAMP`.
    #[serde(default)]
    pub on_update: Option<String>,
    /// The name of the default, on engines where a default has one.
    #[serde(default)]
    pub default_constraint: Option<String>,
}

impl ColumnInfo {
    /// A nullable column with nothing else known.
    pub fn new(name: impl Into<String>, data_type: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            data_type: data_type.into(),
            nullable: true,
            default_value: None,
            primary_key: false,
            comment: String::new(),
            identity: None,
            generated: None,
            collation: None,
            on_update: None,
            default_constraint: None,
        }
    }
}

/// The engine numbers the column's new rows itself: an identity column,
/// `AUTO_INCREMENT`, `AUTOINCREMENT`. A PostgreSQL `serial` column counts,
/// too: its default is `nextval(…)` of a sequence the column owns, and
/// `default_value` still holds that.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Identity {
    /// The engine refuses a value given for the column (`GENERATED ALWAYS`).
    #[serde(default)]
    pub always: bool,
    #[serde(default)]
    pub start: Option<i64>,
    #[serde(default)]
    pub increment: Option<i64>,
}

/// The column is computed from others.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Generated {
    /// Empty: known to be generated, but the engine does not give the text.
    #[serde(default)]
    pub expression: String,
    /// Kept in the table, and not computed when it is read.
    #[serde(default)]
    pub stored: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct IndexInfo {
    pub name: String,
    pub columns: Vec<String>,
    pub unique: bool,
    pub primary: bool,
    /// Engine-provided definition when available.
    pub definition: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ConstraintKind {
    PrimaryKey,
    ForeignKey,
    Unique,
    Check,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConstraintInfo {
    pub name: String,
    pub kind: ConstraintKind,
    pub columns: Vec<String>,
    /// The table a foreign key refers to, by its bare name.
    pub referenced_table: Option<String>,
    pub referenced_columns: Vec<String>,
    /// Engine-provided definition text when available.
    pub definition: String,
    /// The schema of `referenced_table`, on engines with schemas.
    #[serde(default)]
    pub referenced_schema: Option<String>,
    /// The database of `referenced_table`, where a foreign key can refer to
    /// another one (MySQL, MariaDB).
    #[serde(default)]
    pub referenced_database: Option<String>,
    /// What a foreign key does, as the engine says it, in upper case:
    /// `CASCADE`, `SET NULL`, `SET DEFAULT`, `RESTRICT`, `NO ACTION`. Which
    /// of the last two stands for "nothing was written" differs between
    /// engines (MariaDB says `RESTRICT`).
    #[serde(default)]
    pub on_delete: Option<String>,
    #[serde(default)]
    pub on_update: Option<String>,
    /// False when the engine only records the constraint and does not check it.
    #[serde(default = "enforced_by_default")]
    pub enforced: bool,
}

fn enforced_by_default() -> bool {
    true
}

impl ConstraintInfo {
    /// An enforced constraint that refers to nothing.
    pub fn new(name: impl Into<String>, kind: ConstraintKind, columns: Vec<String>) -> Self {
        Self {
            name: name.into(),
            kind,
            columns,
            referenced_table: None,
            referenced_columns: Vec::new(),
            definition: String::new(),
            referenced_schema: None,
            referenced_database: None,
            on_delete: None,
            on_update: None,
            enforced: true,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TableDetails {
    pub columns: Vec<ColumnInfo>,
    pub indexes: Vec<IndexInfo>,
    pub constraints: Vec<ConstraintInfo>,
    /// Native DDL when the engine provides it (`Capabilities::table_ddl`).
    pub ddl: Option<String>,
    /// Empty when there is none.
    #[serde(default)]
    pub comment: String,
}

/// One table of [`Connector::describe_many`].
#[derive(Debug)]
pub struct DescribedTable {
    pub name: String,
    pub result: ConnectorResult<TableDetails>,
}

/// Location of an object. `schema` is `None` for engines without schemas.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ObjectPath {
    pub database: String,
    pub schema: Option<String>,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ServerInfo {
    /// Product and version as reported by the server or engine.
    pub version: String,
    /// The database the connection is attached to by default.
    pub current_database: String,
}

// ---- errors -------------------------------------------------------------------

#[derive(Debug, Error)]
pub enum ConnectorError {
    #[error("{0}")]
    Config(String),
    #[error("{0}")]
    NetworkBlocked(String),
    #[error("authentication failed: {0}")]
    Auth(String),
    #[error("could not connect: {0}")]
    Connect(String),
    #[error("TLS error: {0}")]
    Tls(String),
    #[error("{0}")]
    Query(String),
    #[error("the query was cancelled")]
    Cancelled,
    #[error("the query exceeded the {0} s timeout and was cancelled")]
    Timeout(u32),
    #[error("{0}")]
    ReadOnly(String),
    #[error("{0}")]
    Unsupported(String),
    #[error("the connection was lost: {0}")]
    Disconnected(String),
}

pub type ConnectorResult<T> = Result<T, ConnectorError>;

impl ConnectorError {
    /// The error is about the connection or the whole operation, so going on
    /// with the next object makes no sense.
    pub fn stops_everything(&self) -> bool {
        matches!(
            self,
            ConnectorError::Disconnected(_)
                | ConnectorError::Cancelled
                | ConnectorError::Timeout(_)
        )
    }
}

impl From<hds_file_engine::FileEngineError> for ConnectorError {
    fn from(e: hds_file_engine::FileEngineError) -> Self {
        match e {
            hds_file_engine::FileEngineError::Cancelled => ConnectorError::Cancelled,
            other => ConnectorError::Query(other.to_string()),
        }
    }
}

// ---- the abstraction ----------------------------------------------------------

/// Receives the rows of a streamed query (see [`Connector::stream_query`]).
pub trait RowSink {
    /// Called once, before any row.
    fn columns(&mut self, columns: &[ColumnMeta]) -> ConnectorResult<()>;
    /// One row; `None` is SQL NULL. An error stops the query.
    fn row(&mut self, row: &[Option<String>]) -> ConnectorResult<()>;
}

/// Interrupts the query currently running on a connection. Safe to call from
/// any thread, and harmless when nothing is running.
pub trait CancelHandle: Send + Sync {
    fn cancel(&self) -> ConnectorResult<()>;
}

/// An open connection to one database server or file.
///
/// Methods take `&mut self`: a connection runs one operation at a time.
/// Use [`Connector::cancel_handle`] to interrupt from another thread.
pub trait Connector: Send {
    fn driver(&self) -> Driver;
    fn capabilities(&self) -> Capabilities {
        self.driver().capabilities()
    }
    /// What keeps this connection from changing data when it is read-only.
    /// The engine's own level, unless the server that answered offers less.
    fn read_only_enforcement(&self) -> registry::ReadOnlyEnforcement {
        self.driver().read_only
    }
    /// What a person should know about the server that answered, when it is
    /// not the one the settings name.
    fn engine_note(&self) -> Option<String> {
        None
    }
    fn server_info(&mut self) -> ConnectorResult<ServerInfo>;
    /// Cheap round trip used by health checks.
    fn ping(&mut self) -> ConnectorResult<()>;
    fn list_databases(&mut self) -> ConnectorResult<Vec<String>>;
    /// Empty when the engine has no schemas.
    fn list_schemas(&mut self, database: &str) -> ConnectorResult<Vec<String>>;
    fn list_objects(
        &mut self,
        database: &str,
        schema: Option<&str>,
    ) -> ConnectorResult<Vec<DbObject>>;
    fn describe(&mut self, object: &ObjectPath) -> ConnectorResult<TableDetails>;
    /// [`Connector::describe`] of several tables or views of one schema, in
    /// the order of `names`, without their `ddl`. A table that cannot be read
    /// has its own error; a lost connection, a cancel and a timeout end the
    /// whole call. Server connectors read all tables with a fixed number of
    /// queries.
    fn describe_many(
        &mut self,
        database: &str,
        schema: Option<&str>,
        names: &[String],
    ) -> ConnectorResult<Vec<DescribedTable>> {
        let mut out = Vec::with_capacity(names.len());
        for name in names {
            let result = self.describe(&ObjectPath {
                database: database.into(),
                schema: schema.map(str::to_string),
                name: name.clone(),
            });
            out.push(DescribedTable {
                name: name.clone(),
                result: match result {
                    Err(e) if e.stops_everything() => return Err(e),
                    result => result.map(|d| TableDetails { ddl: None, ..d }),
                },
            });
        }
        Ok(out)
    }
    /// First `limit` rows of a table or view.
    fn preview(&mut self, object: &ObjectPath, limit: usize) -> ConnectorResult<RowSet>;
    /// Run a script in `database` (the connection's default when `None`).
    /// Rows of the last statement are returned, at most `max_rows`.
    fn execute_script(
        &mut self,
        database: Option<&str>,
        sql: &str,
        max_rows: usize,
    ) -> ConnectorResult<QueryOutcome>;
    /// Run one query that reads and hand every row to `sink` as it arrives,
    /// with no row limit and nothing collected in memory. Returns the row
    /// count. The statement must pass [`check_read_only`] whatever the
    /// connection's mode, and read-only connections keep their server-side
    /// protection. Interrupted by [`Connector::cancel_handle`].
    fn stream_query(
        &mut self,
        database: Option<&str>,
        sql: &str,
        sink: &mut dyn RowSink,
    ) -> ConnectorResult<u64>;
    /// [`Connector::stream_query`] with the database itself refusing
    /// changes the query makes, on a writable connection too (a function
    /// such as `setval`, `lo_unlink` or one of the user's that deletes
    /// rows). For a query that came from a file someone else may have
    /// written (a pipeline's Copy activity, a trigger's condition). How each
    /// driver does it, and where it cannot, is said on its implementation.
    fn stream_query_read_only(
        &mut self,
        database: Option<&str>,
        sql: &str,
        sink: &mut dyn RowSink,
    ) -> ConnectorResult<u64>;
    fn cancel_handle(&self) -> Arc<dyn CancelHandle>;
}

/// The single reading statement in `sql`, for [`Connector::stream_query`].
pub(crate) fn single_query(driver: Driver, sql: &str) -> ConnectorResult<String> {
    let mut statements = split_statements_in(sql, driver.dialect());
    match statements.len() {
        0 => Err(ConnectorError::Query("nothing to export".into())),
        1 => {
            let s = statements.remove(0);
            check_read_only(driver, &s).map_err(|_| {
                ConnectorError::ReadOnly(
                    "only a query that reads (SELECT, WITH, SHOW, …) can be exported".into(),
                )
            })?;
            Ok(s)
        }
        n => Err(ConnectorError::Query(format!(
            "export runs one query, and this script has {n} statements: select the one to export"
        ))),
    }
}

/// `SELECT * FROM` the object, qualified and quoted as its driver needs
/// (the same form the connectors' previews use).
pub fn select_all_sql(driver: Driver, object: &ObjectPath) -> String {
    let target = driver.sql().table(
        &object.database,
        object.schema.as_deref().unwrap_or_default(),
        &object.name,
    );
    format!("SELECT * FROM {target}")
}

/// Write the full result of one query to `dest` as CSV or JSON Lines,
/// streaming rows from the server to the file. Nothing is written when the
/// destination exists and `overwrite` is false; a failed or cancelled export
/// leaves any existing file untouched (see [`RowFileWriter`]). Formulas in
/// CSV text cells are neutralised (see [`export_query_with`]).
pub fn export_query(
    conn: &mut dyn Connector,
    database: Option<&str>,
    sql: &str,
    dest: &Path,
    format: ExportFormat,
    overwrite: bool,
) -> ConnectorResult<ExportOutcome> {
    export(
        conn,
        database,
        sql,
        dest,
        format,
        overwrite,
        ExportOptions::default(),
        false,
    )
}

/// [`export_query`] with explicit [`ExportOptions`].
pub fn export_query_with(
    conn: &mut dyn Connector,
    database: Option<&str>,
    sql: &str,
    dest: &Path,
    format: ExportFormat,
    overwrite: bool,
    options: ExportOptions,
) -> ConnectorResult<ExportOutcome> {
    export(conn, database, sql, dest, format, overwrite, options, false)
}

/// [`export_query`] through [`Connector::stream_query_read_only`]: the
/// database refuses changes the query makes, on a writable connection too.
pub fn export_query_read_only(
    conn: &mut dyn Connector,
    database: Option<&str>,
    sql: &str,
    dest: &Path,
    format: ExportFormat,
    overwrite: bool,
) -> ConnectorResult<ExportOutcome> {
    export(
        conn,
        database,
        sql,
        dest,
        format,
        overwrite,
        ExportOptions::default(),
        true,
    )
}

#[allow(clippy::too_many_arguments)]
fn export(
    conn: &mut dyn Connector,
    database: Option<&str>,
    sql: &str,
    dest: &Path,
    format: ExportFormat,
    overwrite: bool,
    options: ExportOptions,
    read_only: bool,
) -> ConnectorResult<ExportOutcome> {
    single_query(conn.driver(), sql)?;
    let Some(mut writer) = RowFileWriter::create_with(dest, format, overwrite, options)? else {
        return Ok(not_written(dest));
    };
    struct Sink<'a>(&'a mut RowFileWriter);
    impl RowSink for Sink<'_> {
        fn columns(&mut self, columns: &[ColumnMeta]) -> ConnectorResult<()> {
            Ok(self.0.columns(columns)?)
        }
        fn row(&mut self, row: &[Option<String>]) -> ConnectorResult<()> {
            Ok(self.0.row(row)?)
        }
    }
    if read_only {
        conn.stream_query_read_only(database, sql, &mut Sink(&mut writer))?;
    } else {
        conn.stream_query(database, sql, &mut Sink(&mut writer))?;
    }
    Ok(writer.finish()?)
}

/// Refuse when the network policy (offline mode, database connections off)
/// does not allow opening a connection to a database server now. Checked
/// before every new network connection a server connector makes: the first
/// one, one per extra database, and the one that cancels a query.
pub(crate) fn check_network(policy: &NetworkPolicy) -> ConnectorResult<()> {
    policy
        .check(NetworkPurpose::UserDatabaseConnection)
        .map_err(|e| ConnectorError::NetworkBlocked(e.to_string()))
}

/// Open a connection. Remote drivers consult the network policy first.
pub fn connect(
    config: &ConnectionConfig,
    password: &Password,
    policy: &NetworkPolicy,
) -> ConnectorResult<Box<dyn Connector>> {
    config.validate()?;
    if !config.driver.is_file_based() {
        check_network(policy)?;
    }
    tracing::info!(
        driver = config.driver.token(),
        read_only = config.read_only,
        "opening database connection"
    );
    config.driver.adapter.connect(config, password, policy)
}

/// Run `execute_script` with the configured query timeout: when it elapses,
/// the query is cancelled through the connection's cancel handle.
pub fn execute_with_timeout(
    conn: &mut dyn Connector,
    database: Option<&str>,
    sql: &str,
    max_rows: usize,
    timeout_secs: u32,
) -> ConnectorResult<QueryOutcome> {
    if timeout_secs == 0 {
        return conn.execute_script(database, sql, max_rows);
    }
    let watchdog = util::Watchdog::start(
        conn.cancel_handle(),
        Duration::from_secs(u64::from(timeout_secs)),
    );
    let result = conn.execute_script(database, sql, max_rows);
    if watchdog.finish() {
        // Some engines end an interrupted statement without an error (MySQL's
        // SLEEP() returns 1); once the deadline fired the result is partial.
        return Err(ConnectorError::Timeout(timeout_secs));
    }
    result
}

// ---- read-only guard ------------------------------------------------------------

/// Client-side check for read-only connections: only statements that read
/// are sent. The server-side protection (read-only transactions or open
/// modes) remains in force; this guard additionally keeps session settings
/// that could lift it (`SET`, `BEGIN`, …) from being sent at all.
pub fn check_read_only(driver: Driver, statement: &str) -> ConnectorResult<()> {
    // The rules belong to how the engine reads SQL, so engines that share a
    // dialect share them.
    let dialect = driver.dialect();
    let kw = leading_keyword_in(statement, dialect);
    let allowed = matches!(
        kw.as_str(),
        "select" | "with" | "values" | "table" | "show" | "explain" | "describe" | "desc"
    ) || (kw == "pragma" && dialect == Dialect::Sqlite)
        || (kw == "from" && dialect == Dialect::DuckDb);
    if !allowed {
        return Err(ConnectorError::ReadOnly(format!(
            "this connection is read-only: {} statements are not allowed",
            if kw.is_empty() {
                "these".to_string()
            } else {
                kw.to_uppercase()
            }
        )));
    }
    if dialect == Dialect::MySql {
        // OUTFILE or DUMPFILE anywhere in the text, whatever comments, quotes
        // or spaces surround it: where it is code depends on the server
        // (`/*!…*/` and MariaDB's `/*M!…*/` run; NO_BACKSLASH_ESCAPES and
        // ANSI_QUOTES move where strings end), so text that could be the
        // clause is refused even inside a string or a comment.
        let lowered = statement.to_ascii_lowercase();
        if lowered.contains("outfile") || lowered.contains("dumpfile") {
            return Err(ConnectorError::ReadOnly(
                "this connection is read-only: SELECT … INTO OUTFILE/DUMPFILE is not allowed"
                    .into(),
            ));
        }
    }
    if dialect == Dialect::Postgres
        && let Some(name) = postgres_outside_effect(statement)
    {
        return Err(ConnectorError::ReadOnly(format!(
            "this connection is read-only: {name} acts outside the read-only transaction and is \
             not allowed"
        )));
    }
    if dialect == Dialect::DuckDb {
        hds_file_engine::analytics::check_statement_allowed(statement)?;
    }
    Ok(())
}

/// The kinds (`DROP`, `DELETE`, …) of the statements in `sql` that drop,
/// empty or change data or structure, sorted and without repeats; empty
/// when there are none. SQL Studio asks for confirmation before it runs such
/// statements on a writable connection (HDS-081).
///
/// The text is read with the lexical rules of every engine (DuckDB,
/// PostgreSQL, MySQL/MariaDB, SQLite) and the kinds of all readings are
/// kept, so a statement that the editor's reading, or one engine's, would
/// take for a comment or a string is still found. A statement counts by its
/// first keyword (inside MySQL's `/*!…*/` code too); a `WITH` by the
/// data-changing keyword it holds, and `EXPLAIN ANALYZE`, which runs its
/// statement, by the statement it explains.
pub fn destructive_kinds(sql: &str) -> Vec<String> {
    destructive_kinds_for(sql, None)
}

/// [`destructive_kinds`] for text that `driver` will run: its own reading
/// is added to the common ones when it is not one of them.
pub fn destructive_kinds_for(sql: &str, driver: Option<Driver>) -> Vec<String> {
    use hds_file_engine::sql_text::words_in;
    const DESTRUCTIVE: &[&str] = &[
        "delete", "drop", "truncate", "alter", "update", "rename", "grant", "revoke", "merge",
        "replace",
    ];
    const CHANGES: &[&str] = &["delete", "update", "merge"];
    let mut kinds: Vec<String> = Vec::new();
    let own = driver
        .map(Driver::dialect)
        .filter(|d| !Dialect::COMMON.contains(d));
    for dialect in Dialect::COMMON.into_iter().chain(own) {
        for stmt in split_statements_in(sql, dialect) {
            let words = words_in(&stmt, dialect);
            let mut first = leading_keyword_in(&stmt, dialect);
            if first.is_empty() {
                // MySQL's `/*!…*/` code: its first word.
                first = words.first().cloned().unwrap_or_default();
            }
            let find = |list: &[&str]| words.iter().find(|w| list.contains(&w.as_str())).cloned();
            let kind = match first.as_str() {
                k if DESTRUCTIVE.contains(&k) => Some(k.to_string()),
                "with" => find(CHANGES),
                "explain" if words.iter().any(|w| w == "analyze" || w == "analyse") => {
                    find(DESTRUCTIVE)
                }
                _ => None,
            };
            kinds.extend(kind.map(|k| k.to_ascii_uppercase()));
        }
    }
    kinds.sort();
    kinds.dedup();
    kinds
}

/// PostgreSQL functions whose effects a read-only transaction does not
/// cover: other sessions (dblink opens one that can write), other backends,
/// session-level locks that outlive the transaction, files on the server,
/// the server's configuration, and functions that run SQL given as text.
/// `true` marks a prefix (`pg_advisory_lock`, `pg_advisory_unlock_all`, …).
const PG_OUTSIDE_EFFECTS: &[(&str, bool)] = &[
    ("dblink", false),
    ("dblink_", true),
    ("pg_terminate_backend", false),
    ("pg_cancel_backend", false),
    ("pg_signal_backend", false),
    ("pg_reload_conf", false),
    ("pg_rotate_logfile", false),
    ("pg_log_backend_memory_contexts", false),
    ("pg_advisory_", true),
    ("pg_try_advisory_", true),
    ("lo_import", false),
    ("lo_export", false),
    ("lo_unlink", false),
    ("lo_create", false),
    ("lo_creat", false),
    ("lo_from_bytea", false),
    ("lo_put", false),
    ("lo_truncate", false),
    ("lo_truncate64", false),
    ("pg_file_", true),
    ("pg_logical_emit_message", false),
    ("pg_create_restore_point", false),
    ("pg_switch_wal", false),
    ("pg_promote", false),
    ("pg_backup_start", false),
    ("pg_backup_stop", false),
    ("pg_start_backup", false),
    ("pg_stop_backup", false),
    ("pg_create_physical_replication_slot", false),
    ("pg_create_logical_replication_slot", false),
    ("pg_drop_replication_slot", false),
    ("pg_copy_physical_replication_slot", false),
    ("pg_copy_logical_replication_slot", false),
    ("pg_replication_origin_", true),
    ("pg_stat_reset", true),
    ("pg_import_system_collations", false),
    ("pg_logical_slot_get_", true),
    ("pg_replication_slot_advance", false),
    ("pg_wal_replay_pause", false),
    ("pg_wal_replay_resume", false),
    ("pg_log_standby_snapshot", false),
    // Reaches other sessions; allowed in a read-only transaction.
    ("pg_notify", false),
    ("set_config", false),
    // Functions that run SQL given as text: inside it, escapes (`E'\x64…'`,
    // `U&'…'`) can spell any name of this list unseen.
    ("query_to_xml", true),
    ("ts_stat", false),
    ("ts_rewrite", false),
    ("crosstab", true),
    ("connectby", false),
    ("xpath_table", false),
];

/// The first function of [`PG_OUTSIDE_EFFECTS`] that `statement` names, as
/// a whole name anywhere in the text (also inside strings and quoted names,
/// so neither a lexical trick nor SQL given as text hides it), or a note
/// that a `U&"…"` name, whose escapes can spell any name, is not allowed.
///
/// A list cannot know every such function (one a database administrator
/// wrote, or one of an extension): the real protection is a database role
/// that may only read, which `docs/architecture/security.md` recommends.
fn postgres_outside_effect(statement: &str) -> Option<String> {
    let lowered = statement.to_ascii_lowercase();
    let bytes = lowered.as_bytes();
    let name_byte = |b: u8| b.is_ascii_alphanumeric() || b == b'_' || b == b'$' || b >= 0x80;
    for &(name, prefix) in PG_OUTSIDE_EFFECTS {
        for (at, _) in lowered.match_indices(name) {
            let before_ok = at == 0 || !name_byte(bytes[at - 1]);
            let after = at + name.len();
            let after_ok = prefix || after == bytes.len() || !name_byte(bytes[after]);
            if before_ok && after_ok {
                return Some(name.trim_end_matches('_').to_string());
            }
        }
    }
    lowered
        .contains("u&\"")
        .then(|| "a U&\"…\" name".to_string())
}

/// Shared check of [`Connector::describe_many`]: it says of every table what
/// [`Connector::describe`] says, in the order asked, and a table that does
/// not exist has its own error. Returns what was described.
#[cfg(test)]
pub(crate) fn check_describe_many(
    c: &mut dyn Connector,
    database: &str,
    schema: Option<&str>,
    names: &[&str],
) -> Vec<TableDetails> {
    let mut asked: Vec<String> = names.iter().map(|n| n.to_string()).collect();
    asked.insert(1, "no such table".into());
    let many = c
        .describe_many(database, schema, &asked)
        .expect("describe_many");
    assert!(many.iter().map(|t| &t.name).eq(&asked), "order kept");
    let mut out = Vec::new();
    for table in many {
        let one = c.describe(&ObjectPath {
            database: database.into(),
            schema: schema.map(str::to_string),
            name: table.name.clone(),
        });
        match (table.result, one) {
            (Ok(many), Ok(one)) => {
                assert_eq!(many.ddl, None, "{}", table.name);
                assert_eq!(many, TableDetails { ddl: None, ..one }, "{}", table.name);
                out.push(many);
            }
            (Err(many), Err(one)) => {
                assert_eq!(table.name, "no such table", "{many}");
                assert_eq!(many.to_string(), one.to_string());
            }
            (many, one) => panic!("{}: {many:?} but {one:?}", table.name),
        }
    }
    assert_eq!(out.len(), names.len());
    assert!(
        c.describe_many(database, schema, &[])
            .expect("none")
            .is_empty()
    );
    out
}

/// HDS-165 with a real driver: decimals come into Data Preparation with
/// every digit. Creates and drops `table`.
#[cfg(test)]
pub(crate) fn check_decimals_are_kept(
    c: &mut dyn Connector,
    database: Option<&str>,
    table: &str,
    decimal: &str,
) {
    use hds_file_engine::analytics::AnalyticsSession;
    use hds_file_engine::stage::Stager;
    struct Sink<'a, 'b>(&'a mut Stager<'b>);
    impl RowSink for Sink<'_, '_> {
        fn columns(&mut self, columns: &[ColumnMeta]) -> ConnectorResult<()> {
            Ok(self.0.columns(columns)?)
        }
        fn row(&mut self, row: &[Option<String>]) -> ConnectorResult<()> {
            Ok(self.0.row(row)?)
        }
    }
    // 30 digits.
    let long = "12345678901234567890.1234567899";
    c.execute_script(
        database,
        &format!(
            "DROP TABLE IF EXISTS {table}; CREATE TABLE {table} (id INT, amount {decimal}); \
             INSERT INTO {table} VALUES (1, {long}), (2, 0.5), (3, NULL)"
        ),
        1,
    )
    .expect("create");
    let session = AnalyticsSession::new().expect("session");
    let mut stager = session.stage("t");
    c.stream_query(
        database,
        &format!("SELECT * FROM {table}"),
        &mut Sink(&mut stager),
    )
    .expect("read");
    let out = stager.finish("v1").expect("stage");
    assert!(out.text_columns.is_empty(), "{:?}", out.text_columns);
    let rows = session
        .run(
            "SELECT typeof(amount), amount::VARCHAR, (amount * 2)::VARCHAR \
             FROM hds_stage_t ORDER BY id",
            10,
        )
        .expect("query")
        .result
        .rows;
    assert!(
        rows[0][0]
            .as_deref()
            .is_some_and(|t| t.starts_with("DECIMAL(")),
        "{rows:?}"
    );
    assert_eq!(rows[0][1].as_deref(), Some(long));
    assert_eq!(
        rows[0][2].as_deref(),
        Some("24691357802469135780.2469135798")
    );
    assert_eq!(rows[2][1], None);
    c.execute_script(database, &format!("DROP TABLE {table}"), 1)
        .expect("drop");
}

/// A result cut at the row limit costs nothing but its other rows: a
/// statement that changes data and returns rows has changed all of it, and a
/// transaction the person has open still commits. Creates and drops `table`.
#[cfg(test)]
pub(crate) fn check_cut_off_keeps_changes(c: &mut dyn Connector, table: &str, returning: bool) {
    let mut run = |sql: String| {
        c.execute_script(None, &sql, 10)
            .unwrap_or_else(|e| panic!("{sql:.80}: {e}"))
    };
    let count = |out: QueryOutcome| out.result.rows[0][0].clone().expect("count");
    // More than what a server can have sent before the limit is noticed.
    let pad = "x".repeat(400);
    let seed: Vec<String> = (0..300).map(|i| format!("({i}, '{pad}')")).collect();
    run(format!(
        "DROP TABLE IF EXISTS {table}; CREATE TABLE {table} (id INT, pad VARCHAR(400)); \
         INSERT INTO {table} VALUES {}",
        seed.join(", ")
    ));
    let many = format!("SELECT a.id, b.pad FROM {table} a, {table} b");
    if returning {
        let out = run(format!("INSERT INTO {table} {many} RETURNING id, pad"));
        assert!(out.truncated);
        assert_eq!(out.result.rows.len(), 10);
        assert_eq!(count(run(format!("SELECT count(*) FROM {table}"))), "90300");
        let out = run(format!("DELETE FROM {table} RETURNING id, pad"));
        assert!(out.truncated);
        assert_eq!(count(run(format!("SELECT count(*) FROM {table}"))), "0");
        run(format!("INSERT INTO {table} VALUES {}", seed.join(", ")));
    }
    let before: u64 = count(run(format!("SELECT count(*) FROM {table}")))
        .parse()
        .expect("number");
    run("BEGIN".into());
    run(format!("INSERT INTO {table} VALUES (-1, 'kept')"));
    assert!(run(many).truncated);
    if returning {
        let changed = run(format!(
            "INSERT INTO {table} SELECT -id - 10, pad FROM {table} WHERE id >= 0 RETURNING id, pad"
        ));
        assert!(changed.truncated);
        run(format!("DELETE FROM {table} WHERE id <= -10"));
    }
    run(format!("INSERT INTO {table} VALUES (-2, 'kept')"));
    run("COMMIT".into());
    let after = count(run(format!("SELECT count(*) FROM {table}")));
    assert_eq!(after, (before + 2).to_string());
    run(format!("DROP TABLE {table}"));
}

/// Shared check of [`export_query`] for every driver's tests. `table` must
/// exist, be empty and have the columns `id INT, name VARCHAR(40), note
/// VARCHAR(40) NULL`.
#[cfg(test)]
pub(crate) fn check_export(c: &mut dyn Connector, database: Option<&str>, table: &str) {
    const N: u64 = 1500;
    let values: Vec<String> = (1..=N)
        .map(|i| {
            let note = if i % 2 == 0 {
                "NULL".to_string()
            } else {
                format!("'n{i}'")
            };
            format!("({i}, 'name, \"{i}\"', {note})")
        })
        .collect();
    c.execute_script(
        database,
        &format!("INSERT INTO {table} VALUES {}", values.join(",")),
        1,
    )
    .expect("insert");
    let dir = tempfile::tempdir().expect("tmp");
    let query = format!("SELECT id, name, note FROM {table} ORDER BY id");

    let csv = dir.path().join("out.csv");
    let out = export_query(c, database, &query, &csv, ExportFormat::Csv, false).expect("csv");
    assert!(out.written && out.rows == N, "{out:?}");
    let text = std::fs::read_to_string(&csv).expect("read csv");
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines.len() as u64, N + 1);
    assert_eq!(lines[0], "id,name,note");
    assert_eq!(lines[1], "1,\"name, \"\"1\"\"\",n1");
    assert_eq!(lines[2], "2,\"name, \"\"2\"\"\",");

    let jsonl = dir.path().join("out.jsonl");
    let out =
        export_query(c, database, &query, &jsonl, ExportFormat::JsonLines, false).expect("jsonl");
    assert_eq!(out.rows, N);
    let text = std::fs::read_to_string(&jsonl).expect("read jsonl");
    let first: Vec<serde_json::Value> = text
        .lines()
        .take(2)
        .map(|l| serde_json::from_str(l).expect("json line"))
        .collect();
    assert_eq!(
        first[0],
        serde_json::json!({"id": 1, "name": "name, \"1\"", "note": "n1"})
    );
    assert_eq!(
        first[1],
        serde_json::json!({"id": 2, "name": "name, \"2\"", "note": null})
    );

    // An existing file is kept unless overwrite was confirmed.
    let again = export_query(c, database, &query, &csv, ExportFormat::Csv, false).expect("again");
    assert!(again.already_exists && !again.written);

    // An empty result still writes the header.
    let empty = dir.path().join("empty.csv");
    let q = format!("SELECT id, name FROM {table} WHERE id < 0");
    assert_eq!(
        export_query(c, database, &q, &empty, ExportFormat::Csv, false)
            .expect("empty")
            .rows,
        0
    );
    assert_eq!(
        std::fs::read_to_string(&empty).expect("read").trim(),
        "id,name"
    );

    // Only one query that reads is exported; nothing else is run.
    let refused = dir.path().join("refused.csv");
    let delete = format!("DELETE FROM {table}");
    assert!(matches!(
        export_query(c, database, &delete, &refused, ExportFormat::Csv, false),
        Err(ConnectorError::ReadOnly(_))
    ));
    let two = format!("{query}; {query}");
    assert!(matches!(
        export_query(c, database, &two, &refused, ExportFormat::Csv, false),
        Err(ConnectorError::Query(_))
    ));
    assert!(!refused.exists());

    // A whole table, addressed as the navigator shows it.
    let current = c.server_info().expect("info").current_database;
    let object = ObjectPath {
        database: current,
        schema: None,
        name: table.to_string(),
    };
    struct Count(u64);
    impl RowSink for Count {
        fn columns(&mut self, _: &[ColumnMeta]) -> ConnectorResult<()> {
            Ok(())
        }
        fn row(&mut self, _: &[Option<String>]) -> ConnectorResult<()> {
            self.0 += 1;
            Ok(())
        }
    }
    let mut count = Count(0);
    let sql = select_all_sql(c.driver(), &object);
    assert_eq!(
        c.stream_query(database, &sql, &mut count)
            .expect("whole table"),
        N
    );
    assert_eq!(count.0, N);

    // A sink that fails part-way stops the query, and the connection stays usable.
    struct Failing(u32);
    impl RowSink for Failing {
        fn columns(&mut self, _: &[ColumnMeta]) -> ConnectorResult<()> {
            Ok(())
        }
        fn row(&mut self, _: &[Option<String>]) -> ConnectorResult<()> {
            self.0 += 1;
            if self.0 > 10 {
                Err(ConnectorError::Query("disk full".into()))
            } else {
                Ok(())
            }
        }
    }
    let e = c
        .stream_query(database, &query, &mut Failing(0))
        .expect_err("sink error");
    assert!(e.to_string().contains("disk full"), "{e}");
    let count = c
        .execute_script(database, &format!("SELECT COUNT(*) FROM {table}"), 1)
        .expect("still usable");
    assert_eq!(
        count.result.rows[0][0].as_deref(),
        Some(N.to_string().as_str())
    );

    // Streamed values are whole: long text and binary values are not
    // shortened as they are for display (HDS-058).
    let (long, blob) = match c.driver().dialect() {
        Dialect::Sqlite => (
            "replace(hex(zeroblob(2500)), '00', 'xx')",
            "x'abababababababababababababababababababababababababababababababababababababababab'",
        ),
        Dialect::Postgres => ("repeat('x', 5000)", "decode(repeat('ab', 40), 'hex')"),
        Dialect::MySql => ("REPEAT('x', 5000)", "UNHEX(REPEAT('AB', 40))"),
        Dialect::DuckDb => ("repeat('x', 5000)", "unhex(repeat('ab', 40))"),
    };
    struct Keep(Vec<Vec<Option<String>>>);
    impl RowSink for Keep {
        fn columns(&mut self, _: &[ColumnMeta]) -> ConnectorResult<()> {
            Ok(())
        }
        fn row(&mut self, row: &[Option<String>]) -> ConnectorResult<()> {
            self.0.push(row.to_vec());
            Ok(())
        }
    }
    let sql = format!("SELECT {long} AS long_text, {blob} AS bytes");
    let mut kept = Keep(Vec::new());
    c.stream_query(database, &sql, &mut kept)
        .expect("long values");
    let row = &kept.0[0];
    assert_eq!(row[0].as_deref(), Some("x".repeat(5000).as_str()));
    let bytes = row[1].as_deref().expect("bytes").to_ascii_lowercase();
    assert!(
        bytes.contains(&"ab".repeat(40)) && !bytes.contains('…'),
        "{bytes}"
    );
    let long_csv = dir.path().join("long.csv");
    export_query(c, database, &sql, &long_csv, ExportFormat::Csv, false).expect("long csv");
    assert!(
        std::fs::read_to_string(&long_csv)
            .expect("read")
            .contains(&"x".repeat(5000))
    );

    // Text a spreadsheet would run as a formula gets a leading `'` in CSV;
    // the number in the integer column does not (HDS-091, F60).
    c.execute_script(
        database,
        &format!("INSERT INTO {table} VALUES (-1, '=HYPERLINK(\"x\")', '-5')"),
        1,
    )
    .expect("insert");
    let q = format!("SELECT id, name, note FROM {table} WHERE id < 0");
    let safe = dir.path().join("formula.csv");
    export_query(c, database, &q, &safe, ExportFormat::Csv, false).expect("formula csv");
    assert_eq!(
        std::fs::read_to_string(&safe).expect("read"),
        "id,name,note\n-1,\"'=HYPERLINK(\"\"x\"\")\",'-5\n"
    );
    let raw = dir.path().join("raw.csv");
    export_query_with(
        c,
        database,
        &q,
        &raw,
        ExportFormat::Csv,
        false,
        ExportOptions::RAW,
    )
    .expect("raw csv");
    assert_eq!(
        std::fs::read_to_string(&raw).expect("read"),
        "id,name,note\n-1,\"=HYPERLINK(\"\"x\"\")\",-5\n"
    );
    // The table is left as it was given: callers count its rows after.
    c.execute_script(database, &format!("DELETE FROM {table} WHERE id < 0"), 1)
        .expect("delete");
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Structures kept by an older version have fewer fields.
    #[test]
    fn older_metadata_is_read() {
        let c: ColumnInfo = serde_json::from_str(
            r#"{"name":"id","data_type":"int","nullable":false,"default_value":null,"primary_key":true}"#,
        )
        .expect("column");
        assert_eq!((c.identity, c.comment.as_str()), (None, ""));
        let k: ConstraintInfo = serde_json::from_str(
            r#"{"name":"k","kind":"unique","columns":["id"],"referenced_table":null,"referenced_columns":[],"definition":""}"#,
        )
        .expect("constraint");
        assert!(
            k.enforced,
            "a constraint is enforced unless it says otherwise"
        );
        assert_eq!(
            k,
            ConstraintInfo::new("k", ConstraintKind::Unique, vec!["id".into()])
        );
    }

    /// HDS-021: the password buffer, and that of every clone, is a `Zeroizing`
    /// buffer, so it is overwritten when dropped.
    #[test]
    fn password_buffers_are_zeroed_on_drop() {
        fn zeroed_on_drop<T: zeroize::ZeroizeOnDrop>(_: &T) {}
        let password = Password::new("s3cret");
        let copy = password.clone();
        zeroed_on_drop(&password.0);
        zeroed_on_drop(&copy.0);
        assert_eq!(copy.expose(), "s3cret");
        // What the drop does: the clone's buffer is wiped, the original keeps its own.
        let mut wiped = copy.0.clone();
        zeroize::Zeroize::zeroize(&mut *wiped);
        assert!(wiped.is_empty());
        assert_eq!(password.expose(), "s3cret");
        assert_eq!(Password::default().expose(), "");
    }

    #[test]
    fn password_is_redacted() {
        assert_eq!(
            format!("{:?}", Password::new("s3cret")),
            "Password(<redacted>)"
        );
    }

    #[test]
    fn explain_wraps_one_plannable_statement() {
        assert_eq!(
            Driver::Postgres.explain_sql("  SELECT 1 ; ").as_deref(),
            Some("EXPLAIN SELECT 1")
        );
        assert_eq!(
            Driver::Sqlite
                .explain_sql("-- c\nDELETE FROM t WHERE a = ';'")
                .as_deref(),
            Some("EXPLAIN QUERY PLAN -- c\nDELETE FROM t WHERE a = ';'")
        );
        assert_eq!(
            Driver::DuckDb.explain_sql("FROM t").as_deref(),
            Some("EXPLAIN FROM t")
        );
        assert!(Driver::Postgres.explain_sql("FROM t").is_none());
        assert!(Driver::Sqlite.explain_sql("TABLE t").is_none());
        assert!(Driver::MySql.explain_sql("SELECT 1; SELECT 2").is_none());
        assert!(Driver::MySql.explain_sql("DROP TABLE t").is_none());
        assert!(
            Driver::Postgres
                .explain_sql("EXPLAIN ANALYZE SELECT 1")
                .is_none()
        );
        assert!(Driver::DuckDb.explain_sql("   ").is_none());
    }

    #[test]
    fn read_only_guard_allows_reads_only() {
        for ok in [
            "SELECT 1",
            "  with x as (select 1) select * from x",
            "(SELECT 1)",
            "show tables",
            "EXPLAIN SELECT 1",
        ] {
            assert!(check_read_only(Driver::Postgres, ok).is_ok(), "{ok}");
        }
        for bad in [
            "INSERT INTO t VALUES (1)",
            "set default_transaction_read_only = off",
            "BEGIN",
            "drop table t",
            "COPY t TO '/tmp/x'",
            "",
        ] {
            assert!(
                matches!(
                    check_read_only(Driver::Postgres, bad),
                    Err(ConnectorError::ReadOnly(_))
                ),
                "{bad}"
            );
        }
        assert!(check_read_only(Driver::MySql, "SELECT * FROM t INTO OUTFILE '/tmp/x'").is_err());
        assert!(check_read_only(Driver::Sqlite, "PRAGMA table_info(t)").is_ok());
        assert!(check_read_only(Driver::Postgres, "PRAGMA x").is_err());
    }

    /// F18/F53: OUTFILE and DUMPFILE are refused wherever they appear,
    /// whatever the server's SQL mode makes of the quotes around them.
    #[test]
    fn read_only_mysql_refuses_server_file_writes_in_any_spelling() {
        for driver in [Driver::MySql, Driver::MariaDb] {
            for bad in [
                "SELECT 'payload' /*M! INTO DUMPFILE '/var/lib/mysql/x' */",
                "SELECT 'payload' /*M!100100 INTO OUTFILE '/tmp/x' */",
                "SELECT 1 /*!50000 INTO OUTFILE '/tmp/x' */",
                "SELECT '\\' INTO OUTFILE '/tmp/x' -- '",
                "SELECT \"\\\" INTO DumpFile '/tmp/x' -- \"",
                "SELECT 1 INTO/**/OUTFILE '/tmp/x'",
            ] {
                assert!(
                    matches!(
                        check_read_only(driver, bad),
                        Err(ConnectorError::ReadOnly(_))
                    ),
                    "{driver:?}: {bad}"
                );
            }
            assert!(check_read_only(driver, "SELECT 'a' AS x, 2 INTO @v").is_ok());
        }
    }

    /// F59: on PostgreSQL a SELECT may call functions whose effects the
    /// read-only transaction does not cover; known ones are refused.
    /// F11: whichever engine reads the text, a statement that changes data
    /// or structure is found, also where the editor's own reading (or
    /// another engine's) takes it for a comment or a string.
    #[test]
    fn destructive_kinds_are_found_with_every_engines_rules() {
        for (sql, kind) in [
            ("DROP TABLE t", "DROP"),
            ("  -- note\n/* c */ delete from t", "DELETE"),
            // DuckDB and PostgreSQL end -- comments at a carriage return.
            (
                "SELECT count(*) FROM orders -- totals\r; DROP TABLE orders",
                "DROP",
            ),
            // MySQL: a backslash escapes the quote, so the string ends later.
            ("SELECT 'x\\''; DELETE FROM orders; -- '", "DELETE"),
            // MySQL has no dollar quotes: $a$ is a name there.
            ("SELECT $a$; DROP TABLE t; $a$", "DROP"),
            // PostgreSQL and DuckDB have no backtick names.
            ("SELECT `; TRUNCATE t; `", "TRUNCATE"),
            // MySQL and MariaDB run executable comments.
            ("/*!50000 DROP TABLE t */", "DROP"),
            ("SELECT 1 /*M! ; DROP TABLE t */", "DROP"),
            (
                "WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d",
                "DELETE",
            ),
            ("WITH x AS (SELECT 1) UPDATE t SET a = 1", "UPDATE"),
            ("EXPLAIN ANALYZE DELETE FROM t", "DELETE"),
            ("explain (analyze) update t set a = 1", "UPDATE"),
            ("ALTER TABLE t ADD COLUMN c INT", "ALTER"),
            ("GRANT ALL ON t TO u", "GRANT"),
            ("REPLACE INTO t VALUES (1)", "REPLACE"),
        ] {
            let kinds = destructive_kinds(sql);
            assert!(
                kinds.iter().any(|k| k == kind),
                "{sql:?}: {kinds:?} lacks {kind}"
            );
        }
        for sql in [
            "SELECT 1; select 2",
            "SELECT * FROM deleted_rows",
            "SELECT 'DROP TABLE t'",
            "SELECT replace(name, 'a', 'b') FROM t",
            "INSERT INTO t VALUES (1)",
            "CREATE TABLE t (a INT)",
            "WITH x AS (SELECT 1) SELECT * FROM x",
            "EXPLAIN DELETE FROM t",
            "-- drop it later\nSELECT 1",
            "/* DROP TABLE t; */ SELECT 1",
        ] {
            assert_eq!(destructive_kinds(sql), Vec::<String>::new(), "{sql}");
        }
        assert_eq!(
            destructive_kinds("delete from a; DROP TABLE b; delete from c"),
            vec!["DELETE".to_string(), "DROP".to_string()]
        );
    }

    #[test]
    fn read_only_postgres_refuses_functions_with_outside_effects() {
        for bad in [
            "SELECT dblink_exec('dbname=prod', 'DELETE FROM customers')",
            "SELECT * FROM public.dblink('dbname=prod', 'SELECT 1') AS t(a int)",
            "SELECT \"dblink_exec\"('a', 'b')",
            "SELECT U&\"\\0064blink_exec\"('a', 'b')",
            "select u&\"d\\006Clink\"('a', 'b')",
            "SELECT pg_terminate_backend(pid) FROM pg_stat_activity",
            "SELECT pg_cancel_backend(1)",
            "SELECT pg_advisory_lock(1)",
            "SELECT pg_try_advisory_lock_shared(1)",
            "SELECT lo_export(1234, '/tmp/x')",
            "SELECT pg_reload_conf()",
            "SELECT set_config('search_path', 'x', false)",
            "SELECT * FROM query_to_xml('SELECT 1', true, true, '')",
            "SELECT * FROM ts_stat('SELECT 1')",
            "WITH x AS (SELECT pg_advisory_lock(1)) SELECT * FROM x",
            // ts_rewrite runs the SELECT given as text, whose escapes can
            // spell any name.
            "SELECT ts_rewrite('a'::tsquery, E'SELECT \\x64blink_exec(''dbname=prod'',''DELETE FROM \
             customers'')::text::tsquery, ''a''::tsquery')",
            "SELECT ts_rewrite('a & b'::tsquery, 'SELECT t, s FROM aliases')",
            "SELECT * FROM crosstab('SELECT 1, 2, 3') AS ct(a int, b int)",
            "SELECT * FROM crosstab3('SELECT 1, 2, 3')",
            "SELECT * FROM connectby('t', 'id', 'parent', '1', 0) AS c(id int, p int, l int)",
            "SELECT * FROM xpath_table('id', 'doc', 't', '/a', 'true') AS x(id int, a text)",
            "SELECT pg_notify('jobs', 'run')",
            "SELECT * FROM pg_logical_slot_get_changes('s', NULL, NULL)",
            "SELECT * FROM pg_logical_slot_get_binary_changes('s', NULL, NULL)",
            "SELECT pg_replication_slot_advance('s', '0/0')",
            "SELECT pg_wal_replay_pause()",
            "SELECT pg_wal_replay_resume()",
            "SELECT pg_log_standby_snapshot()",
        ] {
            assert!(
                matches!(
                    check_read_only(Driver::Postgres, bad),
                    Err(ConnectorError::ReadOnly(_))
                ),
                "{bad}"
            );
        }
        for ok in [
            "SELECT hello_world, solo_x, blob_export FROM t",
            "SELECT 1 AS dblinks_seen_count",
            "SELECT pg_size_pretty(pg_database_size(current_database()))",
        ] {
            assert!(check_read_only(Driver::Postgres, ok).is_ok(), "{ok}");
        }
        // The checks match names anywhere in the text, so they also refuse
        // reads that only mention such a name. Exports apply them on every
        // connection, writable ones too (docs/architecture/security.md).
        for (driver, sql) in [
            (
                Driver::Postgres,
                "SELECT dblink, set_config FROM settings_log",
            ),
            (Driver::Postgres, "SELECT 'U&\"x' AS note"),
            (Driver::MySql, "SELECT outfile_path FROM jobs"),
            (Driver::MariaDb, "SELECT 'dumpfile' AS word"),
        ] {
            assert!(check_read_only(driver, sql).is_err(), "{sql}");
            assert!(
                matches!(single_query(driver, sql), Err(ConnectorError::ReadOnly(_))),
                "{sql}"
            );
        }
    }

    #[test]
    fn validation_catches_incomplete_settings() {
        let mut c = ConnectionConfig::new(Driver::Postgres);
        assert!(c.validate().is_err()); // no user
        c.username = "me".into();
        assert!(c.validate().is_ok());
        let mut m = ConnectionConfig::new(Driver::MySql);
        m.username = "me".into();
        assert_eq!(
            m.tls.mode,
            TlsMode::VerifyFull,
            "certificates are checked by default"
        );
        assert!(m.validate().is_ok());
        m.tls.mode = TlsMode::Prefer;
        assert!(m.validate().is_err(), "MySQL does not offer TLS prefer");
        m.tls.mode = TlsMode::Require;
        assert!(m.validate().is_ok());
        m.tls.client_cert_path = "/c.pem".into();
        assert!(m.validate().is_err());
        assert!(ConnectionConfig::new(Driver::Sqlite).validate().is_err());
    }

    #[test]
    fn blocked_network_refuses_remote_but_not_files() {
        let policy = NetworkPolicy::new(hds_core::network::NetworkSettings {
            block_database_connections: true,
            ..Default::default()
        });
        let mut c = ConnectionConfig::new(Driver::Postgres);
        c.username = "me".into();
        // Nothing listens on this port; the policy must refuse before trying.
        c.port = 1;
        assert!(matches!(
            connect(&c, &Password::none(), &policy),
            Err(ConnectorError::NetworkBlocked(_))
        ));
        let d = tempfile::tempdir().expect("tmp");
        let mut f = ConnectionConfig::new(Driver::DuckDb);
        let file = d.path().join("x.duckdb");
        drop(duckdb::Connection::open(&file).expect("create"));
        f.file_path = file.display().to_string();
        assert!(connect(&f, &Password::none(), &policy).is_ok());
    }

    /// F19/F20: an imported or saved profile may not name a network share
    /// as its database file or TLS file. `//tmp/...` is a real file on
    /// Linux, so before the check the connection opened; on Windows the
    /// same `//host/share/...` is an SMB sign-in to `host`, and file
    /// drivers skip the network policy, so it happened even offline.
    #[test]
    fn database_and_tls_files_must_be_on_this_computer() {
        let policy = NetworkPolicy::default();
        let d = tempfile::tempdir().expect("tmp");
        let file = d.path().join("x.sqlite");
        drop(rusqlite::Connection::open(&file).expect("create"));
        let duck = d.path().join("x.duckdb");
        drop(duckdb::Connection::open(&duck).expect("create"));
        for (driver, path) in [(Driver::Sqlite, &file), (Driver::DuckDb, &duck)] {
            let mut c = ConnectionConfig::new(driver);
            c.file_path = if cfg!(windows) {
                format!("//./{}", path.display())
            } else {
                format!("/{}", path.display())
            };
            let e = c.validate().expect_err("network form");
            assert!(e.to_string().contains("only files on this computer"), "{e}");
            assert!(connect(&c, &Password::none(), &policy).is_err());
            for bad in [
                r"\\attacker.example\s\x.sqlite",
                r"\??\UNC\attacker.example\s\x.sqlite",
                r"\\?\UNC\attacker.example\s\x.sqlite",
            ] {
                c.file_path = bad.into();
                assert!(c.validate().is_err(), "{bad}");
            }
            c.file_path = path.display().to_string();
            c.validate().expect("local file");
            assert!(connect(&c, &Password::none(), &policy).is_ok());
        }
        let mut m = ConnectionConfig::new(Driver::Postgres);
        m.username = "me".into();
        m.tls.mode = TlsMode::VerifyFull;
        m.tls.ca_cert_path = r"\\attacker.example\s\ca.pem".into();
        assert!(m.validate().is_err(), "CA file on a share");
        m.tls.ca_cert_path = "/etc/ssl/ca.pem".into();
        m.validate().expect("local CA file");
        m.tls.client_cert_path = "//attacker.example/s/c.pem".into();
        m.tls.client_key_path = "/home/me/k.pem".into();
        assert!(m.validate().is_err(), "client certificate on a share");
        m.tls.client_cert_path = "/home/me/c.pem".into();
        m.tls.client_key_path = r"\??\UNC\attacker.example\s\k.pem".into();
        assert!(m.validate().is_err(), "client key on a share");
        m.tls.client_key_path = "/home/me/k.pem".into();
        m.validate().expect("local client files");
    }
}
