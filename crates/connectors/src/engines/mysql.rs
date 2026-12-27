//! MySQL, and what MariaDB shares with it.

use super::{DATABASE, HOST, PASSWORD, USERNAME, port};
use crate::adapters;
use crate::registry::{
    CaRoots, Category, DefaultDatabase, EngineDescriptor, Modeling, ReadOnlyEnforcement, Support,
    SupportLevel,
};
use crate::{Capabilities, TlsMode};
use hds_file_engine::sql_traits::SqlTraits;

pub(crate) static DESC: EngineDescriptor = EngineDescriptor {
    token: "mysql",
    config_name: "my_sql",
    aliases: &[],
    label: "MySQL",
    category: Category::Relational,
    summary: "Open-source relational database server",
    adapter: &adapters::mysql::MySqlAdapter,
    default_port: 3306,
    fields: &[HOST, port("3306"), DATABASE, USERNAME],
    auth: &[PASSWORD],
    tls_modes: &[TlsMode::Disable, TlsMode::Require, TlsMode::VerifyFull],
    ca_roots: CaRoots::MozillaPlusFile,
    capabilities: CAPABILITIES,
    sql: SqlTraits::MYSQL,
    modeling: Modeling {
        dialect: Some("mysql"),
        import_tested: true,
        ddl_tested: true,
    },
    default_database: DefaultDatabase::Configured,
    read_only: ReadOnlyEnforcement::ServerEnforced,
    support: Support {
        level: SupportLevel::Tested,
        versions: &["8.4"],
        limits: &["Encrypted connections were not tested."],
    },
    notes: &[],
};

pub(super) const CAPABILITIES: Capabilities = Capabilities {
    multiple_databases: true,
    schemas: false,
    views: true,
    materialized_views: false,
    functions: true,
    procedures: true,
    routine_arguments: false,
    sequences: false,
    indexes: true,
    foreign_keys: true,
    check_constraints: true,
    table_ddl: true,
    tls: true,
    tls_prefer: false,
    cancel: true,
    read_only: true,
};
