//! SQLite database files.

use super::file;
use crate::Capabilities;
use crate::adapters;
use crate::registry::{
    CaRoots, Category, DefaultDatabase, EngineDescriptor, Modeling, ReadOnlyEnforcement, Support,
    SupportLevel,
};
use hds_file_engine::sql_traits::SqlTraits;

pub(crate) static DESC: EngineDescriptor = EngineDescriptor {
    token: "sqlite",
    config_name: "sqlite",
    aliases: &["sqlite3"],
    label: "SQLite",
    category: Category::LocalFile,
    summary: "Relational database in one file on this computer",
    adapter: &adapters::sqlite::SqliteAdapter,
    default_port: 0,
    fields: &[file(&["sqlite", "sqlite3", "db"])],
    auth: &[],
    tls_modes: &[],
    ca_roots: CaRoots::None,
    capabilities: Capabilities {
        multiple_databases: true, // attached databases
        schemas: false,
        views: true,
        materialized_views: false,
        functions: false,
        procedures: false,
        routine_arguments: false,
        sequences: false,
        indexes: true,
        foreign_keys: true,
        check_constraints: false,
        table_ddl: true,
        tls: false,
        tls_prefer: false,
        cancel: true,
        read_only: true,
    },
    sql: SqlTraits::SQLITE,
    modeling: Modeling {
        dialect: Some("sqlite"),
        import_tested: true,
        ddl_tested: true,
    },
    default_database: DefaultDatabase::Fixed("main"),
    read_only: ReadOnlyEnforcement::ServerEnforced,
    support: Support {
        level: SupportLevel::Tested,
        versions: &["3.55.0"],
        limits: &[],
    },
    notes: &[],
};
