//! What differs between the SQL dialects a model can target, as data. DDL,
//! comparison and validation ask the [`Profile`] and not the dialect's name;
//! only the spelling of types and of `ALTER TABLE` is code, in matches
//! without a wildcard, so that a new dialect cannot be forgotten.

use hds_file_engine::sql_traits::SqlTraits;

use crate::model::{Dialect, RefAction};

/// The longest name a dialect accepts.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NameLimit {
    Bytes(usize),
    Chars(usize),
}

impl NameLimit {
    pub fn fits(self, name: &str) -> bool {
        match self {
            NameLimit::Bytes(n) => name.len() <= n,
            NameLimit::Chars(n) => name.chars().count() <= n,
        }
    }

    /// `name` without the characters at its end that do not fit when
    /// `reserve` more bytes (or characters) follow.
    pub(crate) fn cut(self, name: &str, reserve: usize) -> &str {
        let end = match self {
            NameLimit::Bytes(n) => {
                let mut end = n.saturating_sub(reserve).min(name.len());
                while !name.is_char_boundary(end) {
                    end -= 1;
                }
                end
            }
            NameLimit::Chars(n) => name
                .char_indices()
                .nth(n.saturating_sub(reserve))
                .map_or(name.len(), |(i, _)| i),
        };
        &name[..end]
    }
}

impl std::fmt::Display for NameLimit {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            NameLimit::Bytes(n) => write!(f, "{n} bytes"),
            NameLimit::Chars(n) => write!(f, "{n} characters"),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ForeignKeys {
    /// `ALTER TABLE` adds and drops them.
    Alterable,
    /// Only `CREATE TABLE` can say them.
    CreateOnly,
}

impl ForeignKeys {
    pub fn token(self) -> &'static str {
        match self {
            ForeignKeys::Alterable => "alterable",
            ForeignKeys::CreateOnly => "create_only",
        }
    }
}

