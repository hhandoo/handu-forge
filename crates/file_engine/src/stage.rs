//! Loading rows that DuckDB cannot read itself (spreadsheet sheets, tables
//! of database connections) into temporary tables of an analytics session.
//!
//! Rows arrive as text and are appended to a raw table of `VARCHAR` columns
//! as they come, so nothing is collected in memory beyond DuckDB's own
//! storage. [`Stager::finish`] then builds the final table, casting each
//! column to the DuckDB type its source type maps to ([`target_for`]).
//! A column with any value that does not convert, or that would lose digits,
//! stays text, so loading never fails or changes a value because of a type
//! guess.
//!
//! Decimals become `DECIMAL`, never `DOUBLE`, which keeps about 15 digits.
//! Many drivers name the type without its precision, and SQLite does not
//! hold a column to the one it declares, so the values themselves decide:
//! the declared precision when every value fits it, or else the widest
//! `DECIMAL` with as many decimals as the values have. Values that need more
//! than the 38 digits of DuckDB's `DECIMAL` stay text.
//!
//! Each staged table records a fingerprint of what it was loaded from (see
//! [`AnalyticsSession::is_staged`]), so callers reload only when the source
//! changed.

use crate::cells::ColumnMeta;
use crate::error::{FileEngineError, FileEngineResult};
use crate::sql_text::{quote_ident, quote_literal};
use duckdb::{Appender, Connection, appender_params_from_iter};

const META: &str = "hds_stage_meta";

/// The temporary table name for a stage key: `hds_stage_` and the key's
/// letters, digits and underscores (others become `_`), in lower case.
pub fn table_name(key: &str) -> String {
    let clean: String = key
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() {
                c.to_ascii_lowercase()
            } else {
                '_'
            }
        })
        .collect();
    format!("hds_stage_{clean}")
}

/// Digits of DuckDB's widest `DECIMAL`.
const MAX_DIGITS: u32 = 38;

