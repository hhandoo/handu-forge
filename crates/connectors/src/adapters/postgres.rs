//! PostgreSQL through `tokio-postgres` (rustls for TLS).
//!
//! Queries entered by the user run over the simple-query protocol, which
//! returns every value as text exactly as the server formats it, so all
//! types (numeric, arrays, ranges, json, intervals, …) display faithfully.
//! Column type names come from a `Describe` of the statement. Metadata
//! queries use bound parameters.

use crate::registry::Adapter;
use crate::util::{cell, describe_in_batches};
use crate::{
    CancelHandle, ColumnInfo, ColumnMeta, ConnectionConfig, Connector, ConnectorError,
    ConnectorResult, ConstraintInfo, ConstraintKind, DbObject, DescribedTable, Driver, Generated,
    Identity, IndexInfo, ObjectKind, ObjectPath, Password, QueryOutcome, RowSet, RowSink,
    ServerInfo, TableDetails, TlsMode, check_read_only, single_query,
};
use futures_util::{StreamExt, pin_mut};
use hds_core::NetworkPolicy;
use hds_file_engine::sql_text::{
    Dialect, is_row_returning, quote_ident, split_statements_in, words_in,
};
use parking_lot::Mutex;
use std::collections::HashMap;
use std::net::IpAddr;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::task::{Context, Poll, ready};
use std::time::{Duration, Instant};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::TcpStream;
use tokio::runtime::Runtime;
use tokio_postgres::error::SqlState;
use tokio_postgres::tls::MakeTlsConnect;
use tokio_postgres::{CancelToken, Client, Config, NoTls, SimpleQueryMessage, SimpleQueryStream};
use tokio_postgres_rustls::MakeRustlsConnect;

#[derive(Clone)]
enum Tls {
    None,
    Rustls(MakeRustlsConnect),
}

/// The address that a connection really uses. A name can lead to several
/// servers, and only this one knows the connection's queries.
#[derive(Clone, Debug, PartialEq)]
enum Address {
    Ip(IpAddr),
    /// The folder of the server's socket.
    #[cfg(unix)]
    Socket(std::path::PathBuf),
}

/// An open connection, and what it takes to stop its queries.
struct Session {
    client: Client,
    stop: StopRequest,
}

impl std::ops::Deref for Session {
    type Target = Client;

    fn deref(&self) -> &Client {
        &self.client
    }
}

/// Opens servers that speak the PostgreSQL protocol.
pub(crate) struct PostgresAdapter;

impl Adapter for PostgresAdapter {
    fn connect(
        &self,
        config: &ConnectionConfig,
        password: &Password,
        policy: &NetworkPolicy,
    ) -> ConnectorResult<Box<dyn Connector>> {
        Ok(Box::new(PgConnector::connect(
            config,
            password,
            policy.clone(),
        )?))
    }
}

pub(crate) struct PgConnector {
    driver: Driver,
    rt: Runtime,
    policy: NetworkPolicy,
    base: Config,
    /// As entered; `address` in [`StopRequest`] is what it led to.
    host: String,
    port: u16,
    tls: Tls,
    read_only: bool,
    default_db: String,
    /// `server_version_num`: 160004 is 16.4.
    version: i32,
    clients: HashMap<String, Session>,
    cancel: Arc<PgCancel>,
}

pub(crate) struct PgCancel {
    current: Mutex<Option<StopRequest>>,
    /// Held while a request to stop is on its way.
    sending: Mutex<()>,
    policy: NetworkPolicy,
}

impl CancelHandle for PgCancel {
    fn cancel(&self) -> ConnectorResult<()> {
        let _sending = self.sending.lock();
        let Some(stop) = self.current.lock().clone() else {
            return Ok(());
        };
        // Cancelling opens a new connection to the server.
        crate::check_network(&self.policy)?;
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|e| ConnectorError::Connect(e.to_string()))?;
        // Returns only when the server has passed the request on, so that it
        // cannot stop a statement that starts afterwards; `ensure` waits.
        match rt.block_on(stop.send()) {
            Ok(Passed::On) => Ok(()),
            Ok(Passed::Unconfirmed) => {
                tracing::debug!("the server did not confirm the request to stop a query");
                Ok(())
            }
            Err(e) => Err(ConnectorError::Connect(format!(
                "cancel request failed: {e}"
            ))),
        }
    }
}

fn map_err(e: tokio_postgres::Error) -> ConnectorError {
    if let Some(db) = e.as_db_error() {
        let code = db.code();
        if *code == SqlState::QUERY_CANCELED {
            return ConnectorError::Cancelled;
        }
        let mut msg = format!(
            "{}: {} (SQLSTATE {})",
            db.severity(),
            db.message(),
            code.code()
        );
        if let Some(d) = db.detail() {
            msg.push_str(&format!("\nDETAIL: {d}"));
        }
        if let Some(h) = db.hint() {
            msg.push_str(&format!("\nHINT: {h}"));
        }
        if let Some(tokio_postgres::error::ErrorPosition::Original(p)) = db.position() {
            msg.push_str(&format!("\nPOSITION: {p}"));
        }
        if *code == SqlState::INVALID_PASSWORD
            || *code == SqlState::INVALID_AUTHORIZATION_SPECIFICATION
        {
            return ConnectorError::Auth(db.message().to_string());
        }
        if *code == SqlState::READ_ONLY_SQL_TRANSACTION {
            return ConnectorError::ReadOnly(msg);
        }
        return ConnectorError::Query(msg);
    }
    if e.is_closed() {
        return ConnectorError::Disconnected(e.to_string());
    }
    let text = full_chain(&e);
    let lower = text.to_ascii_lowercase();
    if lower.contains("tls") || lower.contains("certificate") || lower.contains("ssl") {
        ConnectorError::Tls(text)
    } else {
        ConnectorError::Connect(text)
    }
}

fn full_chain(e: &dyn std::error::Error) -> String {
    let mut s = e.to_string();
    let mut src = e.source();
    while let Some(inner) = src {
        let t = inner.to_string();
        if !s.contains(&t) {
            s.push_str(": ");
            s.push_str(&t);
        }
        src = inner.source();
    }
    s
}

/// Connect to `host`, trying the addresses it leads to in their order, as
/// `tokio-postgres` does; but it does not tell which one it used.
async fn open(cfg: &Config, host: &str, port: u16, tls: &Tls) -> ConnectorResult<Session> {
    #[cfg(unix)]
    if host.starts_with('/') {
        return open_at(cfg, vec![Address::Socket(host.into())], host, port, tls).await;
    }
    let found = tokio::net::lookup_host((host, port))
        .await
        .map_err(|e| ConnectorError::Connect(format!("error connecting to server: {e}")))?;
    let addresses = found.map(|a| Address::Ip(a.ip())).collect();
    open_at(cfg, addresses, host, port, tls).await
}

async fn open_at(
    cfg: &Config,
    addresses: Vec<Address>,
    host: &str,
    port: u16,
    tls: &Tls,
) -> ConnectorResult<Session> {
    let mut last = None;
    for address in addresses {
        let mut cfg = cfg.clone();
        match &address {
            // The name stays in `cfg`, for the check of the certificate.
            Address::Ip(ip) => {
                cfg.hostaddr(*ip);
            }
            #[cfg(unix)]
            Address::Socket(_) => {}
        }
        match start(&cfg, tls).await {
            Ok(client) => {
                let stop = StopRequest {
                    token: client.cancel_token(),
                    address,
                    host: host.to_string(),
                    port,
                    tls: tls.clone(),
                    connect_timeout: cfg.get_connect_timeout().copied().unwrap_or(STOP_TIMEOUT),
                };
                return Ok(Session { client, stop });
            }
            Err(e) => last = Some(map_err(e)),
        }
    }
    Err(last.unwrap_or_else(|| {
        ConnectorError::Connect("error connecting to server: the host has no address".into())
    }))
}

async fn start(cfg: &Config, tls: &Tls) -> Result<Client, tokio_postgres::Error> {
    match tls {
        Tls::None => {
            let (client, conn) = cfg.connect(NoTls).await?;
            tokio::spawn(async move {
                if let Err(e) = conn.await {
                    tracing::warn!(error = %e, "PostgreSQL connection ended");
                }
            });
            Ok(client)
        }
        Tls::Rustls(t) => {
            let (client, conn) = cfg.connect(t.clone()).await?;
            tokio::spawn(async move {
                if let Err(e) = conn.await {
                    tracing::warn!(error = %e, "PostgreSQL connection ended");
                }
            });
            Ok(client)
        }
    }
}

