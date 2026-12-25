//! How SQL is written for a database, as data: quoting, row limits, table
//! names and `EXPLAIN`. The registry of `hds-connectors` gives every engine
//! one [`SqlTraits`], so code that builds SQL asks it instead of the engine's
//! name.
//!
//! [`SqlTraits::ident`] and [`SqlTraits::literal`] are the boundary between
//! values and code in the SQL this application writes: everything that comes
//! from a user, a rule or a catalogue goes through one of them.

use crate::sql_refs::SqlDialect;
use crate::sql_text::{self, Dialect};

/// How a name is quoted. The closing character is doubled inside it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Quote {
    /// `"name"`
    Double,
    /// `` `name` ``
    Backtick,
    /// `[name]`
    Bracket,
}

impl Quote {
    pub const fn open(self) -> &'static str {
        match self {
            Quote::Double => "\"",
            Quote::Backtick => "`",
            Quote::Bracket => "[",
        }
    }

    pub const fn close(self) -> &'static str {
        match self {
            Quote::Double => "\"",
            Quote::Backtick => "`",
            Quote::Bracket => "]",
        }
    }
}

/// How a query is limited to its first rows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Limit {
    /// `… LIMIT n`
    LimitN,
    /// `SELECT TOP (n) …`
    Top,
    /// `… FETCH FIRST n ROWS ONLY`
    FetchFirst,
}

/// Which parts qualify a table's name.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Naming {
    /// `schema.table`: a connection sees one database.
    SchemaTable,
    /// `database.table`: the engine has no schemas.
    DbTable,
    /// `database.schema.table`
    DbSchemaTable,
}

/// How a text value is written.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StrLit {
    /// `'…'` with `'` doubled; a backslash is a plain character.
    Standard,
    /// `'…'` with `'` and `\` doubled: the engine reads backslash escapes.
    BackslashDoubled,
    /// Standard, but text with a backslash as `E'…'` with it doubled:
    /// PostgreSQL reads backslashes in `'…'` when
    /// `standard_conforming_strings` is off (security scan C21), and `E'…'`
    /// the same way whatever that setting is.
    PgEscape,
}

/// How a statement's plan is asked for without running it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Explain {
    /// These words before the statement.
    Prefix(&'static str),
    /// Not offered.
    None,
}

/// How one engine's SQL is read and written.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SqlTraits {
    /// The rules that split and check its text.
    pub lexer: Dialect,
    /// The grammar that reads its statements (lineage, "is this a query").
    pub parser: SqlDialect,
    pub quote: Quote,
    pub limit: Limit,
    pub naming: Naming,
    /// The schema a table without one is in; empty for engines without
    /// schemas.
    pub default_schema: &'static str,
    pub string: StrLit,
    pub explain: Explain,
}

impl SqlTraits {
    pub const POSTGRES: SqlTraits = SqlTraits {
        lexer: Dialect::Postgres,
        parser: SqlDialect::Postgres,
        quote: Quote::Double,
        limit: Limit::LimitN,
        naming: Naming::SchemaTable,
        default_schema: "public",
        string: StrLit::PgEscape,
        explain: Explain::Prefix("EXPLAIN"),
    };

    /// MySQL and MariaDB.
    pub const MYSQL: SqlTraits = SqlTraits {
        lexer: Dialect::MySql,
        parser: SqlDialect::Mysql,
        quote: Quote::Backtick,
        limit: Limit::LimitN,
        naming: Naming::DbTable,
        default_schema: "",
        string: StrLit::BackslashDoubled,
        explain: Explain::Prefix("EXPLAIN"),
    };

    pub const SQLITE: SqlTraits = SqlTraits {
        lexer: Dialect::Sqlite,
        parser: SqlDialect::Sqlite,
        quote: Quote::Double,
        limit: Limit::LimitN,
        naming: Naming::DbTable,
        default_schema: "",
        string: StrLit::Standard,
        explain: Explain::Prefix("EXPLAIN QUERY PLAN"),
    };

