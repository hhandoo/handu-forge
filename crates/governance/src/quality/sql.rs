//! The SQL a data-quality check runs, for each kind of database.
//!
//! Every query only reads. Names and values are quoted as the database needs
//! ([`SqlTraits`]), so nothing a rule holds is pasted into SQL as code. Custom SQL is the exception: it is
//! checked to be one query that reads and runs only once approved
//! (ADR-0031).
//!
//! Checks that look at each value (type and pattern) read the column's
//! values and test them here, so they mean the same on every database.

use chrono::{DateTime, FixedOffset, NaiveDate, NaiveDateTime, NaiveTime, Utc};
use hds_file_engine::sql_traits::SqlTraits;

use crate::catalog::model::keys;
use crate::quality::rules::{Bound, Check, ValueType, parse_bound};

/// At most this many rows are kept as an example of what broke a rule.
pub const SAMPLE_ROWS: usize = 20;

/// Where a rule's table is: a warehouse table or a connection table, from
/// its catalogue key.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Location {
    Warehouse {
        warehouse: String,
        schema: String,
        table: String,
    },
    Connection {
        connection: String,
        database: String,
        /// Empty for engines without schemas (MySQL, MariaDB, SQLite).
        schema: String,
        table: String,
    },
}

impl Location {
    /// The table a catalogue key names. Only warehouse and connection
    /// tables can have rules.
    pub fn of(key: &str) -> Result<Self, String> {
        keys::check(key)?;
        match keys::split(key) {
            Some(("warehouse", p)) if p.len() == 3 => Ok(Self::Warehouse {
                warehouse: p[0].clone(),
                schema: p[1].clone(),
                table: p[2].clone(),
            }),
            Some(("connection", p)) if p.len() == 4 => Ok(Self::Connection {
                connection: p[0].clone(),
                database: p[1].clone(),
                schema: p[2].clone(),
                table: p[3].clone(),
            }),
            _ => Err(format!(
                "{key:?} is not a warehouse or connection table; rules check tables"
            )),
        }
    }

    /// The warehouse, or the connection and database, the table is in:
    /// tables with the same source key can be read by one query.
    pub fn source_key(&self) -> String {
        match self {
            Self::Warehouse { warehouse, .. } => keys::warehouse_source(warehouse),
            Self::Connection {
                connection,
                database,
                ..
            } => keys::connection_source(connection, database),
        }
    }

    pub fn table(&self) -> &str {
        match self {
            Self::Warehouse { table, .. } | Self::Connection { table, .. } => table,
        }
    }

    /// The table's name as the database needs it, quoted.
    pub fn table_sql(&self, d: &SqlTraits) -> String {
        match self {
            // A warehouse is one DuckDB file, open on its own.
            Self::Warehouse { schema, table, .. } => {
                format!("{}.{}", d.ident(schema), d.ident(table))
            }
            Self::Connection {
                database,
                schema,
                table,
                ..
            } => d.table(database, schema, table),
        }
    }
}

/// A range bound as SQL: a number as written by Rust (no exponent, so no
/// code can pass), a date or time as a quoted literal.
fn bound_sql(d: &SqlTraits, text: &str) -> Result<String, String> {
    match parse_bound(text)? {
        Bound::Number(n) => Ok(format!("{n}")),
        Bound::Moment => Ok(d.literal(text.trim())),
    }
}

/// What a check runs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Plan {
    /// One row: rows checked, rows breaking the rule. `sample` returns
    /// examples of what broke it.
    Counts { sql: String, sample: Option<String> },
    /// The column's non-NULL values, tested one by one here.
    Values { sql: String },
    /// One row: the number of rows and the newest value.
    Newest { sql: String },
    /// The table's columns, compared with those expected.
    Columns,
    /// One row: the number of rows.
    RowCount { sql: String },
    /// One row each: the number of rows here and in `other`.
    Reconcile { sql: String, other: Location },
}

fn not_null_all(d: &SqlTraits, alias: &str, cols: &[String]) -> String {
    cols.iter()
        .map(|c| format!("{alias}{} IS NOT NULL", d.ident(c)))
        .collect::<Vec<_>>()
        .join(" AND ")
}

fn list(d: &SqlTraits, cols: &[String]) -> String {
    cols.iter()
        .map(|c| d.ident(c))
        .collect::<Vec<_>>()
        .join(", ")
}

/// Custom SQL without trailing semicolons and space, so it can be wrapped.
fn bare(sql: &str) -> &str {
    sql.trim()
        .trim_end_matches(|c: char| c == ';' || c.is_whitespace())
}

