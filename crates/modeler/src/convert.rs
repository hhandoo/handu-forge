//! A model for another database: its native types are spelled anew, and what
//! that loses is said. Portable types are for every dialect and stay.

use serde::Serialize;

use crate::ddl::{is_simple_default, translated_default};
use crate::model::{DataModel, Dialect};
use crate::types;

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct TypeChange {
    /// Ids.
    pub entity: String,
    pub column: String,
    pub from: String,
    pub to: String,
    /// What the new type cannot hold; `None` when nothing is lost.
    pub loss: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Conversion {
    pub model: DataModel,
    pub changes: Vec<TypeChange>,
    /// What was left out, or has to be looked at.
    pub notes: Vec<String>,
}

/// `model` for `target`. Validation says what is still missing.
pub fn convert(model: &DataModel, target: Dialect) -> Conversion {
    let mut out = Conversion {
        model: model.clone(),
        changes: Vec::new(),
        notes: Vec::new(),
    };
    out.model.dialect = target;
    let label = target.profile().label;
    for e in &mut out.model.entities {
        for c in &mut e.columns {
            let name = format!("{}.{}", e.name, c.name);
            if c.native.is_none_or(|own| own == target) {
                continue;
            }
            let rendered = types::render_column(c, target);
            if let Some(d) = &c.default_value {
                let d = translated_default(c, d, target);
                if !is_simple_default(&d) {
                    out.notes
                        .push(format!("{name}: check the default {d} for {label}"));
                }
                c.default_value = Some(d);
            }
            if let Some(x) = &c.expression {
                out.notes
                    .push(format!("{name}: check the expression {x} for {label}"));
                // PostgreSQL knows VIRTUAL only since version 18.
                if target == Dialect::Postgres {
                    c.stored = None;
                }
            }
            if let Some(collation) = c.collation.take() {
                out.notes
                    .push(format!("{name}: the collation {collation} is left out"));
            }
            if target != Dialect::Mysql
                && let Some(x) = c.on_update.take()
            {
                out.notes
                    .push(format!("{name}: {label} has no ON UPDATE {x} for a column"));
            }
            let to = rendered.sql;
            out.changes.push(TypeChange {
                entity: e.id.clone(),
                column: c.id.clone(),
                from: std::mem::replace(&mut c.data_type, to.clone()),
                to,
                loss: if rendered.unavailable {
                    Some(format!("{label} has nothing like it; choose another type"))
                } else {
                    rendered.loss
                },
            });
            // A type nothing is known about stays marked as what it is, so
            // that validation stops the DDL.
            if !rendered.unavailable {
                c.native = Some(target);
            }
        }
        for check in &e.checks {
            out.notes.push(format!(
                "{}: check the condition {} for {label}",
                e.name, check.expression
            ));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::Column;
    use crate::tests_support::shop;
    use crate::validate::validate;

    #[test]
    fn native_types_are_translated_and_losses_said() {
        let mut m = shop();
        m.dialect = Dialect::Mysql;
        let columns = &mut m.entities[1].columns;
        for (id, ty, default) in [
            ("a", "tinyint(1)", Some("1")),
            ("b", "enum('x','yy')", None),
            ("c", "bigint unsigned", None),
            ("d", "datetime(3)", Some("CURRENT_TIMESTAMP(3)")),
            ("e", "geometry", None),
            ("f", "int", None),
        ] {
            columns.push(Column {
                native: Some(Dialect::Mysql),
                default_value: default.map(str::to_string),
                ..Column::new(id, id, ty)
            });
        }
        let out = convert(&m, Dialect::Postgres);
        let c = |id: &str| out.model.entities[1].column(id).expect("column").clone();
        assert_eq!(c("a").data_type, "BOOLEAN");
        assert_eq!(c("a").default_value.as_deref(), Some("TRUE"));
        assert_eq!(c("b").data_type, "VARCHAR(2)");
        assert_eq!(c("c").data_type, "NUMERIC(20,0)");
        assert_eq!(c("d").data_type, "TIMESTAMP(3)");
        assert_eq!(c("f").data_type, "INTEGER");
        assert_eq!(c("c4").data_type, "integer", "portable types stay");
        assert_eq!(out.changes.len(), 6);
        let lossless: Vec<&str> = out
            .changes
            .iter()
            .filter(|c| c.loss.is_none())
            .map(|c| c.column.as_str())
            .collect();
        assert_eq!(lossless, ["d", "f"]);
        // The same is said before the conversion, for the dialect alone.
        m.dialect = Dialect::Postgres;
        let warned = validate(&m);
        assert_eq!(
            warned
                .iter()
                .filter(|i| i.code == "type_conversion")
                .count(),
            4,
            "{warned:?}"
        );
    }

    #[test]
    fn a_type_without_a_counterpart_stops_the_ddl() {
        let mut m = shop();
        m.dialect = Dialect::Postgres;
        m.entities[1].columns.push(Column {
            native: Some(Dialect::Postgres),
            ..Column::new("a", "a", "tsvector")
        });
        assert!(crate::generate_ddl(&m).is_ok());
        let out = convert(&m, Dialect::Sqlite);
        assert!(out.changes[0].loss.is_some());
        let issues = crate::generate_ddl(&out.model).expect_err("refused");
        assert_eq!(issues[0].code, "type_not_available");
    }

    /// PostgreSQL's `numeric(2,5)` holds up to 0.00099; MySQL and DuckDB
    /// want at least as many digits in all as after the point.
    #[test]
    fn decimals_with_more_places_than_digits_are_widened() {
        for (target, sql) in [
            (Dialect::Mysql, "DECIMAL(5,5)"),
            (Dialect::Duckdb, "DECIMAL(5,5)"),
        ] {
            let c = Column {
                native: Some(Dialect::Postgres),
                ..Column::new("a", "a", "numeric(2,5)")
            };
            assert_eq!(types::render_column(&c, target).sql, sql);
        }
    }
}