impl PgConnector {
    pub(crate) fn connect(
        config: &ConnectionConfig,
        password: &Password,
        policy: NetworkPolicy,
    ) -> ConnectorResult<Self> {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|e| ConnectorError::Connect(e.to_string()))?;
        let mut base = Config::new();
        base.host(config.host.trim())
            .port(config.port)
            .user(config.username.trim())
            .application_name("handuFORGE")
            .connect_timeout(config.connect_timeout());
        if !password.expose().is_empty() {
            base.password(password.expose());
        }
        if !config.database.trim().is_empty() {
            base.dbname(config.database.trim());
        }
        let tls = match config.tls.mode {
            TlsMode::Disable => {
                base.ssl_mode(tokio_postgres::config::SslMode::Disable);
                Tls::None
            }
            mode => {
                base.ssl_mode(if mode == TlsMode::Prefer {
                    tokio_postgres::config::SslMode::Prefer
                } else {
                    tokio_postgres::config::SslMode::Require
                });
                Tls::Rustls(MakeRustlsConnect::new(crate::tls::client_config(
                    &config.tls,
                )?))
            }
        };
        let host = config.host.trim().to_string();
        let client = rt.block_on(open(&base, &host, config.port, &tls))?;
        let cancel = Arc::new(PgCancel {
            current: Mutex::new(Some(client.stop.clone())),
            sending: Mutex::new(()),
            policy: policy.clone(),
        });
        let read_only = config.read_only;
        let row = rt
            .block_on(async {
                if read_only {
                    client
                        .batch_execute("SET default_transaction_read_only = on")
                        .await?;
                }
                client
                    .query_one(
                        "SELECT current_database()::text, \
                                current_setting('server_version_num')::int",
                        &[],
                    )
                    .await
            })
            .map_err(map_err)?;
        let default_db: String = row.get(0);
        let mut clients = HashMap::new();
        clients.insert(default_db.clone(), client);
        Ok(Self {
            driver: config.driver,
            rt,
            policy,
            base,
            host,
            port: config.port,
            tls,
            read_only,
            default_db,
            version: row.get(1),
            clients,
            cancel,
        })
    }

    /// Make sure a connection to `database` exists (opening one on first
    /// use) and return its key in `clients`. Waits for a request to stop that
    /// is on its way: it was meant for an earlier statement.
    fn ensure(&mut self, database: Option<&str>) -> ConnectorResult<String> {
        drop(self.cancel.sending.lock());
        let db = database
            .filter(|d| !d.is_empty())
            .unwrap_or(&self.default_db)
            .to_string();
        if self.clients.get(&db).is_some_and(|c| c.is_closed()) {
            self.clients.remove(&db);
            return Err(ConnectorError::Disconnected(
                "the server closed the connection; reconnect to continue".into(),
            ));
        }
        if !self.clients.contains_key(&db) {
            // Another database is another network connection: offline mode
            // may have been turned on since the session opened.
            crate::check_network(&self.policy)?;
            let mut cfg = self.base.clone();
            cfg.dbname(&db);
            let read_only = self.read_only;
            let client = self.rt.block_on(async {
                let c = open(&cfg, &self.host, self.port, &self.tls).await?;
                if read_only {
                    c.batch_execute("SET default_transaction_read_only = on")
                        .await
                        .map_err(map_err)?;
                }
                Ok::<_, ConnectorError>(c)
            })?;
            self.clients.insert(db.clone(), client);
        }
        let client = self
            .clients
            .get(&db)
            .ok_or_else(|| ConnectorError::Disconnected("connection unavailable".into()))?;
        *self.cancel.current.lock() = Some(client.stop.clone());
        Ok(db)
    }

    fn query_strings(
        &mut self,
        database: Option<&str>,
        sql: &str,
        params: &[&(dyn tokio_postgres::types::ToSql + Sync)],
    ) -> ConnectorResult<Vec<tokio_postgres::Row>> {
        let key = self.ensure(database)?;
        let client = &self.clients[&key];
        self.rt.block_on(client.query(sql, params)).map_err(map_err)
    }

    /// The structure of `names`, in that order: one query each for the
    /// tables, their columns, indexes and constraints.
    fn read_tables(
        &mut self,
        database: &str,
        schema: &str,
        names: &[String],
    ) -> ConnectorResult<Vec<DescribedTable>> {
        let db = Some(database);
        let mut oids: HashMap<String, u32> = HashMap::new();
        let mut tables: HashMap<u32, TableDetails> = HashMap::new();
        for r in self.query_strings(
            db,
            "SELECT c.oid, c.relname::text, coalesce(obj_description(c.oid, 'pg_class'), '')::text \
             FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace \
             WHERE n.nspname = $1 AND c.relname = ANY ($2)",
            &[&schema, &names],
        )? {
            oids.insert(r.get(1), r.get(0));
            tables.insert(
                r.get(0),
                TableDetails {
                    comment: r.get(2),
                    ..Default::default()
                },
            );
        }
        let ids: Vec<u32> = tables.keys().copied().collect();

        for r in self.query_strings(db, &columns_sql(self.version), &[&ids])? {
            let Some(table) = tables.get_mut(&r.get::<_, u32>(0)) else {
                continue;
            };
            let expression: Option<String> = r.get(4);
            let generated: String = r.get(7);
            let (default_value, generated) = if generated.is_empty() {
                (expression, None)
            } else {
                (
                    None,
                    Some(Generated {
                        expression: expression.unwrap_or_default(),
                        stored: generated == "s",
                    }),
                )
            };
            let start: Option<i64> = r.get(10);
            table.columns.push(ColumnInfo {
                nullable: r.get(3),
                default_value,
                primary_key: r.get(5),
                comment: r.get(6),
                generated,
                // Set for identity columns, and for `serial`.
                identity: start.map(|start| Identity {
                    always: r.get::<_, String>(8) == "a",
                    start: Some(start),
                    increment: r.get(11),
                }),
                collation: r.get(9),
                ..ColumnInfo::new(r.get::<_, String>(1), r.get::<_, String>(2))
            });
        }
        for r in self.query_strings(
            db,
            "SELECT ix.indrelid, i.relname::text, ix.indisunique, ix.indisprimary, \
                    pg_get_indexdef(ix.indexrelid)::text, \
                    ARRAY(SELECT pg_get_indexdef(ix.indexrelid, k, true)::text \
                          FROM generate_series(1, ix.indnkeyatts) k ORDER BY k) \
             FROM pg_index ix JOIN pg_class i ON i.oid = ix.indexrelid \
             WHERE ix.indrelid = ANY ($1) ORDER BY 1, 2",
            &[&ids],
        )? {
            let Some(table) = tables.get_mut(&r.get::<_, u32>(0)) else {
                continue;
            };
            table.indexes.push(IndexInfo {
                name: r.get(1),
                unique: r.get(2),
                primary: r.get(3),
                definition: r.get(4),
                columns: r.get(5),
            });
        }
        for r in self.query_strings(db, &constraints_sql(self.version), &[&ids])? {
            let Some(table) = tables.get_mut(&r.get::<_, u32>(0)) else {
                continue;
            };
            let kind = match r.get::<_, String>(2).as_str() {
                "p" => ConstraintKind::PrimaryKey,
                "f" => ConstraintKind::ForeignKey,
                "u" => ConstraintKind::Unique,
                "c" => ConstraintKind::Check,
                _ => continue,
            };
            table.constraints.push(ConstraintInfo {
                definition: r.get(3),
                referenced_schema: r.get(5),
                referenced_table: r.get(6),
                referenced_columns: r.get(7),
                on_delete: fk_action(&r.get::<_, String>(8)),
                on_update: fk_action(&r.get::<_, String>(9)),
                enforced: r.get(10),
                ..ConstraintInfo::new(r.get::<_, String>(1), kind, r.get(4))
            });
        }
        Ok(names
            .iter()
            .map(|name| DescribedTable {
                name: name.clone(),
                result: oids
                    .get(name)
                    .and_then(|oid| tables.get(oid))
                    .cloned()
                    .ok_or_else(|| missing(schema, name)),
            })
            .collect())
    }
}

fn missing(schema: &str, table: &str) -> ConnectorError {
    ConnectorError::Query(format!("{schema}.{table} does not exist"))
}

/// The columns of the tables with the ids `$1`. A sequence belongs to a
/// column when it is that of an identity column (dependency `i`), or when the
/// column owns it (`a`) and its default reads it: `serial`.
fn columns_sql(version: i32) -> String {
    // Generated columns came with PostgreSQL 12.
    let generated = if version >= 120_000 {
        "a.attgenerated::text"
    } else {
        "''::text"
    };
    format!(
        "SELECT a.attrelid, a.attname::text, format_type(a.atttypid, a.atttypmod)::text, \
                NOT a.attnotnull, pg_get_expr(d.adbin, d.adrelid)::text, \
                EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = a.attrelid \
                        AND i.indisprimary AND a.attnum = ANY (i.indkey)), \
                coalesce(col_description(a.attrelid, a.attnum), '')::text, \
                {generated}, a.attidentity::text, \
                (SELECT CASE WHEN n.nspname = 'pg_catalog' THEN '' \
                             ELSE quote_ident(n.nspname) || '.' END || quote_ident(co.collname) \
                 FROM pg_collation co JOIN pg_namespace n ON n.oid = co.collnamespace \
                 WHERE co.oid = a.attcollation AND a.attcollation <> t.typcollation), \
                s.seqstart, s.seqincrement \
         FROM pg_attribute a \
         JOIN pg_type t ON t.oid = a.atttypid \
         LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum \
         LEFT JOIN LATERAL ( \
              SELECT q.seqstart, q.seqincrement FROM pg_depend o \
              JOIN pg_sequence q ON q.seqrelid = o.objid \
              WHERE o.classid = 'pg_class'::regclass AND o.refclassid = 'pg_class'::regclass \
                AND o.refobjid = a.attrelid AND o.refobjsubid = a.attnum \
                AND (o.deptype = 'i' OR o.deptype = 'a' AND EXISTS ( \
                     SELECT 1 FROM pg_depend r \
                     WHERE r.classid = 'pg_attrdef'::regclass AND r.objid = d.oid \
                       AND r.refclassid = 'pg_class'::regclass AND r.refobjid = q.seqrelid)) \
              ORDER BY o.objid LIMIT 1) s ON true \
         WHERE a.attrelid = ANY ($1) AND a.attnum > 0 AND NOT a.attisdropped \
         ORDER BY a.attrelid, a.attnum"
    )
}