/// What the values of a column are cast to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Target {
    Text,
    /// A whole-number type.
    Whole(&'static str),
    /// Any other type, by its DuckDB name.
    Cast(&'static str),
    /// The declared precision and scale, when the source gives them.
    Decimal(Option<(u32, u32)>),
}

/// The precision and scale of `DECIMAL(p, s)`, when DuckDB has it.
fn declared_decimal(arguments: &str) -> Option<(u32, u32)> {
    let inner = arguments.strip_prefix('(')?.split(')').next()?;
    let mut numbers = inner.split(',').map(|n| n.trim().parse::<u32>());
    let precision = numbers.next()?.ok()?;
    let scale = numbers.next().unwrap_or(Ok(0)).ok()?;
    let fits =
        numbers.next().is_none() && (1..=MAX_DIGITS).contains(&precision) && scale <= precision;
    fits.then_some((precision, scale))
}

/// The target for a column type as a database driver or the spreadsheet
/// reader reports it. Unknown types are text.
fn target_for(source_type: &str) -> Target {
    let mut t = source_type.trim().to_ascii_uppercase();
    // Wrappers that say something about the column, not its values.
    while let Some(inner) = ["NULLABLE(", "LOWCARDINALITY("]
        .iter()
        .find_map(|w| t.strip_prefix(w)?.strip_suffix(')'))
    {
        t = inner.trim().to_string();
    }
    let open = t.find('(').unwrap_or(t.len());
    let base = t[..open].trim();
    if base.starts_with("BOOL") {
        Target::Cast("BOOLEAN")
    } else if base == "UINT64" {
        Target::Whole("UBIGINT")
    } else if matches!(
        base,
        "TINY" | "SHORT" | "LONG" | "LONGLONG" | "INT24" | "YEAR"
    ) || (base.contains("INT") && !base.contains("INTERVAL") && !base.contains("POINT"))
        || base.contains("SERIAL")
    {
        Target::Whole("BIGINT")
    } else if matches!(base, "DECIMAL" | "NUMERIC" | "NUMBER") {
        Target::Decimal(declared_decimal(&t[open..]))
    } else if matches!(base, "DEC" | "MONEY" | "SMALLMONEY")
        || ["DECIMAL", "NUMERIC"].iter().any(|k| base.contains(k))
    {
        Target::Decimal(None)
    } else if ["FLOAT", "DOUBLE", "REAL"].iter().any(|k| base.contains(k)) {
        Target::Cast("DOUBLE")
    } else if base == "DATE" {
        Target::Cast("DATE")
    } else if base == "DATETIME" || base == "TIMESTAMP" || base == "TIMESTAMP WITHOUT TIME ZONE" {
        Target::Cast("TIMESTAMP")
    } else if base == "DATETIME2" || base == "TIMESTAMP_NTZ" {
        // Up to nine decimals of a second; TIMESTAMP keeps six.
        Target::Cast("TIMESTAMP_NS")
    } else {
        Target::Text
    }
}

impl Target {
    /// Aggregates that say, about the raw column `c`, what
    /// [`Target::settle`] needs.
    fn measures(self, c: &str) -> Vec<String> {
        let failing = |condition: String| {
            format!("count(*) FILTER (WHERE {c} IS NOT NULL AND ({condition}))")
        };
        match self {
            Target::Text => Vec::new(),
            // DuckDB drops a time of day without a word. Dates reach further
            // than TIMESTAMP; there a colon tells.
            Target::Cast("DATE") => {
                let midnight = format!("TRY_CAST(TRY_CAST({c} AS DATE) AS TIMESTAMP)");
                vec![failing(format!(
                    "TRY_CAST({c} AS DATE) IS NULL \
                     OR {midnight} IS DISTINCT FROM TRY_CAST({c} AS TIMESTAMP) \
                     OR ({midnight} IS NULL AND contains({c}, ':'))"
                ))]
            }
            // Nor does it say that it cuts fractions of a second, or that
            // it moves a time with an offset to UTC.
            Target::Cast(t @ ("TIMESTAMP" | "TIMESTAMP_NS")) => {
                let kept = if t == "TIMESTAMP" { 6 } else { 9 };
                vec![failing(format!(
                    "TRY_CAST({c} AS {t}) IS NULL \
                     OR regexp_matches({c}, '\\.\\d{{{kept}}}\\d*[1-9]') \
                     OR regexp_matches({c}, ':\\d\\d(\\.\\d+)?\\s*[+-]\\d')"
                ))]
            }
            Target::Cast(t) => vec![failing(format!("TRY_CAST({c} AS {t}) IS NULL"))],
            // DuckDB rounds `1.5` to a whole number without a word.
            Target::Whole(t) => vec![failing(format!(
                "TRY_CAST({c} AS {t}) IS NULL \
                 OR NOT regexp_full_match({c}, '\\s*[+-]?\\d+(\\.0*)?\\s*')"
            ))],
            Target::Decimal(_) => {
                let decimals = format!("regexp_extract({c}, '\\.(\\d*)', 1)");
                let longest = |text: String| format!("coalesce(max(length({text})), 0)");
                vec![
                    failing(format!(
                        "NOT regexp_full_match({c}, '\\s*[+-]?(\\d+\\.?\\d*|\\.\\d+)\\s*')"
                    )),
                    longest(format!("regexp_extract({c}, '^\\s*[+-]?0*(\\d*)', 1)")),
                    longest(decimals.clone()),
                    longest(format!("rtrim({decimals}, '0')")),
                ]
            }
        }
    }

    /// The DuckDB type that keeps every value, given the results of
    /// [`Target::measures`]; `None`: text.
    fn settle(self, measured: &[i64]) -> Option<String> {
        if measured.first().is_none_or(|failing| *failing > 0) {
            return None;
        }
        let Target::Decimal(declared) = self else {
            return match self {
                Target::Whole(t) | Target::Cast(t) => Some(t.to_string()),
                _ => None,
            };
        };
        let digits = |i: usize| measured.get(i).and_then(|n| u32::try_from(*n).ok());
        let (whole, shown, needed) = (digits(1)?, digits(2)?, digits(3)?);
        if let Some((precision, scale)) = declared
            && needed <= scale
            && whole <= precision - scale
        {
            return Some(format!("DECIMAL({precision},{scale})"));
        }
        // The decimals as shown (`2.50`), or without their last zeros when
        // there is no room for those.
        [shown, needed]
            .into_iter()
            .find(|scale| whole + scale <= MAX_DIGITS)
            .map(|scale| format!("DECIMAL({MAX_DIGITS},{scale})"))
    }
}

/// What [`Stager::finish`] built.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StageOutcome {
    pub table: String,
    pub rows: u64,
    /// Columns kept as text because some value does not fit the type their
    /// source reported.
    pub text_columns: Vec<String>,
}

