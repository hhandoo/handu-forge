//! The structure of MySQL and MariaDB tables, from `information_schema`.
//!
//! The two servers write the same facts differently. What leaves this module
//! is written as a column definition would write it on that server, so it
//! can go into DDL: text defaults are quoted, expressions are not escaped.

use super::mysql::{MySqlConnector, ServerKind};
use crate::util::{describe_in_batches, fk_actions};
use crate::{
    ColumnInfo, ConnectorError, ConnectorResult, ConstraintInfo, ConstraintKind, DescribedTable,
    Generated, Identity, IndexInfo, TableDetails,
};
use hds_file_engine::sql_traits::SqlTraits;
use mysql::Value;
use std::collections::HashMap;

type Cells = Vec<Option<String>>;

impl MySqlConnector {
    pub(super) fn describe_tables(
        &mut self,
        database: &str,
        names: &[String],
    ) -> ConnectorResult<Vec<DescribedTable>> {
        describe_in_batches(names, |batch| self.read_tables(database, batch))
    }

    /// The structure of `names`, in that order, without their DDL: one query
    /// for each view of the catalogue, joined here.
    pub(super) fn read_tables(
        &mut self,
        database: &str,
        names: &[String],
    ) -> ConnectorResult<Vec<DescribedTable>> {
        let kind = self.server;
        let marks = vec!["?"; names.len()].join(", ");
        let params: Vec<Value> = std::iter::once(database)
            .chain(names.iter().map(String::as_str))
            .map(Value::from)
            .collect();
        let here = format!("TABLE_SCHEMA = ? AND TABLE_NAME IN ({marks})");

        let mut tables: HashMap<String, TableDetails> = HashMap::new();
        let mut collations: HashMap<String, String> = HashMap::new();
        for r in self.rows(
            &format!(
                "SELECT TABLE_NAME, TABLE_TYPE, TABLE_COMMENT, TABLE_COLLATION \
                 FROM information_schema.TABLES WHERE {here}"
            ),
            params.clone(),
        )? {
            let name = text(&r, 0);
            // A view's comment is the word VIEW.
            let comment = if text(&r, 1) == "VIEW" {
                String::new()
            } else {
                text(&r, 2)
            };
            collations.extend(cell(&r, 3).map(|c| (name.clone(), c)));
            tables.insert(
                name,
                TableDetails {
                    comment,
                    ..Default::default()
                },
            );
        }

        for r in self.rows(
            &format!(
                "SELECT TABLE_NAME, COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT, \
                        COLUMN_KEY, EXTRA, GENERATION_EXPRESSION, COLUMN_COMMENT, COLLATION_NAME \
                 FROM information_schema.COLUMNS WHERE {here} \
                 ORDER BY TABLE_NAME, ORDINAL_POSITION"
            ),
            params.clone(),
        )? {
            let table_name = text(&r, 0);
            if let Some(table) = tables.get_mut(&table_name) {
                let default = collations.get(&table_name);
                table.columns.push(column(kind, default, &r));
            }
        }

        for r in self.rows(
            &format!(
                "SELECT TABLE_NAME, INDEX_NAME, NON_UNIQUE, COLUMN_NAME \
                 FROM information_schema.STATISTICS WHERE {here} \
                 ORDER BY TABLE_NAME, INDEX_NAME, SEQ_IN_INDEX"
            ),
            params.clone(),
        )? {
            let Some(table) = tables.get_mut(&text(&r, 0)) else {
                continue;
            };
            let name = text(&r, 1);
            let column = cell(&r, 3).unwrap_or_else(|| "(expression)".into());
            match table.indexes.last_mut() {
                Some(last) if last.name == name => last.columns.push(column),
                _ => table.indexes.push(IndexInfo {
                    primary: name == "PRIMARY",
                    unique: text(&r, 2) == "0",
                    name,
                    columns: vec![column],
                    definition: String::new(),
                }),
            }
        }

        self.read_constraints(&here, &params, &mut tables)?;
        match self.check_clauses(&here, &params) {
            Ok(clauses) => {
                for (table, name, clause) in clauses {
                    if let Some(c) = tables
                        .get_mut(&table)
                        .into_iter()
                        .flat_map(|t| &mut t.constraints)
                        .find(|c| c.kind == ConstraintKind::Check && c.name == name)
                    {
                        c.definition = format!("CHECK ({clause})");
                    }
                }
            }
            Err(e) if e.stops_everything() => return Err(e),
            // Servers before MySQL 8.0.16 / MariaDB 10.2 have no such view.
            Err(e) => tracing::warn!(error = %e, "check constraint definitions unavailable"),
        }

        Ok(names
            .iter()
            .map(|name| DescribedTable {
                name: name.clone(),
                result: find(&tables, name)
                    .filter(|t| !t.columns.is_empty())
                    .cloned()
                    .ok_or_else(|| missing(database, name)),
            })
            .collect())
    }