/// The keys and checks of the tables with the ids `$1`. The names of a
/// referenced table come from the catalogue and not from `regclass`, whose
/// text depends on the search path and is quoted when needed.
fn constraints_sql(version: i32) -> String {
    // `NOT ENFORCED` came with PostgreSQL 18.
    let enforced = if version >= 180_000 {
        "c.conenforced"
    } else {
        "true"
    };
    format!(
        "SELECT c.conrelid, c.conname::text, c.contype::text, pg_get_constraintdef(c.oid)::text, \
                ARRAY(SELECT a.attname::text FROM unnest(c.conkey) WITH ORDINALITY k(n, o) \
                      JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.n ORDER BY k.o), \
                rn.nspname::text, rc.relname::text, \
                ARRAY(SELECT a.attname::text FROM unnest(c.confkey) WITH ORDINALITY k(n, o) \
                      JOIN pg_attribute a ON a.attrelid = c.confrelid AND a.attnum = k.n ORDER BY k.o), \
                c.confdeltype::text, c.confupdtype::text, {enforced} \
         FROM pg_constraint c \
         LEFT JOIN pg_class rc ON rc.oid = c.confrelid \
         LEFT JOIN pg_namespace rn ON rn.oid = rc.relnamespace \
         WHERE c.conrelid = ANY ($1) AND c.contype IN ('p','f','u','c') \
         ORDER BY 1, 2"
    )
}

/// `confdeltype` and `confupdtype` in words; a space for other constraints.
fn fk_action(code: &str) -> Option<String> {
    let action = match code {
        "a" => "NO ACTION",
        "r" => "RESTRICT",
        "c" => "CASCADE",
        "n" => "SET NULL",
        "d" => "SET DEFAULT",
        _ => return None,
    };
    Some(action.into())
}

/// A connection for one request to stop a query. Shutting it down waits until
/// the server closes it: the server does so once it has passed the request
/// on, and answers nothing before. `tokio-postgres` itself does not wait.
struct UntilClosed<S> {
    stream: S,
    /// Set when the whole request is on its way.
    sent: Arc<AtomicBool>,
}

impl<S: AsyncRead + Unpin> AsyncRead for UntilClosed<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.stream).poll_read(cx, buf)
    }
}

impl<S: AsyncRead + AsyncWrite + Unpin> AsyncWrite for UntilClosed<S> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        Pin::new(&mut self.stream).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.stream).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        if !self.sent.load(Ordering::Relaxed) {
            ready!(Pin::new(&mut self.stream).poll_shutdown(cx))?;
            self.sent.store(true, Ordering::Relaxed);
        }
        let mut bytes = [0u8; 256];
        loop {
            let mut buf = ReadBuf::new(&mut bytes);
            // An error, such as a reset, is a closed connection as well.
            if ready!(Pin::new(&mut self.stream).poll_read(cx, &mut buf)).is_err()
                || buf.filled().is_empty()
            {
                return Poll::Ready(Ok(()));
            }
        }
    }
}

/// How long the server may take to pass on a request to stop a query.
const STOP_TIMEOUT: Duration = Duration::from_secs(10);

/// What became of a request to stop a query that was sent.
enum Passed {
    /// The server has passed it on.
    On,
    /// The server did not say so in time.
    Unconfirmed,
}

/// Stops what one connection runs, over a connection of its own.
#[derive(Clone)]
struct StopRequest {
    token: CancelToken,
    address: Address,
    /// The name for the check of the certificate.
    host: String,
    port: u16,
    tls: Tls,
    connect_timeout: Duration,
}

impl StopRequest {
    /// Ask the server to stop, and wait until it has passed the request on.
    async fn send(&self) -> Result<Passed, String> {
        match &self.address {
            Address::Ip(ip) => self.send_over(TcpStream::connect((*ip, self.port))).await,
            #[cfg(unix)]
            Address::Socket(folder) => {
                let path = folder.join(format!(".s.PGSQL.{}", self.port));
                self.send_over(tokio::net::UnixStream::connect(path)).await
            }
        }
    }

    async fn send_over<S>(
        &self,
        connect: impl Future<Output = std::io::Result<S>>,
    ) -> Result<Passed, String>
    where
        S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    {
        let stream = tokio::time::timeout(self.connect_timeout, connect)
            .await
            .map_err(|_| "connection timed out".to_string())?
            .map_err(|e| e.to_string())?;
        let sent = Arc::new(AtomicBool::new(false));
        let stream = UntilClosed {
            stream,
            sent: sent.clone(),
        };
        let request = async {
            match &self.tls {
                Tls::None => self.token.cancel_query_raw(stream, NoTls).await,
                Tls::Rustls(t) => {
                    let Ok(tls) = MakeTlsConnect::<UntilClosed<S>>::make_tls_connect(
                        &mut t.clone(),
                        &self.host,
                    );
                    self.token.cancel_query_raw(stream, tls).await
                }
            }
        };
        match tokio::time::timeout(STOP_TIMEOUT, request).await {
            Ok(Ok(())) => Ok(Passed::On),
            Ok(Err(e)) => Err(full_chain(&e)),
            Err(_) if sent.load(Ordering::Relaxed) => Ok(Passed::Unconfirmed),
            Err(_) => Err("no answer in time".into()),
        }
    }
}

/// Stop the query whose results `stream` reads, and drain what is in flight,
/// so that the connection is idle before the next statement.
///
/// The request to stop goes over a connection of its own and stops whatever
/// runs when the server gets it. When the query ends by itself first, that
/// would be the next statement. So this waits until the server has passed
/// the request on, and then runs a short statement that takes it. A server
/// that takes longer than [`STOP_TIMEOUT`] can still stop a later statement.
async fn stop_query(
    client: &Session,
    mut stream: Pin<&mut SimpleQueryStream>,
) -> Result<(), tokio_postgres::Error> {
    let passed_on = match client.stop.send().await {
        Ok(Passed::On) => true,
        Ok(Passed::Unconfirmed) => false,
        Err(e) => {
            tracing::debug!(error = %e, "the request to stop a query failed; draining");
            false
        }
    };
    while let Some(msg) = stream.next().await {
        if let Err(e) = msg {
            return if e.code() == Some(&SqlState::QUERY_CANCELED) {
                Ok(())
            } else {
                Err(e)
            };
        }
    }
    // Not only `SELECT 1`: a connection pooler between the app and the server
    // may close its side a moment before the server has the request. Without
    // a confirmation there is only the wait.
    let take_it = if passed_on {
        "SELECT pg_sleep(0.05)"
    } else {
        "SELECT pg_sleep(0.3)"
    };
    if let Err(e) = client.simple_query(take_it).await
        && e.as_db_error().is_none()
    {
        return Err(e);
    }
    Ok(())
}

/// Whether a cut-off result of `statement` may be stopped on the server: it
/// only reads, and takes no row locks. Any other statement must run to its
/// end, or what it did would be undone. A word that only looks like one of
/// these costs the transfer of the rest, no more.
fn may_be_stopped(statement: &str) -> bool {
    is_row_returning(statement)
        && !words_in(statement, Dialect::Postgres).iter().any(|w| {
            matches!(
                w.as_str(),
                "insert" | "update" | "delete" | "merge" | "share"
            )
        })
}

/// Whether the person has a transaction open (a `BEGIN` in SQL Studio).
/// Outside one, a statement and its transaction start at the same time.
async fn in_transaction(client: &Client) -> Result<bool, tokio_postgres::Error> {
    let sql = "SELECT transaction_timestamp() <> statement_timestamp()";
    match client.simple_query(sql).await {
        Ok(messages) => Ok(messages
            .iter()
            .any(|m| matches!(m, SimpleQueryMessage::Row(r) if r.get(0) == Some("t")))),
        // An open transaction that has failed: the statement will say so.
        Err(e) if e.as_db_error().is_some() => Ok(false),
        Err(e) => Err(e),
    }
}

/// [`run_simple`] on a connection where the person may have a transaction
/// open. Stopping a query fails the transaction it runs in, and its earlier
/// changes with it, so there the query gets a savepoint to go back to.
async fn run_last(
    client: &Session,
    sql: &str,
    max_rows: usize,
) -> Result<(RowSet, bool, Option<u64>), tokio_postgres::Error> {
    if !may_be_stopped(sql) || !in_transaction(client).await? {
        return run_simple(client, sql, max_rows).await;
    }
    client.batch_execute("SAVEPOINT hds_cut_off").await?;
    let out = run_simple(client, sql, max_rows).await?;
    let (_, truncated, _) = &out;
    client
        .batch_execute(if *truncated {
            "ROLLBACK TO SAVEPOINT hds_cut_off; RELEASE SAVEPOINT hds_cut_off"
        } else {
            "RELEASE SAVEPOINT hds_cut_off"
        })
        .await?;
    Ok(out)
}