/// Rows on their way into a staged table. Dropping it before
/// [`Stager::finish`] (an error, a cancellation) removes the partial data
/// and leaves any earlier copy of the table as it was.
pub struct Stager<'a> {
    conn: &'a Connection,
    table: String,
    raw: String,
    appender: Option<Appender<'a>>,
    columns: Vec<(String, Target)>,
    rows: u64,
}

fn unique_names(columns: &[ColumnMeta]) -> Vec<String> {
    let mut seen = std::collections::HashSet::new();
    columns
        .iter()
        .enumerate()
        .map(|(i, c)| {
            let base = if c.name.trim().is_empty() {
                format!("column{}", i + 1)
            } else {
                c.name.clone()
            };
            let mut name = base.clone();
            let mut n = 2;
            while !seen.insert(name.to_lowercase()) {
                name = format!("{base}_{n}");
                n += 1;
            }
            name
        })
        .collect()
}

impl<'a> Stager<'a> {
    pub(crate) fn new(conn: &'a Connection, key: &str) -> Self {
        let table = table_name(key);
        Self {
            conn,
            raw: format!("{table}__loading"),
            table,
            appender: None,
            columns: Vec::new(),
            rows: 0,
        }
    }

    /// Set the columns. Call once, before any row. Empty or repeated names
    /// are made unique (`column3`, `id_2`).
    pub fn columns(&mut self, columns: &[ColumnMeta]) -> FileEngineResult<()> {
        if self.appender.is_some() {
            return Err(FileEngineError::Query(
                "the source sent its columns twice".into(),
            ));
        }
        if columns.is_empty() {
            return Err(FileEngineError::Query("the source has no columns".into()));
        }
        let names = unique_names(columns);
        self.columns = names
            .into_iter()
            .zip(columns)
            .map(|(n, c)| (n, target_for(&c.data_type)))
            .collect();
        let defs: Vec<String> = self
            .columns
            .iter()
            .map(|(n, _)| format!("{} VARCHAR", quote_ident(n)))
            .collect();
        self.conn.execute_batch(&format!(
            "CREATE OR REPLACE TEMP TABLE {} ({})",
            quote_ident(&self.raw),
            defs.join(", ")
        ))?;
        self.appender = Some(self.conn.appender(&self.raw)?);
        Ok(())
    }

    /// Append one row of text cells; `None` is NULL.
    pub fn row(&mut self, row: &[Option<String>]) -> FileEngineResult<()> {
        let width = self.columns.len();
        let Some(appender) = self.appender.as_mut() else {
            return Err(FileEngineError::Query(
                "the source sent a row before its columns".into(),
            ));
        };
        let cells = (0..width).map(|i| row.get(i).cloned().flatten());
        appender.append_row(appender_params_from_iter(cells))?;
        self.rows += 1;
        Ok(())
    }

    /// Build the typed table, replacing any earlier copy, and record
    /// `fingerprint` for [`AnalyticsSession::is_staged`].
    pub fn finish(mut self, fingerprint: &str) -> FileEngineResult<StageOutcome> {
        let Some(mut appender) = self.appender.take() else {
            return Err(FileEngineError::Query("the source sent no columns".into()));
        };
        appender.flush()?;
        drop(appender);
        let raw = quote_ident(&self.raw);
        let measures: Vec<Vec<String>> = self
            .columns
            .iter()
            .map(|(n, target)| target.measures(&quote_ident(n)))
            .collect();
        let all = measures.concat();
        let measured: Vec<i64> = if all.is_empty() {
            Vec::new()
        } else {
            self.conn
                .query_row(&format!("SELECT {} FROM {raw}", all.join(", ")), [], |r| {
                    (0..all.len()).map(|i| r.get::<_, i64>(i)).collect()
                })?
        };
        let mut text_columns = Vec::new();
        let mut select = Vec::with_capacity(self.columns.len());
        let mut rest = measured.as_slice();
        for ((n, target), own) in self.columns.iter().zip(&measures) {
            let (mine, others) = rest.split_at(own.len());
            rest = others;
            let c = quote_ident(n);
            select.push(match target.settle(mine) {
                Some(t) => format!("CAST({c} AS {t}) AS {c}"),
                None => {
                    if *target != Target::Text {
                        text_columns.push(n.clone());
                    }
                    c
                }
            });
        }
        self.conn.execute_batch(&format!(
            "CREATE OR REPLACE TEMP TABLE {} AS SELECT {} FROM {raw};
             DROP TABLE {raw};
             CREATE TEMP TABLE IF NOT EXISTS {META} (name VARCHAR PRIMARY KEY, fingerprint VARCHAR);
             INSERT OR REPLACE INTO {META} VALUES ({}, {});",
            quote_ident(&self.table),
            select.join(", "),
            quote_literal(&self.table),
            quote_literal(fingerprint),
        ))?;
        Ok(StageOutcome {
            table: self.table.clone(),
            rows: self.rows,
            text_columns,
        })
    }
}