/// How an existing column is changed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AlterStyle {
    /// `ALTER COLUMN … TYPE / SET DEFAULT / SET NOT NULL`, one thing at a time.
    PerProperty,
    /// `MODIFY COLUMN`, which drops whatever it does not repeat.
    Restate,
    /// Not without building the table anew.
    Rebuild,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GeneratedStyle {
    /// `STORED` (what is written when the model does not say) and `VIRTUAL`.
    StoredOrVirtual,
    VirtualOnly,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IdentityStyle {
    /// `GENERATED … AS IDENTITY`
    Standard,
    /// `AUTO_INCREMENT`: one column, which must begin a key.
    AutoIncrement,
    /// `INTEGER PRIMARY KEY AUTOINCREMENT`: only the whole primary key.
    PrimaryKey,
    None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CommentStyle {
    /// `COMMENT ON …`
    Statement,
    /// In the definition of the table and the column.
    Inline,
    None,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Profile {
    pub dialect: Dialect,
    pub label: &'static str,
    /// How names and values are quoted.
    pub sql: SqlTraits,
    /// `None`: no limit.
    pub max_name: Option<NameLimit>,
    /// A table can be qualified: by its schema, or on MySQL its database.
    pub schemas: bool,
    pub foreign_keys: ForeignKeys,
    /// Tables can refer to each other in a circle.
    pub deferred_cycles: bool,
    pub on_delete: &'static [RefAction],
    pub on_update: &'static [RefAction],
    /// RESTRICT and NO ACTION do the same.
    pub restrict_is_no_action: bool,
    pub alter: AlterStyle,
    pub generated: GeneratedStyle,
    pub identity: IdentityStyle,
    pub comments: CommentStyle,
    /// Types to offer beside the portable ones.
    pub native_types: &'static [&'static str],
}

const ALL_ACTIONS: &[RefAction] = &[
    RefAction::NoAction,
    RefAction::Restrict,
    RefAction::Cascade,
    RefAction::SetNull,
    RefAction::SetDefault,
];

static SQLITE: Profile = Profile {
    dialect: Dialect::Sqlite,
    label: "SQLite",
    sql: SqlTraits::SQLITE,
    max_name: None,
    // A schema is another file there, and a model targets one file.
    schemas: false,
    foreign_keys: ForeignKeys::CreateOnly,
    // Keys are checked when rows change, not when tables are created.
    deferred_cycles: true,
    on_delete: ALL_ACTIONS,
    on_update: ALL_ACTIONS,
    restrict_is_no_action: false,
    alter: AlterStyle::Rebuild,
    generated: GeneratedStyle::StoredOrVirtual,
    identity: IdentityStyle::PrimaryKey,
    comments: CommentStyle::None,
    native_types: &["INTEGER", "REAL", "NUMERIC", "TEXT", "BLOB"],
};

static POSTGRES: Profile = Profile {
    dialect: Dialect::Postgres,
    label: "PostgreSQL",
    sql: SqlTraits::POSTGRES,
    max_name: Some(NameLimit::Bytes(63)),
    schemas: true,
    foreign_keys: ForeignKeys::Alterable,
    deferred_cycles: true,
    on_delete: ALL_ACTIONS,
    on_update: ALL_ACTIONS,
    restrict_is_no_action: false,
    alter: AlterStyle::PerProperty,
    generated: GeneratedStyle::StoredOrVirtual,
    identity: IdentityStyle::Standard,
    comments: CommentStyle::Statement,
    native_types: &[
        "smallint",
        "integer",
        "bigint",
        "numeric(18,2)",
        "real",
        "double precision",
        "money",
        "character varying(255)",
        "text",
        "boolean",
        "date",
        "time without time zone",
        "timestamp without time zone",
        "timestamp with time zone",
        "interval",
        "uuid",
        "json",
        "jsonb",
        "bytea",
        "inet",
        "integer[]",
        "text[]",
        "tsvector",
    ],
};

static MYSQL: Profile = Profile {
    dialect: Dialect::Mysql,
    label: "MySQL / MariaDB",
    sql: SqlTraits::MYSQL,
    max_name: Some(NameLimit::Chars(64)),
    schemas: true,
    foreign_keys: ForeignKeys::Alterable,
    deferred_cycles: true,
    // InnoDB refuses SET DEFAULT.
    on_delete: &[
        RefAction::NoAction,
        RefAction::Restrict,
        RefAction::Cascade,
        RefAction::SetNull,
    ],
    on_update: &[
        RefAction::NoAction,
        RefAction::Restrict,
        RefAction::Cascade,
        RefAction::SetNull,
    ],
    restrict_is_no_action: true,
    alter: AlterStyle::Restate,
    generated: GeneratedStyle::StoredOrVirtual,
    identity: IdentityStyle::AutoIncrement,
    comments: CommentStyle::Inline,
    native_types: &[
        "tinyint(1)",
        "tinyint",
        "smallint",
        "mediumint",
        "int",
        "int unsigned",
        "bigint",
        "bigint unsigned",
        "decimal(18,2)",
        "float",
        "double",
        "char(1)",
        "varchar(255)",
        "text",
        "mediumtext",
        "longtext",
        "enum('a','b')",
        "date",
        "time",
        "datetime",
        "timestamp",
        "year",
        "json",
        "binary(16)",
        "varbinary(255)",
        "blob",
        "longblob",
    ],
};

static DUCKDB: Profile = Profile {
    dialect: Dialect::Duckdb,
    label: "DuckDB",
    sql: SqlTraits::DUCKDB,
    max_name: None,
    schemas: true,
    foreign_keys: ForeignKeys::CreateOnly,
    deferred_cycles: false,
    on_delete: &[RefAction::NoAction, RefAction::Restrict],
    on_update: &[RefAction::NoAction, RefAction::Restrict],
    restrict_is_no_action: true,
    alter: AlterStyle::PerProperty,
    generated: GeneratedStyle::VirtualOnly,
    identity: IdentityStyle::None,
    comments: CommentStyle::Statement,
    native_types: &[
        "TINYINT",
        "SMALLINT",
        "INTEGER",
        "BIGINT",
        "HUGEINT",
        "UINTEGER",
        "UBIGINT",
        "DECIMAL(18,3)",
        "FLOAT",
        "DOUBLE",
        "VARCHAR",
        "BOOLEAN",
        "DATE",
        "TIME",
        "TIMESTAMP",
        "TIMESTAMP WITH TIME ZONE",
        "INTERVAL",
        "UUID",
        "JSON",
        "BLOB",
        "INTEGER[]",
        "VARCHAR[]",
        "STRUCT(a INTEGER, b VARCHAR)",
        "MAP(VARCHAR, INTEGER)",
    ],
};

pub fn profile(dialect: Dialect) -> &'static Profile {
    match dialect {
        Dialect::Sqlite => &SQLITE,
        Dialect::Postgres => &POSTGRES,
        Dialect::Mysql => &MYSQL,
        Dialect::Duckdb => &DUCKDB,
    }
}

impl Dialect {
    pub const ALL: [Dialect; 4] = [
        Dialect::Sqlite,
        Dialect::Postgres,
        Dialect::Mysql,
        Dialect::Duckdb,
    ];

    pub fn profile(self) -> &'static Profile {
        profile(self)
    }

    /// The DDL and the changes of this dialect ran on a real database: that
    /// of one of the engines at least.
    pub fn ddl_tested(self) -> bool {
        hds_connectors::Driver::all()
            .any(|d| Dialect::from_driver(d) == Some(self) && d.modeling.ddl_tested)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn profiles_belong_to_their_dialect_and_offer_types_they_accept() {
        for d in Dialect::ALL {
            let p = d.profile();
            assert_eq!(p.dialect, d);
            assert!(d.ddl_tested(), "{d:?}");
            assert_eq!(p.on_delete[0], RefAction::NoAction);
            for t in p.native_types {
                crate::types::parse_type(t, Some(d)).unwrap_or_else(|e| panic!("{d:?} {t}: {e}"));
            }
        }
    }

    #[test]
    fn names_are_cut_at_characters() {
        let name = "a".to_string() + &"ä".repeat(40);
        assert_eq!(NameLimit::Bytes(63).cut(&name, 0).len(), 63);
        assert_eq!(NameLimit::Bytes(64).cut(&name, 0).len(), 63);
        assert_eq!(NameLimit::Bytes(64).cut(&name, 2).len(), 61);
        assert_eq!(NameLimit::Chars(10).cut(&name, 2).chars().count(), 8);
        assert_eq!(NameLimit::Chars(64).cut(&name, 0), name);
        assert!(!NameLimit::Bytes(64).fits(&name));
        assert!(NameLimit::Chars(64).fits(&name));
    }
}