/// Run one statement over the simple-query protocol, keeping at most
/// `max_rows` rows. When the limit is hit, a query that only reads is
/// stopped on the server so the rest of the result is not transferred; the
/// rest of any other result is read and dropped.
async fn run_simple(
    client: &Session,
    sql: &str,
    max_rows: usize,
) -> Result<(RowSet, bool, Option<u64>), tokio_postgres::Error> {
    let types: Option<Vec<String>> = if is_row_returning(sql) {
        client.prepare(sql).await.ok().map(|st| {
            st.columns()
                .iter()
                .map(|c| c.type_().name().to_uppercase())
                .collect()
        })
    } else {
        None
    };
    let stream = client.simple_query_raw(sql).await?;
    pin_mut!(stream);
    let mut out = RowSet::default();
    let mut truncated = false;
    let mut affected = None;
    while let Some(msg) = stream.next().await {
        match msg? {
            SimpleQueryMessage::RowDescription(cols) => {
                out.columns = cols
                    .iter()
                    .enumerate()
                    .map(|(i, c)| ColumnMeta {
                        name: c.name().to_string(),
                        data_type: types
                            .as_ref()
                            .and_then(|t| t.get(i).cloned())
                            .unwrap_or_default(),
                    })
                    .collect();
                out.rows.clear();
            }
            SimpleQueryMessage::Row(row) => {
                if out.rows.len() >= max_rows {
                    truncated = true;
                    break;
                }
                out.rows.push(
                    (0..row.len())
                        .map(|i| row.get(i).map(|v| cell(v.to_string())))
                        .collect(),
                );
            }
            SimpleQueryMessage::CommandComplete(n) => affected = Some(n),
            _ => {}
        }
    }
    if truncated {
        if may_be_stopped(sql) {
            stop_query(client, stream.as_mut()).await?;
        } else {
            while let Some(msg) = stream.next().await {
                msg?;
            }
        }
        affected = None;
    }
    Ok((out, truncated, affected))
}

/// Stream the rows of one query to `sink`. If the sink fails, the server is
/// told to stop and the connection is drained before the error is returned.
async fn stream_simple(
    client: &Session,
    sql: &str,
    sink: &mut dyn RowSink,
) -> ConnectorResult<u64> {
    let types: Option<Vec<String>> = client.prepare(sql).await.ok().map(|st| {
        st.columns()
            .iter()
            .map(|c| c.type_().name().to_uppercase())
            .collect()
    });
    let stream = client.simple_query_raw(sql).await.map_err(map_err)?;
    pin_mut!(stream);
    let mut rows = 0u64;
    let mut failure = None;
    while let Some(msg) = stream.next().await {
        let step = match msg.map_err(map_err)? {
            SimpleQueryMessage::RowDescription(cols) => {
                let metas: Vec<ColumnMeta> = cols
                    .iter()
                    .enumerate()
                    .map(|(i, c)| ColumnMeta {
                        name: c.name().to_string(),
                        data_type: types
                            .as_ref()
                            .and_then(|t| t.get(i).cloned())
                            .unwrap_or_default(),
                    })
                    .collect();
                sink.columns(&metas)
            }
            SimpleQueryMessage::Row(row) => {
                let cells: Vec<Option<String>> = (0..row.len())
                    // Streamed rows feed exports and checks: never shortened.
                    .map(|i| row.get(i).map(str::to_string))
                    .collect();
                rows += 1;
                sink.row(&cells)
            }
            _ => Ok(()),
        };
        if let Err(e) = step {
            failure = Some(e);
            break;
        }
    }
    if let Some(e) = failure {
        if let Err(c) = stop_query(client, stream.as_mut()).await {
            tracing::debug!(error = %c, "stopping a failed export failed");
        }
        return Err(e);
    }
    Ok(rows)
}

impl Connector for PgConnector {
    fn driver(&self) -> Driver {
        self.driver
    }

    fn server_info(&mut self) -> ConnectorResult<ServerInfo> {
        let rows = self.query_strings(
            None,
            "SELECT version()::text, current_database()::text",
            &[],
        )?;
        let r = rows
            .first()
            .ok_or_else(|| ConnectorError::Query("no server information".into()))?;
        Ok(ServerInfo {
            version: r.get(0),
            current_database: r.get(1),
        })
    }

    fn ping(&mut self) -> ConnectorResult<()> {
        self.query_strings(None, "SELECT 1", &[]).map(|_| ())
    }

    fn list_databases(&mut self) -> ConnectorResult<Vec<String>> {
        Ok(self
            .query_strings(
                None,
                "SELECT datname::text FROM pg_database \
                 WHERE datallowconn AND NOT datistemplate ORDER BY 1",
                &[],
            )?
            .iter()
            .map(|r| r.get(0))
            .collect())
    }

    fn list_schemas(&mut self, database: &str) -> ConnectorResult<Vec<String>> {
        Ok(self
            .query_strings(
                Some(database),
                "SELECT nspname::text FROM pg_namespace \
                 WHERE nspname <> 'information_schema' AND nspname NOT LIKE 'pg\\_%' \
                 ORDER BY 1",
                &[],
            )?
            .iter()
            .map(|r| r.get(0))
            .collect())
    }

    fn list_objects(
        &mut self,
        database: &str,
        schema: Option<&str>,
    ) -> ConnectorResult<Vec<DbObject>> {
        let schema = schema.unwrap_or("public").to_string();
        let rows = self.query_strings(
            Some(database),
            "SELECT c.relname::text, CASE c.relkind WHEN 'v' THEN 'view' WHEN 'm' THEN 'mview' \
                    WHEN 'S' THEN 'sequence' ELSE 'table' END, ''::text \
             FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace \
             WHERE n.nspname = $1 AND c.relkind IN ('r','p','f','v','m','S') AND NOT c.relispartition \
             UNION ALL \
             SELECT p.proname::text, CASE p.prokind WHEN 'p' THEN 'procedure' ELSE 'function' END, \
                    pg_get_function_identity_arguments(p.oid)::text \
             FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace \
             WHERE n.nspname = $1 AND p.prokind IN ('f','p') \
             ORDER BY 2, 1",
            &[&schema],
        )?;
        Ok(rows
            .iter()
            .map(|r| DbObject {
                name: r.get(0),
                kind: match r.get::<_, String>(1).as_str() {
                    "view" => ObjectKind::View,
                    "mview" => ObjectKind::MaterializedView,
                    "sequence" => ObjectKind::Sequence,
                    "procedure" => ObjectKind::Procedure,
                    "function" => ObjectKind::Function,
                    _ => ObjectKind::Table,
                },
                detail: r.get(2),
            })
            .collect())
    }

    fn describe(&mut self, object: &ObjectPath) -> ConnectorResult<TableDetails> {
        let schema = object.schema.as_deref().unwrap_or("public");
        self.read_tables(&object.database, schema, std::slice::from_ref(&object.name))?
            .pop()
            .ok_or_else(|| missing(schema, &object.name))?
            .result
    }

    fn describe_many(
        &mut self,
        database: &str,
        schema: Option<&str>,
        names: &[String],
    ) -> ConnectorResult<Vec<DescribedTable>> {
        let schema = schema.unwrap_or("public");
        describe_in_batches(names, |batch| self.read_tables(database, schema, batch))
    }

    fn preview(&mut self, object: &ObjectPath, limit: usize) -> ConnectorResult<RowSet> {
        let schema = object.schema.clone().unwrap_or_else(|| "public".into());
        let sql = format!(
            "SELECT * FROM {}.{} LIMIT {}",
            quote_ident(&schema),
            quote_ident(&object.name),
            limit
        );
        let key = self.ensure(Some(&object.database))?;
        let client = &self.clients[&key];
        let (rows, _, _) = self
            .rt
            .block_on(run_simple(client, &sql, limit))
            .map_err(map_err)?;
        Ok(rows)
    }

    fn execute_script(
        &mut self,
        database: Option<&str>,
        sql: &str,
        max_rows: usize,
    ) -> ConnectorResult<QueryOutcome> {
        let statements = split_statements_in(sql, self.driver.dialect());
        if statements.is_empty() {
            return Err(ConnectorError::Query("nothing to execute".into()));
        }
        let read_only = self.read_only;
        if read_only {
            for s in &statements {
                check_read_only(self.driver, s)?;
            }
        }
        let started = Instant::now();
        let key = self.ensure(database)?;
        let client = &self.clients[&key];
        let rt = &self.rt;
        let count = statements.len();
        let outcome = rt.block_on(async {
            if read_only {
                // Every statement runs in a read-only transaction, which
                // cannot be switched to read-write once it has started.
                client
                    .batch_execute("BEGIN TRANSACTION READ ONLY")
                    .await
                    .map_err(|e| (0, e))?;
            }
            let mut last = (RowSet::default(), false, None);
            for (i, s) in statements.iter().enumerate() {
                // The server parses the text first: a prepared statement holds
                // exactly one command, so nothing the splitter missed (a
                // comment, a quote, a server setting such as
                // standard_conforming_strings) can run in its shadow. Writable
                // connections too: the simple protocol runs every command in
                // the text.
                client.prepare(s).await.map_err(|e| (i, e))?;
                let limit = if i + 1 == count { max_rows.max(1) } else { 0 };
                let res = if limit == 0 {
                    client
                        .batch_execute(s)
                        .await
                        .map(|_| (RowSet::default(), false, None))
                } else if read_only {
                    // In the transaction above, which ends with the script.
                    run_simple(client, s, limit).await
                } else {
                    run_last(client, s, limit).await
                };
                match res {
                    Ok(r) => last = r,
                    Err(e) => return Err((i, e)),
                }
            }
            Ok(last)
        });
        let outcome = match outcome {
            Ok(v) => Ok(v),
            Err((i, e)) => {
                let err = map_err(e);
                Err(if count > 1 {
                    match err {
                        ConnectorError::Query(m) => {
                            ConnectorError::Query(format!("statement {} of {count}: {m}", i + 1))
                        }
                        other => other,
                    }
                } else {
                    err
                })
            }
        };
        if read_only {
            // Nothing can have been written; end the transaction either way.
            if let Err(e) = rt.block_on(client.batch_execute("ROLLBACK")) {
                tracing::debug!(error = %e, "rollback after read-only script failed");
            }
        }
        let (result, truncated, rows_affected) = outcome?;
        Ok(QueryOutcome {
            result,
            truncated,
            statements_executed: count as u32,
            rows_affected,
            elapsed_ms: started.elapsed().as_millis() as u64,
        })
    }