    /// Keys, their columns and what foreign keys do. A foreign key may have
    /// the name of a unique key of the same table, so rows are matched by
    /// name and by whether they refer to another table.
    fn read_constraints(
        &mut self,
        here: &str,
        params: &[Value],
        tables: &mut HashMap<String, TableDetails>,
    ) -> ConnectorResult<()> {
        let enforced = if self.server.has_enforced() {
            "ENFORCED"
        } else {
            "'YES'"
        };
        for r in self.rows(
            &format!(
                "SELECT TABLE_NAME, CONSTRAINT_NAME, CONSTRAINT_TYPE, {enforced} \
                 FROM information_schema.TABLE_CONSTRAINTS WHERE {here} \
                 ORDER BY TABLE_NAME, CONSTRAINT_NAME, CONSTRAINT_TYPE"
            ),
            params.to_vec(),
        )? {
            let kind = match text(&r, 2).as_str() {
                "PRIMARY KEY" => ConstraintKind::PrimaryKey,
                "FOREIGN KEY" => ConstraintKind::ForeignKey,
                "UNIQUE" => ConstraintKind::Unique,
                "CHECK" => ConstraintKind::Check,
                _ => continue,
            };
            if let Some(table) = tables.get_mut(&text(&r, 0)) {
                table.constraints.push(ConstraintInfo {
                    enforced: text(&r, 3) != "NO",
                    ..ConstraintInfo::new(text(&r, 1), kind, Vec::new())
                });
            }
        }
        for r in self.rows(
            &format!(
                "SELECT TABLE_NAME, CONSTRAINT_NAME, COLUMN_NAME, REFERENCED_TABLE_SCHEMA, \
                        REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME \
                 FROM information_schema.KEY_COLUMN_USAGE WHERE {here} \
                 ORDER BY TABLE_NAME, CONSTRAINT_NAME, ORDINAL_POSITION"
            ),
            params.to_vec(),
        )? {
            let referenced = cell(&r, 4);
            if let Some(c) = constraint(tables, &r, referenced.is_some()) {
                c.columns.extend(cell(&r, 2));
                c.referenced_columns.extend(cell(&r, 5));
                c.referenced_table = referenced;
                // MySQL's schemas are its databases.
                c.referenced_database = cell(&r, 3);
            }
        }
        for r in self.rows(
            &format!(
                "SELECT TABLE_NAME, CONSTRAINT_NAME, UPDATE_RULE, DELETE_RULE \
                 FROM information_schema.REFERENTIAL_CONSTRAINTS WHERE {}",
                here.replace("TABLE_SCHEMA", "CONSTRAINT_SCHEMA")
            ),
            params.to_vec(),
        )? {
            if let Some(c) = constraint(tables, &r, true) {
                c.on_update = cell(&r, 2).map(|a| a.to_uppercase());
                c.on_delete = cell(&r, 3).map(|a| a.to_uppercase());
                // RESTRICT is what these servers do when nothing is written.
                let written = |a: &Option<String>| a.clone().filter(|a| a != "RESTRICT");
                c.definition = fk_actions(
                    written(&c.on_update).as_deref(),
                    written(&c.on_delete).as_deref(),
                );
            }
        }
        Ok(())
    }