    /// DuckDB files, warehouses and Local DuckDB.
    pub const DUCKDB: SqlTraits = SqlTraits {
        lexer: Dialect::DuckDb,
        parser: SqlDialect::Duckdb,
        quote: Quote::Double,
        limit: Limit::LimitN,
        naming: Naming::DbSchemaTable,
        default_schema: "main",
        string: StrLit::Standard,
        explain: Explain::Prefix("EXPLAIN"),
    };

    /// A quoted name.
    pub fn ident(&self, name: &str) -> String {
        let (open, close) = (self.quote.open(), self.quote.close());
        format!("{open}{}{close}", name.replace(close, &close.repeat(2)))
    }

    /// A quoted text value.
    pub fn literal(&self, value: &str) -> String {
        let escaped = || value.replace('\\', "\\\\").replace('\'', "''");
        match self.string {
            StrLit::BackslashDoubled => format!("'{}'", escaped()),
            StrLit::PgEscape if value.contains('\\') => format!("E'{}'", escaped()),
            StrLit::Standard | StrLit::PgEscape => sql_text::quote_literal(value),
        }
    }

    /// A table's name, qualified and quoted as the engine needs it. An empty
    /// `schema` is the engine's default one.
    pub fn table(&self, database: &str, schema: &str, name: &str) -> String {
        let schema = if schema.is_empty() {
            self.default_schema
        } else {
            schema
        };
        let parts: &[&str] = match self.naming {
            Naming::SchemaTable => &[schema, name],
            Naming::DbTable => &[database, name],
            Naming::DbSchemaTable => &[database, schema, name],
        };
        parts
            .iter()
            .map(|p| self.ident(p))
            .collect::<Vec<_>>()
            .join(".")
    }

    /// `SELECT columns from_and_rest`, limited to its first `n` rows.
    /// `from_and_rest` starts with `FROM` and holds no limit of its own.
    pub fn select_top(&self, columns: &str, from_and_rest: &str, n: usize) -> String {
        match self.limit {
            Limit::LimitN => format!("SELECT {columns} {from_and_rest} LIMIT {n}"),
            Limit::Top => format!("SELECT TOP ({n}) {columns} {from_and_rest}"),
            Limit::FetchFirst => {
                format!("SELECT {columns} {from_and_rest} FETCH FIRST {n} ROWS ONLY")
            }
        }
    }

