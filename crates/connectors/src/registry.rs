//! The databases this application knows, as data.
//!
//! An *engine* ([`EngineDescriptor`], one file each in [`crate::engines`]) is
//! what a person picks: PostgreSQL, MariaDB, SQLite. It says what its
//! connection form asks for, how its SQL is written, how strong its read-only
//! mode is and which versions were tested. An *adapter* ([`Adapter`]) speaks
//! a protocol; engines that share one share the adapter.
//!
//! [`Driver`] is a handle to one descriptor. The rest of the application asks
//! it for facts and never compares engine names, so a new engine is a new
//! descriptor and not a search for `match`es
//! (`tests/no_scattered_driver_matches.rs` checks that).

use crate::{
    Capabilities, ConnectionConfig, Connector, ConnectorError, ConnectorResult, Password, TlsMode,
    engines,
};
use hds_core::NetworkPolicy;
use hds_file_engine::sql_text::{Dialect, leading_keyword_in, split_statements_in};
use hds_file_engine::sql_traits::{Explain, SqlTraits};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use std::borrow::Cow;

// ---- the descriptor -----------------------------------------------------------

/// Everything the application knows about one engine.
pub struct EngineDescriptor {
    /// Stored in the `driver` column of a profile, and the engine's name in
    /// the user interface's data.
    pub token: &'static str,
    /// Written in the settings JSON. Differs from `token` only where older
    /// versions wrote another name (`my_sql`).
    pub config_name: &'static str,
    /// Other names a person may search for; accepted when settings are read.
    pub aliases: &'static [&'static str],
    pub label: &'static str,
    pub category: Category,
    /// One line for the list of databases.
    pub summary: &'static str,
    pub adapter: &'static dyn Adapter,
    /// 0 when the engine has no port.
    pub default_port: u16,
    pub fields: &'static [FieldSpec],
    /// The ways to sign in, the default first. Empty when there is no
    /// sign-in (database files).
    pub auth: &'static [AuthMethod],
    /// Empty when the engine has no TLS.
    pub tls_modes: &'static [TlsMode],
    pub ca_roots: CaRoots,
    pub capabilities: Capabilities,
    pub sql: SqlTraits,
    pub modeling: Modeling,
    /// The database a connection opens when none is named.
    pub default_database: DefaultDatabase,
    pub read_only: ReadOnlyEnforcement,
    pub support: Support,
    /// Shown under the connection form.
    pub notes: &'static [&'static str],
}

/// Speaks one protocol, or uses one library.
pub trait Adapter: Send + Sync {
    /// Open a connection. `config` was validated, and the network policy
    /// allowed a first connection; `policy` is asked again before each
    /// further one.
    fn connect(
        &self,
        config: &ConnectionConfig,
        password: &Password,
        policy: &NetworkPolicy,
    ) -> ConnectorResult<Box<dyn Connector>>;
}

/// Groups engines in the picker.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Category {
    /// A database file on this computer, opened in this process.
    LocalFile,
    Relational,
    Analytical,
    CloudWarehouse,
    Other,
}

/// What was tested against a real server or file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SupportLevel {
    Tested,
    PartlyTested,
    Untested,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Support {
    pub level: SupportLevel,
    /// The versions a test ran against, as TEST_REPORT.md names them.
    pub versions: &'static [&'static str],
    /// What is known not to work or was not tested.
    pub limits: &'static [&'static str],
}

/// What the data modeler can do with the engine.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Modeling {
    /// Token of the modeler's dialect; `None` turns import, DDL and
    /// comparison off.
    pub dialect: Option<&'static str>,
    pub import_tested: bool,
    pub ddl_tested: bool,
}

/// What keeps a read-only connection from changing data, next to the
/// statement check of [`crate::check_read_only`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReadOnlyEnforcement {
    /// The server or engine refuses changes itself.
    ServerEnforced,
    /// The server says what a statement does before it runs.
    ServerChecked,
    /// Only the statement check of this application.
    ClientOnly,
}

/// Which certificates are trusted when no CA file is given.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaRoots {
    /// The engine has no TLS.
    None,
    /// The operating system's; a CA file replaces them.
    OsStore,
    /// Mozilla's, built into the driver; a CA file adds to them.
    MozillaPlusFile,
}