    /// `(table, constraint, clause)` of the check constraints.
    fn check_clauses(
        &mut self,
        here: &str,
        params: &[Value],
    ) -> ConnectorResult<Vec<(String, String, String)>> {
        let kind = self.server;
        // On MariaDB two tables can each have a check of one name, so its
        // view says the table; on MySQL the names are unique in a database.
        let sql = if kind == ServerKind::MariaDb {
            format!(
                "SELECT TABLE_NAME, CONSTRAINT_NAME, CHECK_CLAUSE \
                 FROM information_schema.CHECK_CONSTRAINTS WHERE {}",
                here.replace("TABLE_SCHEMA", "CONSTRAINT_SCHEMA")
            )
        } else {
            format!(
                "SELECT tc.TABLE_NAME, cc.CONSTRAINT_NAME, cc.CHECK_CLAUSE \
                 FROM information_schema.CHECK_CONSTRAINTS cc \
                 JOIN information_schema.TABLE_CONSTRAINTS tc \
                   ON tc.CONSTRAINT_SCHEMA = cc.CONSTRAINT_SCHEMA \
                  AND tc.CONSTRAINT_NAME = cc.CONSTRAINT_NAME \
                 WHERE {} AND tc.CONSTRAINT_TYPE = 'CHECK'",
                here.replace("TABLE_", "tc.TABLE_")
            )
        };
        Ok(self
            .rows(&sql, params.to_vec())?
            .iter()
            .map(|r| (text(r, 0), text(r, 1), kind.expression(text(r, 2))))
            .collect())
    }
}

/// The constraint that a row starting with a table's and a constraint's name
/// is about.
fn constraint<'a>(
    tables: &'a mut HashMap<String, TableDetails>,
    row: &Cells,
    foreign: bool,
) -> Option<&'a mut ConstraintInfo> {
    let name = text(row, 1);
    tables
        .get_mut(&text(row, 0))?
        .constraints
        .iter_mut()
        .find(|c| c.name == name && (c.kind == ConstraintKind::ForeignKey) == foreign)
}

pub(super) fn missing(database: &str, table: &str) -> ConnectorError {
    ConnectorError::Query(format!("{database}.{table} does not exist"))
}

/// A server may compare names without case, or fold them: the exact name,
/// or else the one that differs only in case.
fn find<'a>(tables: &'a HashMap<String, TableDetails>, name: &str) -> Option<&'a TableDetails> {
    tables.get(name).or_else(|| {
        let folded = name.to_lowercase();
        tables
            .iter()
            .find(|(n, _)| n.to_lowercase() == folded)
            .map(|(_, t)| t)
    })
}

fn cell(row: &Cells, i: usize) -> Option<String> {
    row.get(i).cloned().flatten()
}

fn text(row: &Cells, i: usize) -> String {
    cell(row, i).unwrap_or_default()
}

/// One row of `information_schema.COLUMNS`, after the table's name.
fn column(kind: ServerKind, table_collation: Option<&String>, r: &Cells) -> ColumnInfo {
    let data_type = text(r, 2);
    let extra = text(r, 6);
    let lower = extra.to_ascii_lowercase();
    let generated = lower.contains("generated") && !lower.contains("default_generated");
    ColumnInfo {
        nullable: text(r, 3) == "YES",
        default_value: cell(r, 4)
            .filter(|_| !generated)
            .and_then(|d| default_sql(kind, &data_type, &lower, d)),
        primary_key: text(r, 5) == "PRI",
        comment: text(r, 8),
        identity: lower.contains("auto_increment").then(Identity::default),
        generated: generated.then(|| Generated {
            expression: kind.expression(text(r, 7)),
            // MariaDB before 10.2 said PERSISTENT.
            stored: lower.contains("stored") || lower.contains("persistent"),
        }),
        collation: cell(r, 9).filter(|c| table_collation.is_some_and(|t| t != c)),
        on_update: lower.find("on update ").and_then(|at| {
            extra[at + "on update ".len()..]
                .split_whitespace()
                .next()
                .map(str::to_string)
        }),
        ..ColumnInfo::new(text(r, 1), data_type)
    }
}

