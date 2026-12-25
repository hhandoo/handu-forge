//! DuckDB database files.

use super::file;
use crate::Capabilities;
use crate::adapters;
use crate::registry::{
    CaRoots, Category, DefaultDatabase, EngineDescriptor, Modeling, ReadOnlyEnforcement, Support,
    SupportLevel,
};
use hds_file_engine::sql_traits::SqlTraits;

pub(crate) static DESC: EngineDescriptor = EngineDescriptor {
    token: "duckdb",
    config_name: "duck_db",
    aliases: &["ddb"],
    label: "DuckDB",
    category: Category::LocalFile,
    summary: "Analytical database in one file on this computer",
    adapter: &adapters::duckdb::DuckDbAdapter,
    default_port: 0,
    fields: &[file(&["duckdb", "ddb", "db"])],
    auth: &[],
    tls_modes: &[],
    ca_roots: CaRoots::None,
    capabilities: Capabilities {
        multiple_databases: true,
        schemas: true,
        views: true,
        materialized_views: false,
        functions: false,
        procedures: false,
        routine_arguments: false,
        sequences: true,
        indexes: true,
        foreign_keys: true,
        check_constraints: true,
        table_ddl: true,
        tls: false,
        tls_prefer: false,
        cancel: true,
        read_only: true,
    },
    sql: SqlTraits::DUCKDB,
    modeling: Modeling {
        dialect: Some("duckdb"),
        import_tested: true,
        ddl_tested: true,
    },
    default_database: DefaultDatabase::FileStem,
    read_only: ReadOnlyEnforcement::ServerEnforced,
    support: Support {
        level: SupportLevel::Tested,
        versions: &["2.0.1"],
        limits: &[],
    },
    notes: &[],
};