/// The queries for `check` on the table at `loc`.
pub fn plan(check: &Check, loc: &Location, d: &SqlTraits) -> Result<Plan, String> {
    let t = loc.table_sql(d);
    let n = SAMPLE_ROWS;
    Ok(match check {
        Check::NotNull { column } => {
            let c = d.ident(column);
            Plan::Counts {
                sql: format!("SELECT COUNT(*), COUNT(*) - COUNT({c}) FROM {t}"),
                sample: Some(d.select_top("*", &format!("FROM {t} WHERE {c} IS NULL"), n)),
            }
        }
        Check::Unique { columns } => {
            let keys = list(d, columns);
            let nn = not_null_all(d, "", columns);
            Plan::Counts {
                sql: format!(
                    "SELECT (SELECT COUNT(*) FROM {t} WHERE {nn}), \
                     (SELECT COALESCE(SUM(n), 0) FROM (SELECT COUNT(*) AS n FROM {t} WHERE {nn} \
                     GROUP BY {keys} HAVING COUNT(*) > 1) d)"
                ),
                sample: Some(d.select_top(
                    &format!("{keys}, COUNT(*) AS copies"),
                    &format!(
                        "FROM {t} WHERE {nn} GROUP BY {keys} \
                         HAVING COUNT(*) > 1 ORDER BY COUNT(*) DESC"
                    ),
                    n,
                )),
            }
        }
        Check::Duplicates { columns } if columns.is_empty() => Plan::Counts {
            sql: format!(
                "SELECT (SELECT COUNT(*) FROM {t}), \
                 (SELECT COUNT(*) FROM {t}) - (SELECT COUNT(*) FROM (SELECT DISTINCT * FROM {t}) d)"
            ),
            sample: None,
        },
        Check::Duplicates { columns } => {
            let keys = list(d, columns);
            Plan::Counts {
                sql: format!(
                    "SELECT (SELECT COUNT(*) FROM {t}), \
                     (SELECT COALESCE(SUM(n - 1), 0) FROM (SELECT COUNT(*) AS n FROM {t} \
                     GROUP BY {keys} HAVING COUNT(*) > 1) d)"
                ),
                sample: Some(d.select_top(
                    &format!("{keys}, COUNT(*) AS copies"),
                    &format!("FROM {t} GROUP BY {keys} HAVING COUNT(*) > 1 ORDER BY COUNT(*) DESC"),
                    n,
                )),
            }
        }
        Check::Type { column, .. } | Check::Pattern { column, .. } => {
            let c = d.ident(column);
            Plan::Values {
                sql: format!("SELECT {c} FROM {t} WHERE {c} IS NOT NULL"),
            }
        }
        Check::Range { column, min, max } => {
            let c = d.ident(column);
            let mut outside = Vec::new();
            if let Some(lo) = min {
                outside.push(format!("{c} < {}", bound_sql(d, lo)?));
            }
            if let Some(hi) = max {
                outside.push(format!("{c} > {}", bound_sql(d, hi)?));
            }
            if outside.is_empty() {
                return Err("the range has no bounds".into());
            }
            let outside = outside.join(" OR ");
            Plan::Counts {
                sql: format!(
                    "SELECT COUNT({c}), COALESCE(SUM(CASE WHEN {outside} THEN 1 ELSE 0 END), 0) FROM {t}"
                ),
                sample: Some(d.select_top("*", &format!("FROM {t} WHERE {outside}"), n)),
            }
        }
        Check::AllowedValues { column, values } => {
            let c = d.ident(column);
            let vals = values
                .iter()
                .map(|v| d.literal(v))
                .collect::<Vec<_>>()
                .join(", ");
            Plan::Counts {
                sql: format!(
                    "SELECT COUNT({c}), COALESCE(SUM(CASE WHEN {c} NOT IN ({vals}) THEN 1 ELSE 0 END), 0) FROM {t}"
                ),
                sample: Some(d.select_top(
                    &format!("{c}, COUNT(*) AS copies"),
                    &format!(
                        "FROM {t} WHERE {c} NOT IN ({vals}) GROUP BY {c} ORDER BY COUNT(*) DESC"
                    ),
                    n,
                )),
            }
        }
        Check::References {
            columns,
            asset,
            ref_columns,
        } => {
            let other = Location::of(asset)?;
            if other.source_key() != loc.source_key() {
                return Err("the referenced table is not in the same warehouse or database".into());
            }
            let r = other.table_sql(d);
            let nn = not_null_all(d, "t.", columns);
            let matches = columns
                .iter()
                .zip(ref_columns)
                .map(|(c, rc)| format!("r.{} = t.{}", d.ident(rc), d.ident(c)))
                .collect::<Vec<_>>()
                .join(" AND ");
            let orphan = format!("{nn} AND NOT EXISTS (SELECT 1 FROM {r} r WHERE {matches})");
            Plan::Counts {
                sql: format!(
                    "SELECT (SELECT COUNT(*) FROM {t} t WHERE {nn}), (SELECT COUNT(*) FROM {t} t WHERE {orphan})"
                ),
                sample: Some(d.select_top("t.*", &format!("FROM {t} t WHERE {orphan}"), n)),
            }
        }
        Check::Freshness { column, .. } => Plan::Newest {
            sql: format!("SELECT COUNT(*), MAX({}) FROM {t}", d.ident(column)),
        },
        Check::Schema { .. } => Plan::Columns,
        Check::RowCount { .. } => Plan::RowCount {
            sql: format!("SELECT COUNT(*) FROM {t}"),
        },
        Check::Reconcile { asset, .. } => {
            let other = Location::of(asset)?;
            Plan::Reconcile {
                sql: format!("SELECT COUNT(*) FROM {t}"),
                other,
            }
        }
        Check::CustomPython { .. } => {
            return Err("a Python rule is not checked with SQL".into());
        }
        Check::CustomSql { sql } => {
            let q = bare(sql);
            Plan::Counts {
                // On their own lines, so a trailing comment cannot hide
                // the closing parenthesis.
                sql: format!("SELECT NULL, COUNT(*) FROM (\n{q}\n) q"),
                sample: Some(d.first_rows(q, n)),
            }
        }
    })
}