impl CaRoots {
    /// The hint of the CA file field.
    pub const fn hint(self) -> &'static str {
        match self {
            CaRoots::None => "",
            CaRoots::OsStore => "Empty: operating system trust store",
            CaRoots::MozillaPlusFile => {
                "Empty: the Mozilla roots built into the driver (a file adds to them)"
            }
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DefaultDatabase {
    /// The one the settings name (empty: the server decides).
    Configured,
    /// Always this name.
    Fixed(&'static str),
    /// Named after the database file.
    FileStem,
}

// ---- the form -----------------------------------------------------------------

/// Part of the form a field belongs to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FieldGroup {
    Server,
    SignIn,
    Tls,
    Advanced,
}

/// Where a field's value is kept: a typed setting of [`ConnectionConfig`],
/// or an entry of its `options`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FieldKey {
    Host,
    Port,
    Database,
    Username,
    FilePath,
    Option(&'static str),
}

impl FieldKey {
    pub const fn token(self) -> &'static str {
        match self {
            FieldKey::Host => "host",
            FieldKey::Port => "port",
            FieldKey::Database => "database",
            FieldKey::Username => "username",
            FieldKey::FilePath => "file_path",
            FieldKey::Option(key) => key,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FieldKind {
    Text,
    /// A whole number in this range.
    Number {
        min: i64,
        max: i64,
    },
    /// `true` or `false`.
    Bool,
    /// One of these `(value, label)` pairs.
    Choice(&'static [(&'static str, &'static str)]),
    /// A file on this computer. `must_exist`: the form picks an existing
    /// one rather than a place for a new one.
    File {
        must_exist: bool,
    },
    /// A folder on this computer.
    Folder,
}

/// One field of the connection form. A password or token is never a field:
/// see [`AuthMethod::secret`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FieldSpec {
    pub key: FieldKey,
    pub label: &'static str,
    pub hint: &'static str,
    pub help: &'static str,
    pub kind: FieldKind,
    pub group: FieldGroup,
    pub required: bool,
    /// The value of a new profile, and of an option that is not set.
    pub default: &'static str,
    /// Changing it changes where, or how safely, the password is sent.
    pub endpoint: bool,
    pub file_extensions: &'static [&'static str],
    /// Only for these ways to sign in; empty: for all.
    pub only_auth: &'static [&'static str],
    /// Only when another field has one of these values.
    pub visible_when: Option<(&'static str, &'static [&'static str])>,
}

impl FieldSpec {
    /// An optional text field; the engine files set what differs.
    pub const fn text(key: FieldKey, label: &'static str, group: FieldGroup) -> Self {
        Self {
            key,
            label,
            hint: "",
            help: "",
            kind: FieldKind::Text,
            group,
            required: false,
            default: "",
            endpoint: false,
            file_extensions: &[],
            only_auth: &[],
            visible_when: None,
        }
    }
}

/// A way to sign in. Each needs at most one secret, which is kept in the
/// vault and never in the settings.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AuthMethod {
    /// Stored in [`ConnectionConfig::auth`].
    pub token: &'static str,
    pub label: &'static str,
    pub help: &'static str,
    /// Label of the user field; `None` hides it.
    pub username: Option<&'static str>,
    /// `None`: nothing to type.
    pub secret: Option<SecretSpec>,
    pub support: SupportLevel,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SecretSpec {
    pub label: &'static str,
    pub required: bool,
}

/// The token of the user-and-password method, and what settings without one
/// mean.
pub const AUTH_PASSWORD: &str = "password";

// ---- the handle ---------------------------------------------------------------

/// An engine. Cheap to copy, compared by its token.
///
/// The constants are values, not patterns: `match driver { Driver::Sqlite =>
/// … }` does not compile, on purpose. What differs between engines belongs in
/// the descriptor.
#[derive(Clone, Copy)]
pub struct Driver(&'static EngineDescriptor);

#[allow(non_upper_case_globals)]
impl Driver {
    pub const Postgres: Driver = Driver(&engines::postgres::DESC);
    pub const MySql: Driver = Driver(&engines::mysql::DESC);
    pub const MariaDb: Driver = Driver(&engines::mariadb::DESC);
    pub const Sqlite: Driver = Driver(&engines::sqlite::DESC);
    pub const DuckDb: Driver = Driver(&engines::duckdb::DESC);
}

impl std::ops::Deref for Driver {
    type Target = EngineDescriptor;
    fn deref(&self) -> &EngineDescriptor {
        self.0
    }
}

impl PartialEq for Driver {
    fn eq(&self, other: &Self) -> bool {
        self.0.token == other.0.token
    }
}

impl Eq for Driver {}

impl std::hash::Hash for Driver {
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        self.0.token.hash(state);
    }
}

impl std::fmt::Debug for Driver {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Driver({})", self.0.token)
    }
}

impl Serialize for Driver {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(self.0.config_name)
    }
}

impl<'de> Deserialize<'de> for Driver {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let name = String::deserialize(d)?;
        Driver::from_token(&name).ok_or_else(|| {
            serde::de::Error::custom(format!(
                "the database type `{name}` needs a newer version of handuFORGE"
            ))
        })
    }
}

impl Driver {
    /// Every engine, in the order the picker lists them.
    pub fn all() -> impl Iterator<Item = Driver> {
        engines::ALL.iter().copied()
    }