impl Drop for Stager<'_> {
    fn drop(&mut self) {
        // Still loading: discard the partial rows.
        if let Some(appender) = self.appender.take() {
            drop(appender);
            let _ = self
                .conn
                .execute_batch(&format!("DROP TABLE IF EXISTS {}", quote_ident(&self.raw)));
        }
    }
}

pub(crate) fn is_staged(conn: &Connection, key: &str, fingerprint: &str) -> FileEngineResult<bool> {
    let exists: i64 = conn.query_row(
        "SELECT count(*) FROM duckdb_tables() WHERE temporary AND table_name = ?",
        [META],
        |r| r.get(0),
    )?;
    if exists == 0 {
        return Ok(false);
    }
    let n: i64 = conn.query_row(
        &format!("SELECT count(*) FROM {META} WHERE name = ? AND fingerprint = ?"),
        [table_name(key), fingerprint.to_string()],
        |r| r.get(0),
    )?;
    Ok(n > 0)
}

#[cfg(test)]
mod tests {
    use crate::analytics::AnalyticsSession;
    use crate::cells::ColumnMeta;

    fn col(name: &str, ty: &str) -> ColumnMeta {
        ColumnMeta {
            name: name.into(),
            data_type: ty.into(),
        }
    }

    fn cells(v: &[Option<&str>]) -> Vec<Option<String>> {
        v.iter().map(|c| c.map(str::to_string)).collect()
    }

    #[test]
    fn maps_driver_types() {
        use super::{Target::*, target_for as t};
        for (source, target) in [
            ("INT4", Whole("BIGINT")),
            ("LONGLONG", Whole("BIGINT")),
            ("INTEGER", Whole("BIGINT")),
            ("Nullable(UInt64)", Whole("UBIGINT")),
            ("NUMERIC", Decimal(None)),
            ("NEWDECIMAL", Decimal(None)),
            ("MONEY", Decimal(None)),
            ("BIGNUMERIC", Decimal(None)),
            ("decimal(10,2)", Decimal(Some((10, 2)))),
            ("NUMERIC(38, 38)", Decimal(Some((38, 38)))),
            ("NUMBER(12)", Decimal(Some((12, 0)))),
            (
                "LowCardinality(Nullable(Decimal(9, 4)))",
                Decimal(Some((9, 4))),
            ),
            // More digits than DuckDB has, or a scale it does not know.
            ("DECIMAL(65,30)", Decimal(None)),
            ("NUMERIC(3,-2)", Decimal(None)),
            ("NUMERIC(2,5)", Decimal(None)),
            // The argument is the scale here.
            ("Decimal64(4)", Decimal(None)),
            ("DOUBLE PRECISION", Cast("DOUBLE")),
            ("FLOAT8", Cast("DOUBLE")),
            ("BOOL", Cast("BOOLEAN")),
            ("DATE", Cast("DATE")),
            ("DATETIME", Cast("TIMESTAMP")),
            ("datetime2(7)", Cast("TIMESTAMP_NS")),
            ("TIMESTAMP_NTZ(9)", Cast("TIMESTAMP_NS")),
            ("TIMESTAMPTZ", Text),
            ("INTERVAL", Text),
            ("BIT", Text),
            ("TEXT", Text),
            ("", Text),
        ] {
            assert_eq!(t(source), target, "{source}");
        }
    }