    fn stream_query(
        &mut self,
        database: Option<&str>,
        sql: &str,
        sink: &mut dyn RowSink,
    ) -> ConnectorResult<u64> {
        let statement = single_query(self.driver, sql)?;
        let read_only = self.read_only;
        let key = self.ensure(database)?;
        let client = &self.clients[&key];
        // One command, as the server parses it (see `execute_script`).
        self.rt
            .block_on(client.prepare(&statement))
            .map_err(map_err)?;
        if read_only {
            self.rt
                .block_on(client.batch_execute("BEGIN TRANSACTION READ ONLY"))
                .map_err(map_err)?;
        }
        let out = self.rt.block_on(stream_simple(client, &statement, sink));
        if read_only && let Err(e) = self.rt.block_on(client.batch_execute("ROLLBACK")) {
            tracing::debug!(error = %e, "rollback after read-only export failed");
        }
        out
    }

    /// A read-only transaction. In a transaction the person has open (a
    /// `BEGIN` in SQL Studio), a savepoint turns the rest of it read-only
    /// for the query and back after, keeping its work.
    fn stream_query_read_only(
        &mut self,
        database: Option<&str>,
        sql: &str,
        sink: &mut dyn RowSink,
    ) -> ConnectorResult<u64> {
        if self.read_only {
            return self.stream_query(database, sql, sink);
        }
        let statement = single_query(self.driver, sql)?;
        let key = self.ensure(database)?;
        let client = &self.clients[&key];
        let rt = &self.rt;
        rt.block_on(client.prepare(&statement)).map_err(map_err)?;
        // Outside a transaction the server refuses a savepoint.
        let in_transaction = match rt.block_on(client.batch_execute("SAVEPOINT hds_read_only")) {
            Ok(()) => true,
            Err(e) if e.code() == Some(&SqlState::NO_ACTIVE_SQL_TRANSACTION) => false,
            Err(e) => return Err(map_err(e)),
        };
        let (begin, end) = if in_transaction {
            (
                "SET TRANSACTION READ ONLY",
                "ROLLBACK TO SAVEPOINT hds_read_only; RELEASE SAVEPOINT hds_read_only",
            )
        } else {
            ("BEGIN TRANSACTION READ ONLY", "ROLLBACK")
        };
        let out = match rt.block_on(client.batch_execute(begin)) {
            Ok(()) => rt.block_on(stream_simple(client, &statement, sink)),
            Err(e) => Err(map_err(e)),
        };
        // Nothing can have been written; the savepoint or transaction ends
        // either way. Should that fail, the result is not trusted.
        rt.block_on(client.batch_execute(end)).map_err(map_err)?;
        out
    }

    fn cancel_handle(&self) -> Arc<dyn CancelHandle> {
        self.cancel.clone()
    }
}

// Run with a server: HDS_TEST_PG="host=127.0.0.1 port=5432 user=hds password=… dbname=hds_test"
#[cfg(test)]
mod tests {
    use super::*;
    use crate::{TlsConfig, connect, execute_with_timeout};
    use hds_core::NetworkPolicy;

    fn config() -> Option<(ConnectionConfig, Password)> {
        let raw = std::env::var("HDS_TEST_PG").ok()?;
        let mut c = ConnectionConfig::new(Driver::Postgres);
        let mut pw = String::new();
        for kv in raw.split_whitespace() {
            let (k, v) = kv.split_once('=')?;
            match k {
                "host" => c.host = v.into(),
                "port" => c.port = v.parse().ok()?,
                "user" => c.username = v.into(),
                "password" => pw = v.into(),
                "dbname" => c.database = v.into(),
                _ => {}
            }
        }
        c.tls = TlsConfig {
            mode: TlsMode::Disable,
            ..Default::default()
        };
        Some((c, Password::new(pw)))
    }

    macro_rules! require_server {
        () => {
            match config() {
                Some(c) => c,
                None => {
                    eprintln!("HDS_TEST_PG not set; PostgreSQL tests need a server");
                    return;
                }
            }
        };
    }

    /// The server, not the splitter, decides what one statement is, on
    /// writable connections too: with standard_conforming_strings off a
    /// backslash ends a plain string early, which the splitter cannot know.
    #[test]
    #[ignore = "needs a PostgreSQL server (HDS_TEST_PG)"]
    fn writable_connections_never_run_statements_the_splitter_missed() {
        let (cfg, pw) = require_server!();
        let mut c = connect(&cfg, &pw, &NetworkPolicy::default()).expect("connect");
        let table = format!("hds_hidden_{}", std::process::id());
        c.execute_script(None, &format!("DROP TABLE IF EXISTS {table}"), 1)
            .expect("clean");
        let script = format!(
            "SET standard_conforming_strings = off; SELECT 'a\\''; CREATE TABLE {table} (a int); --'"
        );
        assert!(c.execute_script(None, &script, 1).is_err());
        c.execute_script(None, "SET standard_conforming_strings = on", 1)
            .expect("reset");
        let exists = c
            .execute_script(None, &format!("SELECT to_regclass('{table}') IS NULL"), 1)
            .expect("look");
        assert_eq!(
            exists.result.rows[0][0].as_deref(),
            Some("t"),
            "a hidden statement ran"
        );
        // Ordinary scripts still run, utility statements included.
        c.execute_script(
            None,
            &format!(
                "CREATE TABLE {table} (a int); INSERT INTO {table} VALUES (1); VACUUM {table}; \
                 DO $$ BEGIN PERFORM 1; END $$; DROP TABLE {table}"
            ),
            1,
        )
        .expect("ordinary script");
    }

    /// F59 against a server: functions whose effects outlive the read-only
    /// transaction are refused before they are sent.
    #[test]
    #[ignore = "needs a PostgreSQL server (HDS_TEST_PG)"]
    fn read_only_refuses_session_locks_and_backend_signals() {
        let (mut cfg, pw) = require_server!();
        cfg.read_only = true;
        let mut ro = connect(&cfg, &pw, &NetworkPolicy::default()).expect("connect");
        for bad in [
            "SELECT pg_advisory_lock(4242)",
            "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE pid <> pg_backend_pid()",
        ] {
            assert!(
                matches!(
                    ro.execute_script(None, bad, 1),
                    Err(ConnectorError::ReadOnly(_))
                ),
                "{bad}"
            );
        }
        let held = ro
            .execute_script(
                None,
                "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory'",
                1,
            )
            .expect("locks");
        assert_eq!(held.result.rows[0][0].as_deref(), Some("0"));
    }