/// A date or time as a database writes it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Moment {
    /// With an offset (`Z`, `+01`, `+01:00`): an exact instant.
    Exact(DateTime<Utc>),
    /// Without one: a wall-clock time (a date is its midnight).
    Local(NaiveDateTime),
}

impl Moment {
    /// The wall-clock reading (UTC for an exact instant), for ordering
    /// bounds.
    pub fn naive(self) -> NaiveDateTime {
        match self {
            Self::Exact(t) => t.naive_utc(),
            Self::Local(n) => n,
        }
    }
}

/// Reads `2026-12-31`, `2026-12-31 23:59`, `2026-12-31T23:59:59.123`,
/// with or without an offset. Dates must exist (no 30 February).
pub fn parse_moment(text: &str) -> Option<Moment> {
    let t = text.trim();
    if let Ok(d) = NaiveDate::parse_from_str(t, "%Y-%m-%d") {
        return Some(Moment::Local(d.and_time(NaiveTime::MIN)));
    }
    let t = t.replacen('T', " ", 1);
    for f in [
        "%Y-%m-%d %H:%M:%S%.f%#z",
        "%Y-%m-%d %H:%M:%S%.f%:z",
        "%Y-%m-%d %H:%M%#z",
    ] {
        if let Ok(dt) = DateTime::<FixedOffset>::parse_from_str(&t, f) {
            return Some(Moment::Exact(dt.with_timezone(&Utc)));
        }
    }
    if let Some(base) = t.strip_suffix('Z').or_else(|| t.strip_suffix(" UTC"))
        && let Some(Moment::Local(n)) = parse_moment(base)
    {
        return Some(Moment::Exact(n.and_utc()));
    }
    for f in ["%Y-%m-%d %H:%M:%S%.f", "%Y-%m-%d %H:%M"] {
        if let Ok(n) = NaiveDateTime::parse_from_str(&t, f) {
            return Some(Moment::Local(n));
        }
    }
    None
}