    /// The type and values of column `c` after loading `values` as `source`.
    fn load(source: &str, values: &[&str]) -> (String, Vec<String>, bool) {
        let s = AnalyticsSession::new().expect("session");
        let mut st = s.stage("t");
        st.columns(&[col("n", "INT4"), col("c", source)])
            .expect("columns");
        for (i, v) in values.iter().enumerate() {
            st.row(&[Some(i.to_string()), Some(v.to_string())])
                .expect("row");
        }
        st.row(&[Some(values.len().to_string()), None])
            .expect("row");
        let out = st.finish("v1").expect("finish");
        let r = s
            .run(
                "SELECT typeof(c), c::VARCHAR FROM hds_stage_t ORDER BY n",
                100,
            )
            .expect("query");
        let mut rows = r.result.rows;
        assert_eq!(rows.pop().expect("null row")[1], None);
        let ty = rows[0][0].clone().expect("type");
        let values = rows
            .into_iter()
            .map(|mut r| r.remove(1).expect("value"))
            .collect();
        (ty, values, out.text_columns == ["c"])
    }

    /// HDS-165: every digit is kept.
    #[test]
    fn decimals_keep_every_digit() {
        let long = "123456789012345678901234.567890";
        let (ty, values, text) = load("NUMERIC", &[long, "-0.10", "7"]);
        assert_eq!(ty, "DECIMAL(38,6)");
        assert_eq!(values, [long, "-0.100000", "7.000000"]);
        assert!(!text);

        // As declared, when the values keep to it …
        let (ty, values, _) = load("DECIMAL(10,2)", &["2.5", "12345678.90", "1.000"]);
        assert_eq!(ty, "DECIMAL(10,2)");
        assert_eq!(values, ["2.50", "12345678.90", "1.00"]);
        // … and SQLite does not make them: neither rounded nor refused.
        let (ty, values, _) = load("DECIMAL(4,2)", &["2.555", "1234.5"]);
        assert_eq!(ty, "DECIMAL(38,3)");
        assert_eq!(values, ["2.555", "1234.500"]);

        // Last zeros go before digits do.
        let zeros = format!("{}.{}", "9".repeat(20), "5".to_string() + &"0".repeat(29));
        let (ty, values, _) = load("NEWDECIMAL", &[&zeros]);
        assert_eq!(ty, "DECIMAL(38,1)");
        assert_eq!(values, [format!("{}.5", "9".repeat(20))]);

        // More than 38 digits, and what is not a number, stay as they came.
        for values in [
            vec!["1234567890123456789012345678901234567890", "1"],
            vec!["12345678901234567890.1234567890123456789", "1"],
            vec!["1.5", "NaN"],
            vec!["$1,234.50", "1"],
            vec!["1e3", ""],
        ] {
            let (ty, kept, text) = load("NUMERIC", &values);
            assert_eq!((ty.as_str(), text), ("VARCHAR", true), "{values:?}");
            assert_eq!(kept, values);
        }
    }

