//! PostgreSQL.

use super::{DATABASE, HOST, PASSWORD, USERNAME, port};
use crate::adapters;
use crate::registry::{
    CaRoots, Category, DefaultDatabase, EngineDescriptor, Modeling, ReadOnlyEnforcement, Support,
    SupportLevel,
};
use crate::{Capabilities, TlsMode};
use hds_file_engine::sql_traits::SqlTraits;

pub(crate) static DESC: EngineDescriptor = EngineDescriptor {
    token: "postgres",
    config_name: "postgres",
    aliases: &["postgresql", "psql", "pg"],
    label: "PostgreSQL",
    category: Category::Relational,
    summary: "Open-source relational database server",
    adapter: &adapters::postgres::PostgresAdapter,
    default_port: 5432,
    fields: &[HOST, port("5432"), DATABASE, USERNAME],
    auth: &[PASSWORD],
    tls_modes: &[
        TlsMode::Disable,
        TlsMode::Prefer,
        TlsMode::Require,
        TlsMode::VerifyFull,
    ],
    ca_roots: CaRoots::OsStore,
    capabilities: Capabilities {
        multiple_databases: true,
        schemas: true,
        views: true,
        materialized_views: true,
        functions: true,
        procedures: true,
        routine_arguments: true,
        sequences: true,
        indexes: true,
        foreign_keys: true,
        check_constraints: true,
        table_ddl: false,
        tls: true,
        tls_prefer: true,
        cancel: true,
        read_only: true,
    },
    sql: SqlTraits::POSTGRES,
    modeling: Modeling {
        dialect: Some("postgres"),
        import_tested: true,
        ddl_tested: true,
    },
    default_database: DefaultDatabase::Configured,
    read_only: ReadOnlyEnforcement::ServerEnforced,
    support: Support {
        level: SupportLevel::Tested,
        versions: &["16"],
        limits: &["Signing in with a client certificate was not tested."],
    },
    notes: &[],
};