    /// The engine with this token, settings name or alias.
    pub fn from_token(name: &str) -> Option<Driver> {
        Driver::all()
            .find(|d| d.0.token == name || d.0.config_name == name || d.0.aliases.contains(&name))
    }

    /// Whether the versions that read export files up to format 2 know this
    /// engine ([`crate::profiles::EXPORT_VERSION`]).
    pub(crate) fn in_export_version_2(self) -> bool {
        [
            Driver::Postgres,
            Driver::MySql,
            Driver::MariaDb,
            Driver::Sqlite,
            Driver::DuckDb,
        ]
        .contains(&self)
    }

    pub fn label(self) -> &'static str {
        self.0.label
    }

    pub fn token(self) -> &'static str {
        self.0.token
    }

    /// How this engine's SQL is read and written.
    pub fn sql(self) -> SqlTraits {
        self.0.sql
    }

    /// The lexical rules of this engine's SQL.
    pub fn dialect(self) -> Dialect {
        self.0.sql.lexer
    }

    /// File-based engines run in-process; server engines use the network.
    pub fn is_file_based(self) -> bool {
        self.0.category == Category::LocalFile
    }

    pub fn default_port(self) -> u16 {
        self.0.default_port
    }

    pub fn capabilities(self) -> Capabilities {
        self.0.capabilities
    }

    /// The database a connection with `config` opens when none is named;
    /// empty when only the server knows.
    pub fn default_database(self, config: &ConnectionConfig) -> String {
        match self.0.default_database {
            DefaultDatabase::Configured => config.database.clone(),
            DefaultDatabase::Fixed(name) => name.to_string(),
            DefaultDatabase::FileStem => std::path::Path::new(&config.file_path)
                .file_stem()
                .map(|s| s.to_string_lossy().into_owned())
                .unwrap_or_else(|| "memory".into()),
        }
    }

    /// The way to sign in with this token.
    pub fn auth_method(self, token: &str) -> Option<&'static AuthMethod> {
        self.0.auth.iter().find(|m| m.token == token)
    }

    /// The statement that shows the plan of `statement` without running it,
    /// or `None` when it is not a single statement whose kind has a plan on
    /// this engine. Plain `EXPLAIN` (never `ANALYZE`) on every engine, and
    /// `EXPLAIN QUERY PLAN` on SQLite, so nothing is executed.
    pub fn explain_sql(self, statement: &str) -> Option<String> {
        let Explain::Prefix(prefix) = self.0.sql.explain else {
            return None;
        };
        let lexer = self.dialect();
        let mut parts = split_statements_in(statement, lexer);
        if parts.len() != 1 {
            return None;
        }
        let stmt = parts.pop()?;
        let plannable = match leading_keyword_in(&stmt, lexer).as_str() {
            "select" | "with" | "values" | "insert" | "update" | "delete" => true,
            "table" => lexer != Dialect::Sqlite,
            "from" => lexer == Dialect::DuckDb,
            _ => false,
        };
        plannable.then(|| format!("{prefix} {stmt}"))
    }
}

// ---- settings against the descriptor --------------------------------------------

impl TlsMode {
    /// As messages and libpq's `sslmode` write it.
    pub const fn token(self) -> &'static str {
        match self {
            TlsMode::Disable => "disable",
            TlsMode::Prefer => "prefer",
            TlsMode::Require => "require",
            TlsMode::VerifyFull => "verify-full",
        }
    }
}

fn config_error(message: impl Into<String>) -> ConnectorError {
    ConnectorError::Config(message.into())
}

fn check_local(what: &str, path: &str) -> ConnectorResult<()> {
    hds_core::local_path::check_str(path.trim()).map_err(|e| config_error(format!("{what}: {e}")))
}

