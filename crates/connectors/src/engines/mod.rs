//! One descriptor per database a person can pick.

use crate::registry::{AUTH_PASSWORD, AuthMethod, Driver, SecretSpec, SupportLevel};
use crate::registry::{FieldGroup, FieldKey, FieldKind, FieldSpec};

pub(crate) mod duckdb;
pub(crate) mod mariadb;
pub(crate) mod mysql;
pub(crate) mod postgres;
pub(crate) mod sqlite;

/// Every engine, in the order the picker lists them.
pub(crate) static ALL: [Driver; 5] = [
    Driver::Postgres,
    Driver::MySql,
    Driver::MariaDb,
    Driver::Sqlite,
    Driver::DuckDb,
];

// ---- parts that engines share ---------------------------------------------------

const HOST: FieldSpec = FieldSpec {
    required: true,
    default: "localhost",
    endpoint: true,
    ..FieldSpec::text(FieldKey::Host, "Host", FieldGroup::Server)
};

/// The port field; `default` is the engine's own port.
const fn port(default: &'static str) -> FieldSpec {
    FieldSpec {
        kind: FieldKind::Number {
            min: 1,
            max: 65_535,
        },
        required: true,
        default,
        endpoint: true,
        ..FieldSpec::text(FieldKey::Port, "Port", FieldGroup::Server)
    }
}

const DATABASE: FieldSpec = FieldSpec::text(FieldKey::Database, "Database", FieldGroup::Server);

const USERNAME: FieldSpec = FieldSpec {
    required: true,
    ..FieldSpec::text(FieldKey::Username, "User", FieldGroup::SignIn)
};

/// The database file field; `extensions` are offered first when browsing.
const fn file(extensions: &'static [&'static str]) -> FieldSpec {
    FieldSpec {
        kind: FieldKind::File { must_exist: true },
        required: true,
        file_extensions: extensions,
        ..FieldSpec::text(FieldKey::FilePath, "File path", FieldGroup::Server)
    }
}

/// User and password. An empty password is allowed: a server may trust the
/// user, or ask for a client certificate.
const PASSWORD: AuthMethod = AuthMethod {
    token: AUTH_PASSWORD,
    label: "User and password",
    help: "",
    username: Some("User"),
    secret: Some(SecretSpec {
        label: "Password",
        required: false,
    }),
    support: SupportLevel::Tested,
};