    /// The first `n` rows of a whole query someone else wrote. It stands on
    /// its own lines, so a trailing comment cannot hide the closing
    /// parenthesis.
    ///
    /// With [`Limit::Top`] the query is returned as it is (that SQL allows
    /// neither `WITH` nor a bare `ORDER BY` inside parentheses), so the
    /// caller must stop reading after `n` rows itself.
    pub fn first_rows(&self, query: &str, n: usize) -> String {
        match self.limit {
            Limit::LimitN => format!("SELECT * FROM (\n{query}\n) hds_q LIMIT {n}"),
            Limit::Top => query.to_string(),
            Limit::FetchFirst => {
                format!("SELECT * FROM (\n{query}\n) hds_q FETCH FIRST {n} ROWS ONLY")
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const BRACKETS: SqlTraits = SqlTraits {
        quote: Quote::Bracket,
        limit: Limit::Top,
        naming: Naming::DbSchemaTable,
        default_schema: "dbo",
        explain: Explain::None,
        ..SqlTraits::SQLITE
    };

    #[test]
    fn names_are_quoted_and_their_quotes_doubled() {
        assert_eq!(SqlTraits::POSTGRES.ident("a\"b`c]"), "\"a\"\"b`c]\"");
        assert_eq!(SqlTraits::MYSQL.ident("a\"b`c]"), "`a\"b``c]`");
        assert_eq!(BRACKETS.ident("a\"b`c]"), "[a\"b`c]]]");
    }

    #[test]
    fn values_are_quoted_for_each_database() {
        let v = r"it's \x";
        assert_eq!(SqlTraits::MYSQL.literal(v), r"'it''s \\x'");
        assert_eq!(SqlTraits::POSTGRES.literal(v), r"E'it''s \\x'");
        assert_eq!(SqlTraits::POSTGRES.literal("it's"), "'it''s'");
        assert_eq!(SqlTraits::SQLITE.literal(v), r"'it''s \x'");
        assert_eq!(SqlTraits::DUCKDB.literal(v), r"'it''s \x'");
    }

    /// The engine's own splitter reads a name or value back as one token,
    /// whatever it holds.
    #[test]
    fn quoted_text_is_one_token() {
        use crate::sql_text::{TokenKind, tokenize};
        for t in [
            SqlTraits::POSTGRES,
            SqlTraits::MYSQL,
            SqlTraits::SQLITE,
            SqlTraits::DUCKDB,
        ] {
            for text in ["'; DROP TABLE t; --", "\\'; x", "a\"`]b", "\\", "/*", "$$"] {
                for (sql, kinds) in [
                    (t.ident(text), &[TokenKind::QuotedIdent][..]),
                    (t.literal(text), &[TokenKind::Str, TokenKind::EscapeStr][..]),
                ] {
                    let tokens = tokenize(&sql, t.lexer);
                    assert_eq!(tokens.len(), 1, "{:?} {sql}", t.lexer);
                    assert!(tokens[0].closed, "{:?} {sql}", t.lexer);
                    assert!(kinds.contains(&tokens[0].kind), "{:?} {sql}", t.lexer);
                }
            }
        }
    }

    #[test]
    fn tables_are_qualified_as_each_engine_needs() {
        let all = |db: &str, schema: &str| {
            [
                SqlTraits::POSTGRES,
                SqlTraits::MYSQL,
                SqlTraits::SQLITE,
                SqlTraits::DUCKDB,
                BRACKETS,
            ]
            .map(|t| t.table(db, schema, "t"))
        };
        assert_eq!(
            all("d", "s"),
            [
                "\"s\".\"t\"",
                "`d`.`t`",
                "\"d\".\"t\"",
                "\"d\".\"s\".\"t\"",
                "[d].[s].[t]"
            ]
        );
        assert_eq!(
            all("d", ""),
            [
                "\"public\".\"t\"",
                "`d`.`t`",
                "\"d\".\"t\"",
                "\"d\".\"main\".\"t\"",
                "[d].[dbo].[t]"
            ]
        );
    }

    #[test]
    fn row_limits_are_written_where_the_engine_wants_them() {
        let fetch = SqlTraits {
            limit: Limit::FetchFirst,
            ..SqlTraits::POSTGRES
        };
        let top = |t: SqlTraits| t.select_top("a, b", "FROM t WHERE a > 1", 5);
        assert_eq!(
            top(SqlTraits::POSTGRES),
            "SELECT a, b FROM t WHERE a > 1 LIMIT 5"
        );
        assert_eq!(top(BRACKETS), "SELECT TOP (5) a, b FROM t WHERE a > 1");
        assert_eq!(
            top(fetch),
            "SELECT a, b FROM t WHERE a > 1 FETCH FIRST 5 ROWS ONLY"
        );
        let q = "SELECT 1 -- one";
        assert_eq!(
            SqlTraits::MYSQL.first_rows(q, 1),
            "SELECT * FROM (\nSELECT 1 -- one\n) hds_q LIMIT 1"
        );
        assert_eq!(BRACKETS.first_rows(q, 1), q);
        assert_eq!(
            fetch.first_rows(q, 1),
            "SELECT * FROM (\nSELECT 1 -- one\n) hds_q FETCH FIRST 1 ROWS ONLY"
        );
    }
}