/// `COLUMN_DEFAULT` as a column definition writes it; `extra` in lower case.
fn default_sql(kind: ServerKind, data_type: &str, extra: &str, value: String) -> Option<String> {
    if kind == ServerKind::MariaDb {
        // MariaDB writes SQL here, and the bare word NULL for "none".
        return Some(value).filter(|v| v != "NULL");
    }
    let name = data_type
        .split(|c: char| !c.is_ascii_alphanumeric())
        .next()
        .unwrap_or_default()
        .to_ascii_lowercase();
    let upper = value.to_ascii_uppercase();
    if matches!(name.as_str(), "timestamp" | "datetime")
        && upper
            .strip_prefix("CURRENT_TIMESTAMP")
            .is_some_and(|rest| rest.is_empty() || rest.starts_with('('))
    {
        return Some(value);
    }
    if extra.contains("default_generated") {
        return Some(format!("({})", kind.expression(value)));
    }
    let number = matches!(
        name.as_str(),
        "tinyint"
            | "smallint"
            | "mediumint"
            | "int"
            | "integer"
            | "bigint"
            | "decimal"
            | "numeric"
            | "float"
            | "double"
            | "real"
            | "year"
            | "bit"
    );
    // MySQL 8 writes the default of a binary column as `0x…`.
    let bytes = matches!(name.as_str(), "binary" | "varbinary")
        && value
            .strip_prefix("0x")
            .is_some_and(|hex| hex.bytes().all(|b| b.is_ascii_hexdigit()));
    Some(match (number, bytes) {
        (true, _) => value,
        (_, true) if value.len() > 2 => value,
        (_, true) => "''".into(),
        _ => SqlTraits::MYSQL.literal(&value),
    })
}

/// MySQL shows the text of an expression with `\`, `'` and control characters
/// escaped once more (`_utf8mb4\'a\'`). Text with a quote that is not escaped
/// was not written that way and stays as it is.
pub(super) fn unescape(shown: String) -> String {
    let mut out = String::with_capacity(shown.len());
    let mut chars = shown.chars();
    while let Some(c) = chars.next() {
        match c {
            '\'' => return shown,
            '\\' => match chars.next() {
                Some('n') => out.push('\n'),
                Some('r') => out.push('\r'),
                Some('0') => out.push('\0'),
                Some(c) => out.push(c),
                None => return shown,
            },
            c => out.push(c),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    const OTHER: ServerKind = ServerKind::MySql { enforced: true };

    #[test]
    fn mysql_defaults_are_written_as_sql() {
        let d = |ty: &str, extra: &str, v: &str| default_sql(OTHER, ty, extra, v.into());
        for (ty, extra, shown, sql) in [
            ("varchar(40)", "", "abc", "'abc'"),
            ("varchar(40)", "", "it's \\ x", "'it''s \\\\ x'"),
            ("varchar(9)", "", "NULL", "'NULL'"),
            (
                "varchar(40)",
                "",
                "CURRENT_TIMESTAMP",
                "'CURRENT_TIMESTAMP'",
            ),
            ("varchar(5)", "", "", "''"),
            ("enum('1','2')", "", "1", "'1'"),
            ("date", "", "2020-01-02", "'2020-01-02'"),
            ("decimal(10,2)", "", "1.50", "1.50"),
            ("int unsigned", "", "3", "3"),
            ("bit(4)", "", "b'101'", "b'101'"),
            ("binary(3)", "", "0x616263", "0x616263"),
            ("varbinary(3)", "", "0x", "''"),
            // MySQL 5.7 does not mark this one.
            (
                "timestamp(3)",
                "",
                "CURRENT_TIMESTAMP(3)",
                "CURRENT_TIMESTAMP(3)",
            ),
            (
                "datetime",
                "default_generated",
                "CURRENT_TIMESTAMP",
                "CURRENT_TIMESTAMP",
            ),
            (
                "datetime",
                "default_generated",
                "(now() + interval 1 day)",
                "((now() + interval 1 day))",
            ),
            (
                "varchar(9)",
                "default_generated",
                "concat(_utf8mb4\\'a\\')",
                "(concat(_utf8mb4'a'))",
            ),
        ] {
            assert_eq!(d(ty, extra, shown).as_deref(), Some(sql), "{ty} {shown}");
        }
        let maria = |v: &str| default_sql(ServerKind::MariaDb, "varchar(9)", "", v.into());
        assert_eq!(maria("NULL"), None);
        assert_eq!(maria("'NULL'").as_deref(), Some("'NULL'"));
        assert_eq!(maria("uuid()").as_deref(), Some("uuid()"));
    }

    #[test]
    fn expressions_lose_one_level_of_escapes() {
        let u = |s: &str| unescape(s.into());
        assert_eq!(u("(`a` * 2)"), "(`a` * 2)");
        assert_eq!(u(r"concat(_utf8mb4\'a\\\'b\')"), r"concat(_utf8mb4'a\'b')");
        assert_eq!(u(r"_utf8mb4\'\\\\\'"), r"_utf8mb4'\\'");
        // Not escaped by the server: unchanged.
        assert_eq!(u(r"concat(`a`, 'it\'s')"), r"concat(`a`, 'it\'s')");
    }
}