/// Whether a value, read as text, is of type `want`.
pub fn is_type(value: &str, want: ValueType) -> bool {
    let v = value.trim();
    match want {
        ValueType::Integer => {
            let digits = v.strip_prefix(['+', '-']).unwrap_or(v);
            !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit())
        }
        // "inf" and "NaN" parse, but are not finite.
        ValueType::Number => v.parse::<f64>().is_ok_and(f64::is_finite),
        ValueType::Boolean => matches!(
            v.to_ascii_lowercase().as_str(),
            "true" | "false" | "t" | "f" | "yes" | "no" | "y" | "n" | "1" | "0"
        ),
        ValueType::Date => NaiveDate::parse_from_str(v, "%Y-%m-%d").is_ok(),
        ValueType::Timestamp => parse_moment(v).is_some(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_and_values_are_quoted_for_each_database() {
        assert_eq!(SqlTraits::MYSQL.ident("a`b"), "`a``b`");
        assert_eq!(SqlTraits::POSTGRES.ident("a\"b"), "\"a\"\"b\"");
        assert_eq!(SqlTraits::MYSQL.literal(r"it's \x"), r"'it''s \\x'");
        assert_eq!(SqlTraits::SQLITE.literal(r"it's \x"), r"'it''s \x'");
        let wh = Location::of("warehouse:sales/main/or%2Fders").expect("warehouse");
        assert_eq!(wh.table_sql(&SqlTraits::DUCKDB), "\"main\".\"or/ders\"");
        let my = Location::of("connection:shop/shop_db//orders").expect("mysql");
        assert_eq!(my.table_sql(&SqlTraits::MYSQL), "`shop_db`.`orders`");
        let pg = Location::of("connection:pg/hds/public/orders").expect("pg");
        assert_eq!(pg.table_sql(&SqlTraits::POSTGRES), "\"public\".\"orders\"");
        assert!(Location::of("pipeline:p1").is_err());
        assert!(Location::of("file:orders.csv").is_err());
    }

    /// Read one PostgreSQL string literal at the start of `sql`: `'…'`
    /// (backslash escapes when `standard_conforming_strings` is off) or
    /// `E'…'` (backslash escapes always). Returns the value and the rest.
    fn read_pg_literal(sql: &str, conforming: bool) -> Option<(String, &str)> {
        let (escapes, body) = match sql.strip_prefix("E'") {
            Some(b) => (true, b),
            None => (!conforming, sql.strip_prefix('\'')?),
        };
        let mut out = String::new();
        let mut it = body.char_indices().peekable();
        while let Some((i, c)) = it.next() {
            match c {
                '\\' if escapes => out.push(it.next()?.1),
                '\'' if it.peek().map(|x| x.1) == Some('\'') => {
                    it.next();
                    out.push('\'');
                }
                '\'' => return Some((out, &body[i + 1..])),
                c => out.push(c),
            }
        }
        None
    }

    /// Security scan C21: a backslash in an allowed value must not end
    /// the PostgreSQL literal early, whatever `standard_conforming_strings`
    /// is set to on the server.
    #[test]
    fn postgres_literals_hold_backslashes_in_every_mode() {
        for value in [
            r"a\' OR 1=1) --",
            r"\",
            r"it's \x",
            "plain",
            r"\\'; SELECT pg_sleep(9) --",
        ] {
            let lit = SqlTraits::POSTGRES.literal(value);
            for conforming in [true, false] {
                let read = read_pg_literal(&lit, conforming);
                assert_eq!(
                    read,
                    Some((value.to_string(), "")),
                    "{value:?} as {lit} (standard_conforming_strings {})",
                    if conforming { "on" } else { "off" }
                );
            }
        }
        assert_eq!(SqlTraits::POSTGRES.literal("it's"), "'it''s'");
    }

    #[test]
    fn range_bounds_cannot_carry_code() {
        let check = Check::Range {
            column: "amount".into(),
            min: Some("0".into()),
            max: Some("1e3); DROP TABLE x; --".into()),
        };
        let loc = Location::of("warehouse:w/main/t").expect("loc");
        assert!(plan(&check, &loc, &SqlTraits::DUCKDB).is_err());
        let ok = Check::Range {
            column: "day".into(),
            min: Some("2026-01-01".into()),
            max: None,
        };
        let Plan::Counts { sql, .. } = plan(&ok, &loc, &SqlTraits::DUCKDB).expect("plan") else {
            panic!("counts");
        };
        assert!(sql.contains("\"day\" < '2026-01-01'"), "{sql}");
    }

    #[test]
    fn moments_and_types_are_read_as_databases_write_them() {
        assert!(matches!(parse_moment("2026-12-31"), Some(Moment::Local(_))));
        assert!(matches!(
            parse_moment("2026-12-31 10:00:00.5"),
            Some(Moment::Local(_))
        ));
        assert!(matches!(
            parse_moment("2026-12-31T10:00"),
            Some(Moment::Local(_))
        ));
        let Some(Moment::Exact(a)) = parse_moment("2026-12-31 10:00:00+02") else {
            panic!("offset");
        };
        let Some(Moment::Exact(b)) = parse_moment("2026-12-31T08:00:00Z") else {
            panic!("z");
        };
        assert_eq!(a, b);
        assert!(parse_moment("2026-02-30").is_none());
        assert!(parse_moment("yesterday").is_none());

        assert!(is_type(" -42 ", ValueType::Integer) && !is_type("4.2", ValueType::Integer));
        assert!(!is_type("", ValueType::Integer) && !is_type("+", ValueType::Integer));
        assert!(is_type("4.2", ValueType::Number) && is_type("1e3", ValueType::Number));
        assert!(!is_type("inf", ValueType::Number) && !is_type("NaN", ValueType::Number));
        assert!(!is_type("12abc", ValueType::Number));
        assert!(is_type("Yes", ValueType::Boolean) && !is_type("maybe", ValueType::Boolean));
        assert!(is_type("2026-12-31", ValueType::Date) && !is_type("31/12/2026", ValueType::Date));
        assert!(is_type("2026-12-31 23:59:59", ValueType::Timestamp));
        assert!(!is_type("2026-13-01 00:00", ValueType::Timestamp));
    }
}