    /// SQLite keeps `1.5` in a column declared INTEGER, and a time of day in
    /// one declared DATE.
    #[test]
    fn values_that_would_be_cut_stay_text() {
        let (ty, values, text) = load("INTEGER", &["1", "1.5"]);
        assert_eq!((ty.as_str(), text), ("VARCHAR", true));
        assert_eq!(values, ["1", "1.5"]);
        let (ty, values, _) = load("INTEGER", &["1", "2.0", " -3 "]);
        assert_eq!(ty, "BIGINT");
        assert_eq!(values, ["1", "2", "-3"]);
        let (ty, _, _) = load("UInt64", &["18446744073709551615"]);
        assert_eq!(ty, "UBIGINT");

        let (ty, values, _) = load("DATE", &["2024-01-31", "2024-02-01 10:30:00"]);
        assert_eq!(ty, "VARCHAR");
        assert_eq!(values, ["2024-01-31", "2024-02-01 10:30:00"]);
        let (ty, _, _) = load(
            "DATE",
            &["2024-01-31 00:00:00", "infinity", "0044-03-15 (BC)"],
        );
        assert_eq!(ty, "DATE");
        // PostgreSQL's last date, which no TIMESTAMP reaches.
        let (ty, values, _) = load("DATE", &["5874897-12-31", "2024-01-31"]);
        assert_eq!((ty.as_str(), &*values[0]), ("DATE", "5874897-12-31"));
        // The same with a time of day, and times that no TIMESTAMP reaches.
        let (ty, _, _) = load("DATE", &["5874897-12-31 10:00:00"]);
        assert_eq!(ty, "VARCHAR");
        for source in ["TIMESTAMP", "DATETIME2"] {
            let (ty, _, _) = load(
                source,
                &["294276-12-31 23:59:59.5", "0044-03-15 10:00:00 BC"],
            );
            assert_eq!(ty, "VARCHAR", "{source}");
        }
        let (ty, values, _) = load("DATETIME2(7)", &["2024-02-01 10:30:00.1234567"]);
        assert_eq!(ty, "TIMESTAMP_NS");
        assert_eq!(values, ["2024-02-01 10:30:00.1234567"]);
        let (ty, values, _) = load("TIMESTAMP", &["2024-02-01 10:30:00.1234567"]);
        assert_eq!(
            (ty.as_str(), &*values[0]),
            ("VARCHAR", "2024-02-01 10:30:00.1234567")
        );
        let (ty, _, _) = load("TIMESTAMP", &["2024-02-01T10:30:00+02:00"]);
        assert_eq!(ty, "VARCHAR");
    }

    #[test]
    fn stages_typed_tables_and_keeps_bad_columns_as_text() {
        let s = AnalyticsSession::new().expect("session");
        assert!(!s.is_staged("orders", "v1").expect("check"));
        let mut st = s.stage("orders");
        st.columns(&[
            col("id", "INT4"),
            col("amount", "NUMERIC"),
            col("placed", "DATE"),
            col("code", "INTEGER"),
            col("", "TEXT"),
            col("id", "TEXT"),
        ])
        .expect("columns");
        st.row(&cells(&[
            Some("1"),
            Some("2.50"),
            Some("2024-01-31"),
            Some("7"),
            Some("x"),
            Some("a"),
        ]))
        .expect("row");
        st.row(&cells(&[
            Some("2"),
            None,
            Some("2024-02-01"),
            Some("n/a"),
            None,
            Some("b"),
        ]))
        .expect("row");
        let out = st.finish("v1").expect("finish");
        assert_eq!(out.table, "hds_stage_orders");
        assert_eq!(out.rows, 2);
        assert_eq!(out.text_columns, vec!["code".to_string()]);
        assert!(s.is_staged("orders", "v1").expect("check"));
        assert!(!s.is_staged("orders", "v2").expect("check"));

        let r = s
            .run(
                "SELECT typeof(id), typeof(amount), typeof(placed), typeof(code), column5, id_2, amount * 2 \
                 FROM hds_stage_orders ORDER BY id",
                10,
            )
            .expect("query");
        assert_eq!(
            r.result.rows[0],
            cells(&[
                Some("BIGINT"),
                Some("DECIMAL(38,2)"),
                Some("DATE"),
                Some("VARCHAR"),
                Some("x"),
                Some("a"),
                Some("5.00")
            ])
        );
        assert_eq!(r.result.rows[1][6], None);
    }

    #[test]
    fn an_abandoned_load_keeps_the_earlier_copy() {
        let s = AnalyticsSession::new().expect("session");
        let mut st = s.stage("t");
        st.columns(&[col("a", "TEXT")]).expect("columns");
        st.row(&cells(&[Some("old")])).expect("row");
        st.finish("v1").expect("finish");

        let mut st = s.stage("t");
        st.columns(&[col("a", "TEXT")]).expect("columns");
        st.row(&cells(&[Some("new")])).expect("row");
        drop(st);
        assert!(s.is_staged("t", "v1").expect("check"));
        let r = s.run("SELECT a FROM hds_stage_t", 10).expect("query");
        assert_eq!(r.result.rows, vec![cells(&[Some("old")])]);
        let leftovers = s
            .run(
                "SELECT count(*) FROM duckdb_tables() WHERE table_name LIKE '%loading'",
                1,
            )
            .expect("query");
        assert_eq!(leftovers.result.rows[0][0].as_deref(), Some("0"));

        // A source without columns is refused.
        let st = s.stage("empty");
        assert!(st.finish("v1").is_err());
    }
}