    #[test]
    #[ignore = "needs a PostgreSQL server (HDS_TEST_PG)"]
    fn postgres_end_to_end() {
        let (cfg, pw) = require_server!();
        let policy = NetworkPolicy::default();
        let mut c = connect(&cfg, &pw, &policy).expect("connect");
        let info = c.server_info().expect("info");
        assert!(info.version.starts_with("PostgreSQL"), "{}", info.version);
        c.execute_script(
            None,
            "DROP SCHEMA IF EXISTS hds_t CASCADE; CREATE SCHEMA hds_t;
             CREATE TABLE hds_t.customers (id int PRIMARY KEY, name text NOT NULL, balance numeric(10,2) DEFAULT 0,
               tags text[], CONSTRAINT positive CHECK (balance >= 0));
             CREATE TABLE hds_t.orders (id serial PRIMARY KEY, customer_id int REFERENCES hds_t.customers(id),
               placed date, UNIQUE (customer_id, placed));
             CREATE INDEX orders_by_date ON hds_t.orders (placed DESC);
             CREATE VIEW hds_t.rich AS SELECT * FROM hds_t.customers WHERE balance > 100;
             CREATE FUNCTION hds_t.twice(x int) RETURNS int LANGUAGE sql AS $$ SELECT x * 2 $$;
             INSERT INTO hds_t.customers SELECT g, 'name ' || g, g * 1.5, ARRAY['a','b'] FROM generate_series(1, 5000) g;",
            10,
        )
        .expect("setup");

        assert!(c.list_databases().expect("dbs").contains(&cfg.database));
        assert!(
            c.list_schemas(&cfg.database)
                .expect("schemas")
                .contains(&"hds_t".to_string())
        );
        let objs = c
            .list_objects(&cfg.database, Some("hds_t"))
            .expect("objects");
        let find = |n: &str| objs.iter().find(|o| o.name == n).map(|o| o.kind);
        assert_eq!(find("customers"), Some(ObjectKind::Table));
        assert_eq!(find("rich"), Some(ObjectKind::View));
        assert_eq!(find("twice"), Some(ObjectKind::Function));
        assert_eq!(find("orders_id_seq"), Some(ObjectKind::Sequence));

        let path = ObjectPath {
            database: cfg.database.clone(),
            schema: Some("hds_t".into()),
            name: "orders".into(),
        };
        let d = c.describe(&path).expect("describe");
        assert_eq!(d.columns.len(), 3);
        assert!(d.columns[0].primary_key && !d.columns[0].nullable);
        assert!(
            d.indexes
                .iter()
                .any(|i| i.name == "orders_by_date" && i.columns == vec!["placed".to_string()])
        );
        let fk = d
            .constraints
            .iter()
            .find(|k| k.kind == ConstraintKind::ForeignKey)
            .expect("fk");
        assert_eq!(fk.columns, vec!["customer_id".to_string()]);
        assert_eq!(fk.referenced_table.as_deref(), Some("customers"));
        assert_eq!(fk.referenced_schema.as_deref(), Some("hds_t"));
        assert_eq!(fk.referenced_columns, vec!["id".to_string()]);
        let cust = c
            .describe(&ObjectPath {
                name: "customers".into(),
                ..path.clone()
            })
            .expect("describe");
        assert!(
            cust.constraints
                .iter()
                .any(|k| k.kind == ConstraintKind::Check && k.definition.contains(">="))
        );
        assert_eq!(cust.columns[2].data_type, "numeric(10,2)");

        // Text rendering of every type, types from Describe, bounded rows.
        let out = c
            .execute_script(
                None,
                "SELECT id, balance, tags FROM hds_t.customers ORDER BY id",
                100,
            )
            .expect("select");
        assert!(out.truncated);
        assert_eq!(out.result.rows.len(), 100);
        assert_eq!(
            out.result.rows[0],
            vec![Some("1".into()), Some("1.50".into()), Some("{a,b}".into())]
        );
        assert_eq!(out.result.columns[1].data_type, "NUMERIC");
        // The connection is usable after the early cancel.
        let n = c
            .execute_script(None, "SELECT count(*) FROM hds_t.customers", 10)
            .expect("count");
        assert_eq!(n.result.rows[0][0].as_deref(), Some("5000"));
        let upd = c
            .execute_script(
                None,
                "UPDATE hds_t.customers SET balance = balance WHERE id <= 7",
                10,
            )
            .expect("update");
        assert_eq!(upd.rows_affected, Some(7));
        let preview = c
            .preview(
                &ObjectPath {
                    name: "rich".into(),
                    ..path.clone()
                },
                5,
            )
            .expect("preview");
        assert_eq!(preview.rows.len(), 5);

        // Errors carry the server's message; scripts report the statement.
        let e = c
            .execute_script(None, "SELECT 1; SELECT nope FROM hds_t.customers", 10)
            .expect_err("err");
        assert!(
            e.to_string().contains("statement 2 of 2") && e.to_string().contains("nope"),
            "{e}"
        );

        // Cancellation and timeouts.
        let e = execute_with_timeout(c.as_mut(), None, "SELECT pg_sleep(30)", 10, 1)
            .expect_err("timeout");
        assert!(matches!(e, ConnectorError::Timeout(1)), "{e}");
        let handle = c.cancel_handle();
        let t = std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(300));
            handle.cancel().expect("cancel");
        });
        let e = c
            .execute_script(None, "SELECT pg_sleep(30)", 10)
            .expect_err("cancelled");
        assert!(matches!(e, ConnectorError::Cancelled), "{e}");
        t.join().expect("join");
        c.ping().expect("still alive");

        // Read-only connections cannot write, even with tricks.
        let mut ro_cfg = cfg.clone();
        ro_cfg.read_only = true;
        let mut ro = connect(&ro_cfg, &pw, &policy).expect("connect ro");
        assert!(matches!(
            ro.execute_script(None, "DELETE FROM hds_t.customers", 10),
            Err(ConnectorError::ReadOnly(_))
        ));
        let e = ro
            .execute_script(
                None,
                "SELECT set_config('default_transaction_read_only', 'off', false); \
                 WITH d AS (DELETE FROM hds_t.customers RETURNING 1) SELECT count(*) FROM d",
                10,
            )
            .expect_err("must stay read-only");
        assert!(e.to_string().contains("read-only"), "{e}");
        // Security audit: an E-string with a backslash escape, which a
        // splitter without E-strings ends early, hiding a COMMIT and a write.
        let hidden =
            "SELECT E'\\''; COMMIT; BEGIN READ WRITE; DELETE FROM hds_t.customers; COMMIT; -- '";
        assert!(ro.execute_script(None, hidden, 10).is_err());
        // The server, not only the splitter, decides what one statement is:
        // a nested comment in a single "statement" is still one command.
        let one = ro
            .execute_script(None, "SELECT 1 /* /* */ ; */ AS n", 10)
            .expect("one statement");
        assert_eq!(one.result.rows[0][0].as_deref(), Some("1"));
        let n = c
            .execute_script(None, "SELECT count(*) FROM hds_t.customers", 10)
            .expect("count");
        assert_eq!(n.result.rows[0][0].as_deref(), Some("5000"));

        // Bad password is an authentication error.
        let e = match connect(&cfg, &Password::new("wrong"), &policy) {
            Err(e) => e,
            Ok(_) => panic!("connected with a wrong password"),
        };
        assert!(matches!(e, ConnectorError::Auth(_)), "{e}");
        c.execute_script(None, "DROP SCHEMA hds_t CASCADE", 1)
            .expect("cleanup");
    }

    #[test]
    #[ignore = "needs a PostgreSQL server (HDS_TEST_PG)"]
    fn postgres_columns_and_keys_in_detail() {
        let (cfg, pw) = require_server!();
        let mut c = connect(&cfg, &pw, &NetworkPolicy::default()).expect("connect");
        let odd = r#"Odd "name".x"#;
        let clean = "DROP SCHEMA IF EXISTS hds_d1 CASCADE; DROP SCHEMA IF EXISTS hds_d2 CASCADE;";
        c.execute_script(
            None,
            &format!(
                r#"{clean} CREATE SCHEMA hds_d1; CREATE SCHEMA hds_d2;
                CREATE TABLE hds_d1.customers (a int, b int, PRIMARY KEY (a, b));
                CREATE TABLE hds_d2.customers (a int, b int, PRIMARY KEY (a, b));
                COMMENT ON TABLE hds_d1.customers IS 'who buys';
                CREATE COLLATION hds_d2."My rules" (locale = 'C');
                CREATE SEQUENCE hds_d1.shared;
                CREATE TABLE hds_d1."Odd ""name"".x" (
                  id int GENERATED ALWAYS AS IDENTITY (START 5 INCREMENT 3) PRIMARY KEY,
                  own bigint GENERATED BY DEFAULT AS IDENTITY,
                  ser serial,
                  num int DEFAULT nextval('hds_d1.shared'),
                  twice int GENERATED ALWAYS AS (num * 2) STORED,
                  t text COLLATE "C" DEFAULT 'it''s',
                  m text COLLATE hds_d2."My rules",
                  ca int, cb int, x numeric(30,10) CHECK (x > 0),
                  CONSTRAINT near FOREIGN KEY (ca, cb) REFERENCES hds_d1.customers ON DELETE CASCADE ON UPDATE SET NULL,
                  CONSTRAINT far FOREIGN KEY (cb, ca) REFERENCES hds_d2.customers ON DELETE RESTRICT);
                COMMENT ON COLUMN hds_d1."Odd ""name"".x".t IS 'text';
                CREATE MATERIALIZED VIEW hds_d1.seen AS SELECT id, t FROM hds_d1."Odd ""name"".x";"#
            ),
            1,
        )
        .expect("setup");
        let t = crate::check_describe_many(
            c.as_mut(),
            &cfg.database,
            Some("hds_d1"),
            &[odd, "customers", "seen"],
        );
        assert_eq!(t[1].comment, "who buys");
        assert_eq!(t[2].columns.len(), 2);
        let column = |n: &str| {
            t[0].columns
                .iter()
                .find(|c| c.name == n)
                .unwrap_or_else(|| panic!("{n}"))
        };
        let identity = |always, start, increment| {
            Some(Identity {
                always,
                start: Some(start),
                increment: Some(increment),
            })
        };
        assert_eq!(column("id").identity, identity(true, 5, 3));
        assert_eq!(column("own").identity, identity(false, 1, 1));
        // `serial`: its own sequence, and the default that reads it.
        assert_eq!(column("ser").identity, identity(false, 1, 1));
        assert!(
            column("ser")
                .default_value
                .as_deref()
                .is_some_and(|d| d.starts_with("nextval("))
        );
        // Another object's sequence is only a default.
        assert_eq!(column("num").identity, None);
        assert!(column("num").default_value.is_some());
        let twice = column("twice");
        assert_eq!(twice.default_value, None, "an expression is not a default");
        assert_eq!(
            twice.generated,
            Some(Generated {
                expression: "(num * 2)".into(),
                stored: true
            })
        );
        let text = column("t");
        assert_eq!(text.collation.as_deref(), Some("\"C\""));
        assert_eq!(
            column("m").collation.as_deref(),
            Some("hds_d2.\"My rules\"")
        );
        assert_eq!(column("id").collation, None);
        assert_eq!(text.comment, "text");
        assert_eq!(text.default_value.as_deref(), Some("'it''s'::text"));
        let key = |n: &str| {
            t[0].constraints
                .iter()
                .find(|c| c.name == n)
                .unwrap_or_else(|| panic!("{n}"))
        };
        for (name, schema, columns, on_delete, on_update) in [
            ("near", "hds_d1", ["ca", "cb"], "CASCADE", "SET NULL"),
            ("far", "hds_d2", ["cb", "ca"], "RESTRICT", "NO ACTION"),
        ] {
            let k = key(name);
            assert_eq!(k.referenced_schema.as_deref(), Some(schema));
            assert_eq!(k.referenced_table.as_deref(), Some("customers"));
            assert_eq!(k.columns, columns);
            assert_eq!(k.referenced_columns, ["a", "b"]);
            assert_eq!(k.on_delete.as_deref(), Some(on_delete));
            assert_eq!(k.on_update.as_deref(), Some(on_update));
        }
        let check = t[0]
            .constraints
            .iter()
            .find(|k| k.kind == ConstraintKind::Check)
            .expect("check");
        assert_eq!((&check.on_delete, &check.referenced_table), (&None, &None));
        assert!(check.enforced);
        c.execute_script(None, clean, 1).expect("cleanup");
    }

    /// The query for servers older than PostgreSQL 12, on whatever answers:
    /// it reads nothing that newer servers do not have, too.
    #[test]
    #[ignore = "needs a PostgreSQL server (HDS_TEST_PG)"]
    fn the_column_query_of_older_servers_is_valid() {
        let (cfg, pw) = require_server!();
        let mut c = PgConnector::connect(&cfg, &pw, NetworkPolicy::default()).expect("connect");
        assert!(c.version >= 100_000, "{}", c.version);
        let sql = columns_sql(110_000);
        assert!(!sql.contains("attgenerated"));
        let rows = c
            .query_strings(None, &sql, &[&vec![1259u32]])
            .expect("columns of pg_class");
        assert_eq!(rows[0].get::<_, String>(1), "oid");
    }

    /// The server may get the request to stop a cut-off result only after the
    /// result has ended; the next statement must not be stopped instead.
    #[test]
    #[ignore = "needs a PostgreSQL server (HDS_TEST_PG)"]
    fn a_cut_off_result_never_stops_the_next_statement() {
        let (cfg, pw) = require_server!();
        let mut c = connect(&cfg, &pw, &NetworkPolicy::default()).expect("connect");
        for i in 0..100 {
            let cut = c
                .execute_script(None, "SELECT generate_series(1, 12)", 10)
                .expect("cut");
            assert!(cut.truncated);
            let next = c
                .execute_script(None, "SELECT count(*) FROM pg_class, pg_class b", 10)
                .unwrap_or_else(|e| panic!("round {i}: {e}"));
            assert_eq!(next.result.rows.len(), 1);
        }
    }

    /// The two ends of a connection in the tests.
    trait Ends: std::io::Read + std::io::Write + Send + Sized + 'static {
        fn again(&self) -> Self;
        fn end(&self);
    }

    impl Ends for std::net::TcpStream {
        fn again(&self) -> Self {
            self.try_clone().expect("clone")
        }
        fn end(&self) {
            let _ = self.shutdown(std::net::Shutdown::Write);
        }
    }

    #[cfg(unix)]
    impl Ends for std::os::unix::net::UnixStream {
        fn again(&self) -> Self {
            self.try_clone().expect("clone")
        }
        fn end(&self) {
            let _ = self.shutdown(std::net::Shutdown::Write);
        }
    }

    /// Pass each connection on to the server; every one but the first, so
    /// each request to stop a query, is held up for `delay`.
    fn pass_on<C: Ends>(
        clients: impl Iterator<Item = std::io::Result<C>> + Send + 'static,
        server: (String, u16),
        delay: Duration,
    ) {
        fn copy(mut from: impl Ends, mut to: impl Ends) {
            let _ = std::io::copy(&mut from, &mut to);
            to.end();
        }
        std::thread::spawn(move || {
            for (n, client) in clients.enumerate() {
                let (Ok(client), to) = (client, server.clone()) else {
                    return;
                };
                std::thread::spawn(move || {
                    if n > 0 {
                        std::thread::sleep(delay);
                    }
                    let server = std::net::TcpStream::connect(to).expect("server");
                    let (c, s) = (client.again(), server.again());
                    std::thread::spawn(move || copy(s, c));
                    copy(client, server);
                });
            }
        });
    }

    /// Lead `cfg` to the server over a port with slow requests to stop.
    fn over_slow_port(cfg: &mut ConnectionConfig, delay: Duration) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("listen");
        let port = listener.local_addr().expect("address").port();
        let server = (cfg.host.clone(), cfg.port);
        pass_on(
            std::iter::from_fn(move || Some(listener.accept().map(|(c, _)| c))),
            server,
            delay,
        );
        cfg.host = "127.0.0.1".into();
        cfg.port = port;
    }

    /// A long result is stopped, and not read to its end.
    fn assert_long_results_are_stopped(c: &mut dyn Connector) {
        let started = Instant::now();
        let cut = c
            .execute_script(None, "SELECT generate_series(1, 100000000)", 10)
            .expect("cut");
        assert!(cut.truncated);
        assert!(
            started.elapsed() < Duration::from_secs(8),
            "read to its end"
        );
        let next = c.execute_script(None, "SELECT 1", 10).expect("next");
        assert_eq!(next.result.rows.len(), 1);
    }

    /// The request to stop takes longer than any wait the app could guess.
    #[test]
    #[ignore = "needs a PostgreSQL server with TLS (HDS_TEST_PG)"]
    fn a_slow_request_to_stop_never_stops_the_next_statement() {
        let (mut cfg, pw) = require_server!();
        over_slow_port(&mut cfg, Duration::from_millis(700));
        for mode in [TlsMode::Disable, TlsMode::Require] {
            cfg.tls.mode = mode;
            // The first connection of all is not held up, later ones are.
            let mut c = connect(&cfg, &pw, &NetworkPolicy::default()).expect("connect");
            for i in 0..3 {
                let cut = c
                    .execute_script(None, "SELECT generate_series(1, 12)", 10)
                    .expect("cut");
                assert!(cut.truncated);
                c.execute_script(None, "SELECT pg_sleep(0.6)", 10)
                    .unwrap_or_else(|e| panic!("{mode:?}, round {i}: {e}"));
            }
        }
    }

    /// Stop and the time limit: the query may end by itself while the request
    /// is on its way.
    #[test]
    #[ignore = "needs a PostgreSQL server (HDS_TEST_PG)"]
    fn a_late_cancel_never_stops_the_next_statement() {
        let (mut cfg, pw) = require_server!();
        over_slow_port(&mut cfg, Duration::from_millis(700));
        let mut c = connect(&cfg, &pw, &NetworkPolicy::default()).expect("connect");
        c.cancel_handle().cancel().expect("cancel");
        c.execute_script(None, "SELECT pg_sleep(1.2)", 10)
            .expect("the next statement");
    }

    /// Stop comes from another thread, and the query may end while the
    /// request is on its way: the next statement waits for it.
    #[test]
    #[ignore = "needs a PostgreSQL server (HDS_TEST_PG)"]
    fn the_next_statement_waits_for_a_request_to_stop() {
        let (mut cfg, pw) = require_server!();
        over_slow_port(&mut cfg, Duration::from_millis(700));
        let mut c = connect(&cfg, &pw, &NetworkPolicy::default()).expect("connect");
        let handle = c.cancel_handle();
        let stop = std::thread::spawn(move || handle.cancel());
        std::thread::sleep(Duration::from_millis(200));
        c.execute_script(None, "SELECT pg_sleep(1.2)", 10)
            .expect("the next statement");
        stop.join().expect("thread").expect("cancel");
    }

    /// A socket has a folder in place of a host.
    #[cfg(unix)]
    #[test]
    #[ignore = "needs a PostgreSQL server (HDS_TEST_PG)"]
    fn a_long_result_is_stopped_over_a_socket() {
        let (mut cfg, pw) = require_server!();
        let folder = tempfile::tempdir().expect("folder");
        let path = folder.path().join(format!(".s.PGSQL.{}", cfg.port));
        let listener = std::os::unix::net::UnixListener::bind(path).expect("listen");
        pass_on(
            std::iter::from_fn(move || Some(listener.accept().map(|(c, _)| c))),
            (cfg.host.clone(), cfg.port),
            Duration::ZERO,
        );
        cfg.host = folder.path().display().to_string();
        let mut c = connect(&cfg, &pw, &NetworkPolicy::default()).expect("connect");
        assert_long_results_are_stopped(c.as_mut());
    }

    /// Of several addresses the one that answered is kept: requests to stop
    /// must reach the server that runs the query.
    #[test]
    #[ignore = "needs a PostgreSQL server (HDS_TEST_PG)"]
    fn requests_to_stop_go_to_the_address_of_the_connection() {
        let (mut cfg, pw) = require_server!();
        over_slow_port(&mut cfg, Duration::ZERO);
        let mut c = PgConnector::connect(&cfg, &pw, NetworkPolicy::default()).expect("connect");
        // Nothing listens on this port of the first address.
        let ips = [[127, 0, 0, 2], [127, 0, 0, 1]].map(|ip| Address::Ip(ip.into()));
        let session =
            c.rt.block_on(open_at(
                &c.base,
                ips.to_vec(),
                "localhost",
                cfg.port,
                &c.tls,
            ))
            .expect("the second address");
        assert_eq!(session.stop.address, ips[1]);
        c.clients.insert(c.default_db.clone(), session);
        assert_long_results_are_stopped(&mut c);
    }

    /// The request to stop goes over TLS as well when the connection does.
    #[test]
    #[ignore = "needs a PostgreSQL server with TLS (HDS_TEST_PG)"]
    fn a_cut_off_result_is_stopped_over_tls() {
        let (mut cfg, pw) = require_server!();
        cfg.tls.mode = TlsMode::Require;
        let mut c = connect(&cfg, &pw, &NetworkPolicy::default()).expect("connect");
        assert_long_results_are_stopped(c.as_mut());
    }

    #[test]
    fn only_reading_queries_are_stopped() {
        for sql in [
            "SELECT * FROM t",
            "with a as (select 1) table a",
            "VALUES (1)",
        ] {
            assert!(may_be_stopped(sql), "{sql}");
        }
        for sql in [
            "INSERT INTO t VALUES (1) RETURNING a",
            "WITH d AS (DELETE FROM t RETURNING a) SELECT * FROM d",
            "SELECT * FROM t FOR UPDATE",
            "SELECT * FROM t FOR KEY SHARE",
            "FETCH ALL FROM c",
        ] {
            assert!(!may_be_stopped(sql), "{sql}");
        }
    }

    #[test]
    #[ignore = "needs a PostgreSQL server (HDS_TEST_PG)"]
    fn a_cut_off_result_keeps_changes_postgres() {
        let (cfg, pw) = require_server!();
        let mut c = connect(&cfg, &pw, &NetworkPolicy::default()).expect("connect");
        let table = format!("hds_cut_{}", std::process::id());
        crate::check_cut_off_keeps_changes(c.as_mut(), &table, true);
    }

    #[test]
    #[ignore = "needs a PostgreSQL server (HDS_TEST_PG)"]
    fn postgres_decimals_are_kept() {
        let (cfg, pw) = require_server!();
        let mut c = connect(&cfg, &pw, &NetworkPolicy::default()).expect("connect");
        let table = format!("hds_decimal_{}", std::process::id());
        crate::check_decimals_are_kept(c.as_mut(), None, &table, "NUMERIC(38,10)");
    }

    #[test]
    #[ignore = "needs a PostgreSQL server (HDS_TEST_PG)"]
    fn postgres_export_streams_query_results() {
        let (cfg, pw) = require_server!();
        let mut c = connect(&cfg, &pw, &NetworkPolicy::default()).expect("connect");
        let table = format!("hds_export_{}", std::process::id());
        c.execute_script(
            None,
            &format!("DROP TABLE IF EXISTS {table}; CREATE TABLE {table} (id INT, name VARCHAR(40), note VARCHAR(40))"),
            1,
        )
        .expect("create");
        crate::check_export(c.as_mut(), None, &table);
        // Read-only connections export through a read-only transaction.
        let mut ro_cfg = cfg.clone();
        ro_cfg.read_only = true;
        let mut ro = connect(&ro_cfg, &pw, &NetworkPolicy::default()).expect("connect read-only");
        let dir = tempfile::tempdir().expect("tmp");
        let out = crate::export_query(
            ro.as_mut(),
            None,
            &format!("SELECT * FROM {table}"),
            &dir.path().join("ro.csv"),
            crate::ExportFormat::Csv,
            false,
        )
        .expect("read-only export");
        assert_eq!(out.rows, 1500);
        c.execute_script(None, &format!("DROP TABLE {table}"), 1)
            .expect("drop");
    }

    /// Review of scan C45: on a writable connection a read-only export
    /// cannot change data through a function (`setval`), and keeps a
    /// transaction the person has open, which stays writable.
    #[test]
    #[ignore = "needs a PostgreSQL server (HDS_TEST_PG)"]
    fn read_only_export_on_a_writable_connection() {
        let (cfg, pw) = require_server!();
        let mut c = connect(&cfg, &pw, &NetworkPolicy::default()).expect("connect");
        let t = format!("hds_ro_export_{}", std::process::id());
        c.execute_script(
            None,
            &format!(
                "DROP TABLE IF EXISTS {t}; DROP SEQUENCE IF EXISTS {t}_s; \
                 CREATE TABLE {t} (id INT); CREATE SEQUENCE {t}_s"
            ),
            1,
        )
        .expect("create");
        let dir = tempfile::tempdir().expect("tmp");
        let out = dir.path().join("out.csv");
        let export = |c: &mut Box<dyn Connector>, sql: &str| {
            crate::export_query_read_only(
                c.as_mut(),
                None,
                sql,
                &out,
                crate::ExportFormat::Csv,
                true,
            )
        };
        let value = |c: &mut Box<dyn Connector>, sql: &str| {
            c.execute_script(None, sql, 1).expect("read").result.rows[0][0].clone()
        };
        let e = export(&mut c, &format!("SELECT setval('{t}_s', 100)")).expect_err("writes");
        assert!(matches!(e, ConnectorError::ReadOnly(_)), "{e}");
        assert_eq!(
            value(&mut c, &format!("SELECT last_value FROM {t}_s")).as_deref(),
            Some("1")
        );
        // Outside a transaction the connection is writable afterwards.
        c.execute_script(None, &format!("INSERT INTO {t} VALUES (1)"), 1)
            .expect("writable");

        // In an open transaction: refused, then read, and the transaction
        // keeps its work and stays writable.
        c.execute_script(None, &format!("BEGIN; INSERT INTO {t} VALUES (2)"), 1)
            .expect("begin");
        let e = export(&mut c, &format!("SELECT setval('{t}_s', 100)")).expect_err("writes");
        assert!(matches!(e, ConnectorError::ReadOnly(_)), "{e}");
        assert_eq!(
            export(&mut c, &format!("SELECT id FROM {t}"))
                .expect("reads")
                .rows,
            2
        );
        c.execute_script(None, &format!("INSERT INTO {t} VALUES (3); COMMIT"), 1)
            .expect("still writable");
        assert_eq!(
            value(&mut c, &format!("SELECT count(*) FROM {t}")).as_deref(),
            Some("3")
        );
        assert_eq!(
            value(&mut c, &format!("SELECT last_value FROM {t}_s")).as_deref(),
            Some("1")
        );
        c.execute_script(None, &format!("DROP TABLE {t}; DROP SEQUENCE {t}_s"), 1)
            .expect("drop");
    }

    #[test]
    #[ignore = "needs a PostgreSQL server (HDS_TEST_PG)"]
    fn blocking_database_connections_stops_new_connections_of_open_sessions() {
        let (cfg, pw) = require_server!();
        let policy = NetworkPolicy::default();
        let mut c = connect(&cfg, &pw, &policy).expect("connect");
        let cancel = c.cancel_handle();
        let mut settings = policy.settings();
        settings.block_database_connections = true;
        policy.update(settings);
        // The open connection keeps working: it is already established.
        c.execute_script(None, "SELECT 1", 1)
            .expect("same connection");
        // Another database needs a new connection; so does a cancel.
        let e = c
            .execute_script(Some("postgres"), "SELECT 1", 1)
            .expect_err("a new connection while blocked");
        assert!(matches!(e, ConnectorError::NetworkBlocked(_)), "{e}");
        let e = cancel
            .cancel()
            .expect_err("a cancel connection while blocked");
        assert!(matches!(e, ConnectorError::NetworkBlocked(_)), "{e}");
        settings.block_database_connections = false;
        policy.update(settings);
        c.execute_script(Some("postgres"), "SELECT 1", 1)
            .expect("allowed again");
    }

    #[test]
    #[ignore = "needs a PostgreSQL server with TLS (HDS_TEST_PG)"]
    fn postgres_tls_modes() {
        let (mut cfg, pw) = require_server!();
        let policy = NetworkPolicy::default();
        cfg.tls.mode = TlsMode::Require;
        let mut c = connect(&cfg, &pw, &policy).expect("tls require");
        let ssl = c
            .execute_script(
                None,
                "SELECT ssl::text FROM pg_stat_ssl WHERE pid = pg_backend_pid()",
                1,
            )
            .expect("ssl");
        assert_eq!(ssl.result.rows[0][0].as_deref(), Some("true"));
        // The test server uses a self-signed certificate: full verification
        // against the system roots must refuse it.
        cfg.tls.mode = TlsMode::VerifyFull;
        let e = match connect(&cfg, &pw, &policy) {
            Err(e) => e,
            Ok(_) => panic!("self-signed certificate was accepted"),
        };
        assert!(
            matches!(e, ConnectorError::Tls(_) | ConnectorError::Connect(_)),
            "{e}"
        );
    }
}