/// `disable, require or verify-full`
fn one_of(names: &[&str]) -> String {
    match names {
        [] => String::new(),
        [only] => only.to_string(),
        [rest @ .., last] => format!("{} or {last}", rest.join(", ")),
    }
}

impl ConnectionConfig {
    /// The value of an option, as [`Self::validate`] checks it: what the
    /// settings hold, without spaces around it, or else the default of the
    /// engine's field. An empty choice, number or yes-or-no counts as not
    /// set; an empty text or file is one the person cleared. Empty for an
    /// option the engine does not have.
    pub fn option(&self, key: &str) -> &str {
        let stored = self.options.get(key).map(|v| v.trim());
        let field = self
            .driver
            .fields
            .iter()
            .find(|f| matches!(f.key, FieldKey::Option(k) if k == key));
        match (stored, field) {
            (Some(""), Some(f))
                if matches!(
                    f.kind,
                    FieldKind::Choice(_) | FieldKind::Number { .. } | FieldKind::Bool
                ) =>
            {
                f.default
            }
            (Some(value), _) => value,
            (None, Some(f)) => f.default,
            (None, None) => "",
        }
    }

    /// The value of one form field.
    fn field_value(&self, key: FieldKey) -> Cow<'_, str> {
        match key {
            FieldKey::Host => Cow::Borrowed(self.host.trim()),
            FieldKey::Port if self.port == 0 => Cow::Borrowed(""),
            FieldKey::Port => Cow::Owned(self.port.to_string()),
            FieldKey::Database => Cow::Borrowed(self.database.trim()),
            FieldKey::Username => Cow::Borrowed(self.username.trim()),
            FieldKey::FilePath => Cow::Borrowed(self.file_path.trim()),
            FieldKey::Option(key) => Cow::Borrowed(self.option(key)),
        }
    }

    /// Whether the form shows `field` for these settings.
    fn shows(&self, field: &FieldSpec) -> bool {
        if field.key == FieldKey::Username
            && self
                .driver
                .auth_method(&self.auth)
                .is_some_and(|m| m.username.is_none())
        {
            return false;
        }
        if !field.only_auth.is_empty() && !field.only_auth.contains(&self.auth.as_str()) {
            return false;
        }
        field.visible_when.is_none_or(|(key, values)| {
            self.driver
                .fields
                .iter()
                .find(|f| f.key.token() == key)
                .is_some_and(|f| values.contains(&self.field_value(f.key).as_ref()))
        })
    }

    /// Check the settings before any connection attempt.
    ///
    /// Every file the profile names (the database file, the CA, client
    /// certificate and key files, and any file or folder option) must be on
    /// this computer's own disks: an imported profile may name a network
    /// share, and on Windows opening one signs in to that server with the
    /// user's hash (HDS-088). File drivers do not consult the network policy,
    /// so this is the only guard.
    pub fn validate(&self) -> ConnectorResult<()> {
        let driver = self.driver;
        // Database files have no sign-in; their settings carry the default.
        let known_auth = if driver.auth.is_empty() {
            self.auth == AUTH_PASSWORD
        } else {
            driver.auth_method(&self.auth).is_some()
        };
        if !known_auth {
            return Err(config_error(format!(
                "{} has no sign-in method named `{}`",
                driver.label, self.auth
            )));
        }
        if let Some(key) = self.options.keys().find(|key| {
            !driver
                .fields
                .iter()
                .any(|f| matches!(f.key, FieldKey::Option(k) if k == key.as_str()))
        }) {
            return Err(config_error(format!(
                "{} has no setting named `{key}`",
                driver.label
            )));
        }
        if !driver.tls_modes.is_empty() {
            for (what, path) in [
                ("CA certificate file", &self.tls.ca_cert_path),
                ("client certificate file", &self.tls.client_cert_path),
                ("client key file", &self.tls.client_key_path),
            ] {
                if !path.trim().is_empty() {
                    check_local(what, path)?;
                }
            }
        }
        for field in driver.fields {
            self.check_field(field)?;
        }
        if driver.is_file_based() {
            return Ok(());
        }
        if self.connect_timeout_secs == 0 {
            return Err(config_error(
                "the connect timeout must be at least one second",
            ));
        }
        if !driver.tls_modes.is_empty() {
            if !driver.tls_modes.contains(&self.tls.mode) {
                let modes: Vec<_> = driver.tls_modes.iter().map(|m| m.token()).collect();
                return Err(config_error(format!(
                    "TLS \"{}\" is not available for this database; choose {}",
                    self.tls.mode.token(),
                    one_of(&modes)
                )));
            }
            if self.tls.client_cert_path.is_empty() != self.tls.client_key_path.is_empty() {
                return Err(config_error(
                    "a client certificate needs both a certificate file and a key file",
                ));
            }
        }
        Ok(())
    }

    fn check_field(&self, field: &FieldSpec) -> ConnectorResult<()> {
        let value = self.field_value(field.key);
        if value.is_empty() {
            if !field.required || !self.shows(field) {
                return Ok(());
            }
            return Err(config_error(match field.key {
                FieldKey::Host => "enter a host name".to_string(),
                FieldKey::Port => "enter a port".to_string(),
                FieldKey::Database => "enter a database name".to_string(),
                FieldKey::Username => "enter a user name".to_string(),
                FieldKey::FilePath => "choose a database file".to_string(),
                FieldKey::Option(_) => format!("fill in “{}”", field.label),
            }));
        }
        // A value is checked whether or not the form shows its field now: it
        // stays in the settings.
        match field.kind {
            FieldKind::Text => Ok(()),
            FieldKind::Number { min, max } => match value.parse::<i64>() {
                Ok(n) if (min..=max).contains(&n) => Ok(()),
                _ => Err(config_error(format!(
                    "“{}” must be a whole number from {min} to {max}",
                    field.label
                ))),
            },
            FieldKind::Bool if value == "true" || value == "false" => Ok(()),
            FieldKind::Bool => Err(config_error(format!(
                "“{}” must be true or false",
                field.label
            ))),
            FieldKind::Choice(choices) => {
                if choices.iter().any(|(v, _)| *v == value) {
                    Ok(())
                } else {
                    let values: Vec<_> = choices.iter().map(|(v, _)| *v).collect();
                    Err(config_error(format!(
                        "“{}” must be {}",
                        field.label,
                        one_of(&values)
                    )))
                }
            }
            FieldKind::File { .. } | FieldKind::Folder => {
                let what = match field.key {
                    FieldKey::FilePath => "database file",
                    _ => field.label,
                };
                check_local(what, &value)
            }
        }
    }

    /// Where, and how safely, these settings send the password: two profiles
    /// with the same scope send it to the same place. The only rule for
    /// "same place": a saved password is not used for settings with another
    /// scope. Holds the engine, the sign-in method, the TLS settings and
    /// every field marked [`FieldSpec::endpoint`]; compare it, do not parse
    /// or show it.
    pub fn credential_scope(&self) -> String {
        let endpoint: Vec<_> = self
            .driver
            .fields
            .iter()
            .filter(|f| f.endpoint)
            .map(|f| {
                let value = self.field_value(f.key);
                let value = match f.key {
                    FieldKey::Host => value.to_ascii_lowercase(),
                    _ => value.into_owned(),
                };
                (f.key.token(), value)
            })
            .collect();
        serde_json::json!([self.driver.token, self.auth, self.tls, endpoint]).to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::TlsConfig;

    /// Every engine's descriptor keeps the rules the form and the checks
    /// rely on.
    #[test]
    fn descriptors_are_consistent() {
        let mut names: Vec<&str> = Vec::new();
        for d in Driver::all() {
            let l = d.label;
            // Token, settings name and aliases name one engine only.
            let mut own = vec![d.token, d.config_name];
            own.extend(d.aliases);
            own.dedup();
            names.extend(own);
            assert!(!d.summary.is_empty(), "{l}: summary");

            if d.support.level == SupportLevel::Tested {
                assert!(!d.support.versions.is_empty(), "{l}: tested against what?");
            }
            if d.modeling.dialect.is_none() {
                assert!(!d.modeling.import_tested && !d.modeling.ddl_tested, "{l}");
            }

            // Keys are unique, conditions name fields and methods that exist.
            let keys: Vec<&str> = d.fields.iter().map(|f| f.key.token()).collect();
            for (i, f) in d.fields.iter().enumerate() {
                let key = f.key.token();
                assert!(!keys[..i].contains(&key), "{l}: {key} twice");
                if matches!(f.key, FieldKey::Option(_)) {
                    for reserved in ["host", "port", "database", "username", "file_path"] {
                        assert_ne!(key, reserved, "{l}: a reserved key as an option");
                    }
                }
                let k = key.to_ascii_lowercase();
                for word in ["password", "passphrase", "secret", "token", "api_key"] {
                    assert!(!k.contains(word), "{l}: {key} looks like a secret");
                }
                for a in f.only_auth {
                    assert!(d.auth_method(a).is_some(), "{l}: {key} for {a}");
                }
                if let Some((other, _)) = f.visible_when {
                    assert!(other != key && keys.contains(&other), "{l}: {key}");
                }
            }

            // Files and folders are local; servers have a host, a port and a
            // way to sign in.
            if d.is_file_based() {
                assert!(keys.contains(&"file_path") && d.auth.is_empty(), "{l}");
                assert_eq!(d.default_port, 0, "{l}");
            } else {
                assert!(!d.auth.is_empty(), "{l}: no way to sign in");
                assert!(
                    d.fields
                        .iter()
                        .any(|f| f.key == FieldKey::Host && f.endpoint),
                    "{l}: the host decides where the password goes"
                );
            }
            for f in d.fields {
                if f.key == FieldKey::Port {
                    assert!(f.endpoint, "{l}: the port decides where the password goes");
                    assert_eq!(f.default, d.default_port.to_string(), "{l}");
                }
            }
            assert_eq!(d.capabilities.tls, !d.tls_modes.is_empty(), "{l}");
            assert_eq!(
                d.capabilities.tls_prefer,
                d.tls_modes.contains(&TlsMode::Prefer),
                "{l}"
            );
            assert_eq!(d.capabilities.tls, d.ca_roots != CaRoots::None, "{l}");
            assert_eq!(
                d.capabilities.schemas,
                !d.sql.default_schema.is_empty(),
                "{l}"
            );
        }
        let count = names.len();
        names.sort_unstable();
        names.dedup();
        assert_eq!(names.len(), count, "two engines share a name: {names:?}");
    }

    /// The defaults a new profile starts with are themselves valid.
    #[test]
    fn defaults_are_valid() {
        for d in Driver::all() {
            let mut c = ConnectionConfig::new(d);
            c.username = "me".into();
            c.file_path = "/data/x.db".into();
            c.validate().expect(d.label);
            assert_eq!(c.port, d.default_port);
        }
    }

    /// A version counts as tested only when the test report names it.
    #[test]
    fn tested_versions_are_in_the_test_report() {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../TEST_REPORT.md");
        let report = std::fs::read_to_string(path).expect("TEST_REPORT.md");
        for d in Driver::all().filter(|d| d.support.level == SupportLevel::Tested) {
            for v in d.support.versions {
                assert!(
                    report.contains(&format!("{} {v}", d.label)),
                    "TEST_REPORT.md does not name {} {v}",
                    d.label
                );
            }
        }
    }

    /// The versions named for the built-in engines are the ones linked.
    #[test]
    fn linked_engines_are_the_tested_versions() {
        assert_eq!(Driver::Sqlite.support.versions, [rusqlite::version()]);
        let duckdb: String = duckdb::Connection::open_in_memory()
            .and_then(|c| c.query_row("SELECT version()", [], |r| r.get(0)))
            .expect("version");
        assert_eq!(
            Driver::DuckDb.support.versions,
            [duckdb.trim_start_matches('v')]
        );
    }

    #[test]
    fn engines_are_found_by_every_name() {
        for (name, driver) in [
            ("postgres", Driver::Postgres),
            ("postgresql", Driver::Postgres),
            ("mysql", Driver::MySql),
            ("my_sql", Driver::MySql),
            ("mariadb", Driver::MariaDb),
            ("maria_db", Driver::MariaDb),
            ("sqlite", Driver::Sqlite),
            ("duckdb", Driver::DuckDb),
            ("duck_db", Driver::DuckDb),
        ] {
            assert_eq!(Driver::from_token(name), Some(driver), "{name}");
        }
        assert_eq!(Driver::from_token("no_such_engine"), None);
        let e = serde_json::from_str::<Driver>("\"no_such_engine\"").expect_err("unknown");
        assert!(e.to_string().contains("newer version"), "{e}");
    }

    #[test]
    fn default_databases() {
        let mut c = ConnectionConfig::new(Driver::Postgres);
        c.database = "shop".into();
        assert_eq!(c.driver.default_database(&c), "shop");
        let mut c = ConnectionConfig::new(Driver::DuckDb);
        assert_eq!(c.driver.default_database(&c), "memory");
        c.file_path = "/data/facts.duckdb".into();
        assert_eq!(c.driver.default_database(&c), "facts");
        c.driver = Driver::Sqlite;
        assert_eq!(c.driver.default_database(&c), "main");
    }

    #[test]
    fn the_credential_scope_is_where_the_password_goes() {
        let mut base = ConnectionConfig::new(Driver::Postgres);
        base.host = "db.internal".into();
        base.username = "app".into();
        let scope = base.credential_scope();
        // The same place, written differently or used differently.
        for same in [
            ConnectionConfig {
                host: " DB.Internal ".into(),
                ..base.clone()
            },
            ConnectionConfig {
                database: "other".into(),
                username: "someone".into(),
                read_only: true,
                query_timeout_secs: 9,
                ..base.clone()
            },
        ] {
            assert_eq!(same.credential_scope(), scope, "{same:?}");
        }
        // Another place, or a less safe way there.
        for other in [
            ConnectionConfig {
                host: "db.internal.example".into(),
                ..base.clone()
            },
            ConnectionConfig {
                port: 5433,
                ..base.clone()
            },
            ConnectionConfig {
                driver: Driver::MySql,
                ..base.clone()
            },
            ConnectionConfig {
                auth: "token".into(),
                ..base.clone()
            },
            ConnectionConfig {
                tls: TlsConfig {
                    mode: TlsMode::Require,
                    ..Default::default()
                },
                ..base.clone()
            },
            ConnectionConfig {
                tls: TlsConfig {
                    ca_cert_path: "/ca.pem".into(),
                    ..Default::default()
                },
                ..base.clone()
            },
        ] {
            assert_ne!(other.credential_scope(), scope, "{other:?}");
        }
    }

    /// An engine with every kind of field, to test what no real one needs yet.
    static FORM: EngineDescriptor = EngineDescriptor {
        token: "form",
        config_name: "form",
        aliases: &[],
        label: "Form",
        category: Category::Other,
        summary: "test",
        adapter: engines::postgres::DESC.adapter,
        default_port: 1234,
        fields: &[
            FieldSpec {
                endpoint: true,
                required: true,
                ..FieldSpec::text(FieldKey::Host, "Host", FieldGroup::Server)
            },
            FieldSpec {
                required: true,
                ..FieldSpec::text(FieldKey::Username, "User", FieldGroup::SignIn)
            },
            FieldSpec {
                kind: FieldKind::Choice(&[("a", "Alpha"), ("b", "Beta")]),
                default: "a",
                endpoint: true,
                ..FieldSpec::text(FieldKey::Option("region"), "Region", FieldGroup::Server)
            },
            FieldSpec {
                kind: FieldKind::File { must_exist: true },
                required: true,
                only_auth: &["key"],
                ..FieldSpec::text(FieldKey::Option("key_file"), "Key file", FieldGroup::SignIn)
            },
            FieldSpec {
                required: true,
                visible_when: Some(("region", &["b"])),
                ..FieldSpec::text(FieldKey::Option("zone"), "Zone", FieldGroup::Server)
            },
            FieldSpec {
                kind: FieldKind::Number { min: 1, max: 10 },
                ..FieldSpec::text(FieldKey::Option("retries"), "Retries", FieldGroup::Advanced)
            },
            FieldSpec {
                kind: FieldKind::Bool,
                ..FieldSpec::text(FieldKey::Option("fast"), "Fast", FieldGroup::Advanced)
            },
        ],
        auth: &[
            AuthMethod {
                token: AUTH_PASSWORD,
                label: "User and password",
                help: "",
                username: Some("User"),
                secret: None,
                support: SupportLevel::Untested,
            },
            AuthMethod {
                token: "key",
                label: "Key",
                help: "",
                username: None,
                secret: None,
                support: SupportLevel::Untested,
            },
        ],
        tls_modes: &[TlsMode::VerifyFull],
        ca_roots: CaRoots::OsStore,
        capabilities: engines::postgres::DESC.capabilities,
        sql: SqlTraits::POSTGRES,
        modeling: Modeling {
            dialect: None,
            import_tested: false,
            ddl_tested: false,
        },
        default_database: DefaultDatabase::Configured,
        read_only: ReadOnlyEnforcement::ClientOnly,
        support: Support {
            level: SupportLevel::Untested,
            versions: &[],
            limits: &[],
        },
        notes: &[],
    };

    fn form() -> ConnectionConfig {
        let mut c = ConnectionConfig::new(Driver(&FORM));
        c.host = "h".into();
        c.username = "me".into();
        c
    }

    fn refusal(c: &ConnectionConfig) -> String {
        c.validate().expect_err("refused").to_string()
    }

    #[test]
    fn options_are_checked_against_the_form() {
        let set = |pairs: &[(&str, &str)]| {
            let mut c = form();
            for (k, v) in pairs {
                c.options.insert(k.to_string(), v.to_string());
            }
            c
        };
        assert_eq!(form().port, 1234);
        form().validate().expect("complete");
        assert_eq!(form().option("region"), "a", "the default");
        assert_eq!(set(&[("region", "b")]).option("region"), "b");
        assert_eq!(form().option("nothing"), "");

        // An adapter gets the value that was checked: spaces around it do
        // not count, and an empty choice, number or yes-or-no is not set.
        for (stored, used) in [(" b ", "b"), ("", "a"), ("  ", "a")] {
            let c = set(&[("region", stored), ("zone", "z")]);
            c.validate().expect(stored);
            assert_eq!(c.option("region"), used, "{stored:?}");
        }
        assert_eq!(
            set(&[("key_file", " /k.pem ")]).option("key_file"),
            "/k.pem"
        );

        let e = refusal(&set(&[("password", "x")]));
        assert!(e.contains("no setting named `password`"), "{e}");
        let e = refusal(&set(&[("host", "x")]));
        assert!(e.contains("no setting named `host`"), "{e}");
        assert!(refusal(&set(&[("region", "c")])).contains("must be a or b"));
        assert!(refusal(&set(&[("retries", "11")])).contains("from 1 to 10"));
        assert!(refusal(&set(&[("retries", "x")])).contains("from 1 to 10"));
        assert!(refusal(&set(&[("fast", "yes")])).contains("true or false"));
        set(&[("retries", "10"), ("fast", "true")])
            .validate()
            .expect("in range");

        // Required only while it is shown.
        assert!(refusal(&set(&[("region", "b")])).contains("Zone"));
        set(&[("region", "b"), ("zone", "z")])
            .validate()
            .expect("zone given");

        // A file must be local, whether or not its field is shown.
        let e = refusal(&set(&[("key_file", r"\\host\share\key.pem")]));
        assert!(e.starts_with("Key file"), "{e}");
    }

    #[test]
    fn sign_in_methods_decide_what_is_asked() {
        let mut c = form();
        c.auth = "kerberos".into();
        assert!(refusal(&c).contains("no sign-in method named `kerberos`"));
        c.auth = "key".into();
        c.username.clear();
        assert!(refusal(&c).contains("Key file"), "and no user name");
        c.options.insert("key_file".into(), "/k.pem".into());
        c.validate().expect("complete");
        c.tls.mode = TlsMode::Require;
        assert_eq!(
            refusal(&c),
            "TLS \"require\" is not available for this database; choose verify-full"
        );
        // Files have no sign-in at all.
        let mut f = ConnectionConfig::new(Driver::Sqlite);
        f.file_path = "/data/x.db".into();
        f.auth = "key".into();
        assert!(f.validate().is_err());
    }

    #[test]
    fn endpoint_options_and_sign_in_are_part_of_the_scope() {
        let base = form();
        let mut c = base.clone();
        c.options.insert("region".into(), "a".into());
        assert_eq!(c.credential_scope(), base.credential_scope(), "the default");
        c.options.insert("region".into(), "b".into());
        assert_ne!(c.credential_scope(), base.credential_scope());
        let mut c = base.clone();
        c.options.insert("retries".into(), "3".into());
        assert_eq!(c.credential_scope(), base.credential_scope());
        // No choice of values can make two places look like one.
        let mut a = base.clone();
        a.host = "h\",\"region\":\"b".into();
        assert_ne!(a.credential_scope(), base.credential_scope());
    }

    #[test]
    fn sign_in_and_options_are_written_only_when_they_say_something() {
        let mut c = ConnectionConfig::new(Driver::Postgres);
        let plain = serde_json::to_string(&c).expect("write");
        assert!(!plain.contains("auth") && !plain.contains("options"));
        c.auth = "token".into();
        c.options.insert("b".into(), "2".into());
        c.options.insert("a".into(), "1".into());
        let full = serde_json::to_string(&c).expect("write");
        assert!(
            full.ends_with(r#""auth":"token","options":{"a":"1","b":"2"}}"#),
            "{full}"
        );
        let again: ConnectionConfig = serde_json::from_str(&full).expect("read");
        assert_eq!(again, c);
    }
}
