//! Models as text for people and other tools: SQL, DBML, Mermaid, and a data
//! dictionary as Markdown or CSV. What a format cannot say is in the
//! warnings.
//!
//! Names and descriptions come from databases and shared files, so every
//! format quotes them, or replaces what it has no quoting for.

use std::collections::{HashMap, HashSet};
use std::path::Path;

use hds_file_engine::export::{ExportOptions, csv_text_field};
use serde::{Deserialize, Serialize};

use crate::ddl::{fk_relationships, generate};
use crate::model::{Cardinality, Column, DataModel, Entity, RefAction, Relationship};
use crate::store::{StoreError, write_export};
use crate::types;
use crate::validate::{Issue, Severity, validate};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ExportFormat {
    Sql,
    /// <https://dbml.dbdiagram.io/docs/>
    Dbml,
    /// <https://mermaid.js.org/syntax/entityRelationshipDiagram.html>
    Mermaid,
    MarkdownDictionary,
    CsvDictionary,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExportText {
    pub text: String,
    pub warnings: Vec<String>,
}

#[derive(Debug, thiserror::Error)]
pub enum ExportError {
    /// The errors of the model that keep SQL from being written.
    #[error("the model has {} errors", .0.len())]
    Invalid(Vec<Issue>),
    #[error("{0}")]
    Store(#[from] StoreError),
}

/// `model`, or only its tables with the ids `only`, as text. Refused with
/// the blocking issues where the format is SQL and the model has errors.
pub fn export_text(
    model: &DataModel,
    format: ExportFormat,
    only: Option<&HashSet<String>>,
) -> Result<ExportText, Vec<Issue>> {
    let mut out = Writer::default();
    let mut selected = model.clone();
    if let Some(only) = only {
        let names: HashMap<&str, &str> = model
            .entities
            .iter()
            .map(|e| (e.id.as_str(), e.name.as_str()))
            .collect();
        let name = |id: &str| names.get(id).copied().unwrap_or(id).to_string();
        selected.entities.retain(|e| only.contains(&e.id));
        selected.relationships.retain(|r| {
            let (parent, child) = (only.contains(&r.parent), only.contains(&r.child));
            if parent != child {
                out.warnings.push(format!(
                    "The relationship {} → {} is left out: one of its tables is not selected",
                    name(&r.child),
                    name(&r.parent)
                ));
            }
            parent && child
        });
    }
    match format {
        ExportFormat::Sql => {
            out.text = generate(&selected)?;
            let warnings = validate(&selected).into_iter();
            let warnings = warnings.filter(|i| i.severity == Severity::Warning);
            out.warnings.extend(warnings.map(|i| i.message));
        }
        ExportFormat::Dbml => out.dbml(&selected),
        ExportFormat::Mermaid => out.mermaid(&selected),
        ExportFormat::MarkdownDictionary => out.markdown(&selected),
        ExportFormat::CsvDictionary => out.csv(&selected),
    }
    Ok(ExportText {
        text: out.text,
        warnings: out.warnings,
    })
}

/// [`export_text`] into a file. An existing one is refused unless `overwrite`
/// says that the user agreed. Returns the warnings.
pub fn export_file(
    model: &DataModel,
    format: ExportFormat,
    only: Option<&HashSet<String>>,
    dest: &Path,
    overwrite: bool,
) -> Result<Vec<String>, ExportError> {
    let out = export_text(model, format, only).map_err(ExportError::Invalid)?;
    write_export(dest, out.text.as_bytes(), overwrite)?;
    Ok(out.warnings)
}

#[derive(Default)]
struct Writer {
    text: String,
    warnings: Vec<String>,
}

/// The type as the model's dialect writes it.
fn type_of(model: &DataModel, c: &Column) -> String {
    types::render_column(c, model.dialect).sql
}

/// `PK`, `FK`, `UQ` of a column.
fn keys(model: &DataModel, e: &Entity, c: &Column) -> Vec<&'static str> {
    let foreign = fk_relationships(model)
        .any(|r| r.child == e.id && r.columns.iter().any(|p| p.child == c.id));
    [(c.primary_key, "PK"), (foreign, "FK"), (c.unique, "UQ")]
        .into_iter()
        .filter_map(|(is, key)| is.then_some(key))
        .collect()
}

/// What a column refers to: `customers.id`.
fn references(model: &DataModel, e: &Entity, c: &Column) -> String {
    let targets: Vec<String> = fk_relationships(model)
        .filter(|r| r.child == e.id)
        .flat_map(|r| r.columns.iter().map(move |p| (r, p)))
        .filter(|(_, p)| p.child == c.id)
        .filter_map(|(r, p)| {
            let parent = model.entity(&r.parent)?;
            let column = parent.column(&p.parent)?;
            Some(format!("{}.{}", parent.qualified_name(), column.name))
        })
        .collect();
    targets.join(", ")
}

impl Writer {
    fn line(&mut self, text: &str) {
        self.text.push_str(text);
        self.text.push('\n');
    }

    // ---- DBML ----

    /// A quoted name. DBML has no way to write a `"` or a line break in it.
    fn dbml_name(&mut self, name: &str) -> String {
        let safe: String = name
            .chars()
            .map(|c| match c {
                '"' => '\'',
                c if c.is_control() => ' ',
                c => c,
            })
            .collect();
        if safe != name {
            self.warnings.push(format!(
                "DBML cannot write the name {name:?}; it is {safe:?} there"
            ));
        }
        format!("\"{safe}\"")
    }

    fn dbml_table(&mut self, e: &Entity) -> String {
        let name = self.dbml_name(&e.name);
        match e.schema.as_deref().filter(|s| !s.is_empty()) {
            Some(s) => format!("{}.{name}", self.dbml_name(s)),
            None => name,
        }
    }

    fn dbml_columns(&mut self, e: &Entity, ids: &[String]) -> String {
        let columns: Vec<&Column> = ids.iter().filter_map(|id| e.column(id)).collect();
        let names: Vec<String> = columns.iter().map(|c| self.dbml_name(&c.name)).collect();
        match names.as_slice() {
            [one] => one.clone(),
            names => format!("({})", names.join(", ")),
        }
    }

    fn dbml(&mut self, model: &DataModel) {
        let project = self.dbml_name(&model.name);
        self.line(&format!("Project {project} {{"));
        self.line(&format!(
            "  database_type: {}",
            dbml_text(model.dialect.profile().label)
        ));
        if !model.description.is_empty() {
            self.line(&format!("  Note: {}", dbml_text(&model.description)));
        }
        self.line("}");
        for e in &model.entities {
            let table = self.dbml_table(e);
            self.line(&format!("\nTable {table} {{"));
            let pk: Vec<String> = e.primary_key().iter().map(|c| c.id.clone()).collect();
            for c in &e.columns {
                let mut settings = Vec::new();
                if c.primary_key && pk.len() == 1 {
                    settings.push("pk".to_string());
                }
                if c.identity.is_some() {
                    settings.push("increment".into());
                }
                if c.unique {
                    settings.push("unique".into());
                }
                if !c.nullable {
                    settings.push("not null".into());
                }
                if let Some(d) = &c.default_value {
                    // It has no way to write these, and ends with the line.
                    let d = d.replace('`', "\"").replace(char::is_control, " ");
                    settings.push(format!("default: `{d}`"));
                }
                let mut note = c.description.clone();
                if let Some(x) = &c.expression {
                    if !note.is_empty() {
                        note.push('\n');
                    }
                    note.push_str(&format!("Calculated: {x}"));
                }
                if !note.is_empty() {
                    settings.push(format!("note: {}", dbml_text(&note)));
                }
                let settings = if settings.is_empty() {
                    String::new()
                } else {
                    format!(" [{}]", settings.join(", "))
                };
                let sql = type_of(model, c);
                let plain = |c: char| c.is_ascii_alphanumeric() || "_(),".contains(c);
                let kind = if sql.chars().all(plain) {
                    sql
                } else {
                    // Not a name, but quoted like one.
                    self.dbml_name(&sql)
                };
                let name = self.dbml_name(&c.name);
                self.line(&format!("  {name} {kind}{settings}"));
            }
            let mut indexes = Vec::new();
            if pk.len() > 1 {
                indexes.push(format!("{} [pk]", self.dbml_columns(e, &pk)));
            }
            let uniques = e.uniques.iter().map(|u| (&u.name, &u.columns, true));
            let others = e.indexes.iter().map(|i| (&i.name, &i.columns, i.unique));
            for (name, columns, unique) in uniques.chain(others) {
                let mut settings = Vec::new();
                if unique {
                    settings.push("unique".to_string());
                }
                if !name.is_empty() {
                    settings.push(format!("name: {}", dbml_text(name)));
                }
                let settings = if settings.is_empty() {
                    String::new()
                } else {
                    format!(" [{}]", settings.join(", "))
                };
                indexes.push(format!("{}{settings}", self.dbml_columns(e, columns)));
            }
            if !indexes.is_empty() {
                self.line("\n  indexes {");
                for i in indexes {
                    self.line(&format!("    {i}"));
                }
                self.line("  }");
            }
            let mut note: Vec<String> = Vec::new();
            if !e.description.is_empty() {
                note.push(e.description.clone());
            }
            for c in &e.checks {
                let name = if c.name.is_empty() { "Check" } else { &c.name };
                note.push(format!("{name}: {}", c.expression));
            }
            if !note.is_empty() {
                self.line(&format!("\n  Note: {}", dbml_text(&note.join("\n"))));
            }
            self.line("}");
        }
        for r in &model.relationships {
            self.dbml_reference(model, r);
        }
    }

    fn dbml_reference(&mut self, model: &DataModel, r: &Relationship) {
        let (Some(parent), Some(child)) = (model.entity(&r.parent), model.entity(&r.child)) else {
            return;
        };
        if r.cardinality == Cardinality::ManyToMany || r.columns.is_empty() {
            self.warnings.push(format!(
                "The relationship {} → {} is left out: it has no columns",
                child.name, parent.name
            ));
            return;
        }
        let ids = |f: fn(&crate::ColumnPair) -> &String| -> Vec<String> {
            r.columns.iter().map(|p| f(p).clone()).collect()
        };
        let parent_columns = self.dbml_columns(parent, &ids(|p| &p.parent));
        let child_columns = self.dbml_columns(child, &ids(|p| &p.child));
        let (parent, child) = (self.dbml_table(parent), self.dbml_table(child));
        let name = if r.name.is_empty() {
            String::new()
        } else {
            format!(" {}", self.dbml_name(&r.name))
        };
        let sign = if r.cardinality == Cardinality::OneToOne {
            "-"
        } else {
            "<"
        };
        let actions: Vec<String> = [("delete", r.on_delete), ("update", r.on_update)]
            .into_iter()
            .filter(|(_, a)| *a != RefAction::NoAction)
            .filter_map(|(on, a)| Some(format!("{on}: {}", a.sql()?.to_lowercase())))
            .collect();
        let actions = if actions.is_empty() {
            String::new()
        } else {
            format!(" [{}]", actions.join(", "))
        };
        self.line(&format!(
            "\nRef{name}: {parent}.{parent_columns} {sign} {child}.{child_columns}{actions}"
        ));
    }

    // ---- Mermaid ----

    fn mermaid(&mut self, model: &DataModel) {
        self.line("erDiagram");
        let mut taken = HashSet::new();
        let mut ids: HashMap<&str, String> = HashMap::new();
        for e in &model.entities {
            let base = mermaid_word(&e.name, "");
            let mut id = base.clone();
            let mut n = 2;
            // Words that begin another diagram element are no names.
            while matches!(
                id.to_lowercase().as_str(),
                "erdiagram" | "end" | "direction" | "style" | "classdef" | "class" | "title"
            ) || !taken.insert(id.clone())
            {
                id = format!("{base}_{n}");
                n += 1;
            }
            let shown = e.qualified_name();
            let alias = if shown == id {
                String::new()
            } else {
                format!("[{}]", mermaid_text(&shown))
            };
            self.line(&format!("    {id}{alias} {{"));
            for c in &e.columns {
                let sql = type_of(model, c);
                let kind = mermaid_word(&sql, "()[]");
                let name = mermaid_word(&c.name, "");
                let keys: Vec<&str> = keys(model, e, c)
                    .into_iter()
                    .map(|k| if k == "UQ" { "UK" } else { k })
                    .collect();
                // What had to be replaced, in its real spelling.
                let mut comment = Vec::new();
                if name != c.name {
                    comment.push(c.name.clone());
                }
                if kind != sql {
                    comment.push(sql.clone());
                }
                if !c.description.is_empty() {
                    comment.push(c.description.clone());
                }
                let mut line = format!("        {kind} {name}");
                if !keys.is_empty() {
                    line.push_str(&format!(" {}", keys.join(", ")));
                }
                if !comment.is_empty() {
                    line.push_str(&format!(" {}", mermaid_text(&comment.join("; "))));
                }
                self.line(&line);
            }
            self.line("    }");
            ids.insert(&e.id, id);
        }
        for r in &model.relationships {
            let (Some(parent), Some(child)) =
                (ids.get(r.parent.as_str()), ids.get(r.child.as_str()))
            else {
                continue;
            };
            let table = model.entity(&r.child);
            let columns: Vec<&Column> = r
                .columns
                .iter()
                .filter_map(|p| table?.column(&p.child))
                .collect();
            let optional = columns.iter().any(|c| c.nullable);
            let ends = match r.cardinality {
                Cardinality::ManyToMany => "}o--o{",
                Cardinality::OneToOne if optional => "|o--o|",
                Cardinality::OneToOne => "||--o|",
                Cardinality::OneToMany if optional => "|o--o{",
                Cardinality::OneToMany => "||--o{",
            };
            let names: Vec<&str> = columns.iter().map(|c| c.name.as_str()).collect();
            let label = if r.name.is_empty() {
                names.join(", ")
            } else {
                r.name.clone()
            };
            self.line(&format!(
                "    {parent} {ends} {child} : {}",
                mermaid_text(&label)
            ));
        }
    }

    // ---- dictionaries ----

    fn markdown(&mut self, model: &DataModel) {
        self.line(&format!("# {}", markdown_text(&model.name)));
        if !model.description.is_empty() {
            self.line(&format!("\n{}", markdown_text(&model.description)));
        }
        self.line(&format!("\nDatabase: {}", model.dialect.profile().label));
        for e in &model.entities {
            self.line(&format!("\n## {}\n", markdown_text(&e.qualified_name())));
            if !e.description.is_empty() {
                self.line(&format!("{}\n", markdown_text(&e.description)));
            }
            self.line("| Column | Type | Nullable | Key | Default | Description | References |");
            self.line("| --- | --- | --- | --- | --- | --- | --- |");
            for c in &e.columns {
                let cells: Vec<String> = dictionary_row(model, e, c)
                    .iter()
                    .map(|t| markdown_text(t))
                    .collect();
                self.line(&format!("| {} |", cells.join(" | ")));
            }
        }
    }

    fn csv(&mut self, model: &DataModel) {
        self.line("schema,table,column,type,nullable,key,default,description,references");
        for e in &model.entities {
            for c in &e.columns {
                let row = dictionary_row(model, e, c);
                let schema = e.schema.clone().unwrap_or_default();
                let cells: Vec<String> = [schema, e.name.clone()]
                    .iter()
                    .chain(&row)
                    .map(|t| csv_text_field(t, ExportOptions::default()))
                    .collect();
                self.line(&cells.join(","));
            }
        }
    }
}

/// Column, type, nullable, key, default, description, references.
fn dictionary_row(model: &DataModel, e: &Entity, c: &Column) -> [String; 7] {
    let default = match (&c.expression, &c.identity, &c.default_value) {
        (Some(x), ..) => format!("calculated: {x}"),
        (_, Some(_), _) => "automatic number".into(),
        (.., d) => d.clone().unwrap_or_default(),
    };
    [
        c.name.clone(),
        type_of(model, c),
        if c.nullable { "yes" } else { "no" }.into(),
        keys(model, e, c).join(", "),
        default,
        c.description.clone(),
        references(model, e, c),
    ]
}

fn dbml_text(text: &str) -> String {
    let text = text.replace('\\', "\\\\").replace('\'', "\\'");
    if text.contains(['\n', '\r']) {
        format!("'''{}'''", text.replace("\r\n", "\n").replace('\r', "\n"))
    } else {
        format!("'{text}'")
    }
}

/// `text` as a Mermaid word: letters, digits, `_` and `also`.
fn mermaid_word(text: &str, also: &str) -> String {
    let safe: String = text
        .chars()
        .map(|c| match c {
            c if c.is_ascii_alphanumeric() || also.contains(c) => c,
            _ => '_',
        })
        .collect();
    if safe.starts_with(|c: char| c.is_ascii_alphabetic()) {
        safe
    } else {
        format!("t_{}", safe.trim_start_matches(|c| also.contains(c)))
    }
}

/// Quoted text. Mermaid has no escape for `"`, but reads character entities.
fn mermaid_text(text: &str) -> String {
    let safe: String = text
        .chars()
        .map(|c| match c {
            '"' => '\'',
            c if c.is_control() => ' ',
            c => c,
        })
        .collect();
    format!("\"{safe}\"")
}

/// Text that Markdown shows as it is, also in a table's cell.
fn markdown_text(text: &str) -> String {
    let mut out = String::new();
    let text = text.replace("\r\n", "\n");
    let mut before = ' ';
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '\n' | '\r' => out.push_str("<br>"),
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '\\' | '|' | '`' | '*' | '[' | ']' | '#' | '~' => {
                out.push('\\');
                out.push(c);
            }
            // Inside a word it is plain.
            '_' if !(before.is_alphanumeric()
                && chars.peek().is_some_and(|n| n.is_alphanumeric())) =>
            {
                out.push_str("\\_");
            }
            c if c.is_control() => out.push(' '),
            c => out.push(c),
        }
        before = c;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::*;
    use crate::tests_support::shop;

    /// customers and orders with everything a format can trip over.
    fn sample() -> DataModel {
        let mut m = shop();
        m.dialect = Dialect::Postgres;
        m.description = "It's a \"shop\"".into();
        let customers = &mut m.entities[0];
        customers.schema = Some("crm".into());
        customers.columns[0].identity = Some(Identity::default());
        customers.columns[1].description = "First | last\n<b>".into();
        customers.columns[1].unique = true;
        let orders = &mut m.entities[1];
        orders.name = "my orders".into();
        orders.columns[2].default_value = Some("0".into());
        orders.columns.push(Column {
            native: Some(Dialect::Postgres),
            expression: Some("total * 2".into()),
            ..Column::new("c9", "=2+3", "timestamp(3) without time zone")
        });
        orders.indexes.push(ModelIndex {
            name: "ix".into(),
            columns: vec!["c4".into(), "c5".into()],
            unique: false,
        });
        orders.checks.push(ModelCheck {
            name: "ck".into(),
            expression: "total > 0".into(),
        });
        m.relationships[0].on_delete = RefAction::SetNull;
        m
    }

    fn text(m: &DataModel, f: ExportFormat) -> String {
        let out = export_text(m, f, None).expect("export");
        assert!(out.warnings.is_empty(), "{:?}", out.warnings);
        out.text
    }

    #[test]
    fn dbml() {
        assert_eq!(
            text(&sample(), ExportFormat::Dbml),
            r#"Project "Shop" {
  database_type: 'PostgreSQL'
  Note: 'It\'s a "shop"'
}

Table "crm"."customers" {
  "id" INTEGER [pk, increment, not null]
  "name" VARCHAR(80) [unique, note: '''First | last
<b>''']
}

Table "my orders" {
  "id" INTEGER [pk, not null]
  "customer_id" INTEGER
  "total" NUMERIC(10,2) [default: `0`]
  "=2+3" "timestamp(3) without time zone" [note: 'Calculated: total * 2']

  indexes {
    ("customer_id", "total") [name: 'ix']
  }

  Note: 'ck: total > 0'
}

Ref: "crm"."customers"."id" < "my orders"."customer_id" [delete: set null]
"#
        );
        let mut m = sample();
        m.entities[0].name = "a\"b".into();
        let out = export_text(&m, ExportFormat::Dbml, None).expect("export");
        assert!(out.text.contains("Table \"crm\".\"a'b\""), "{}", out.text);
        assert!(!out.warnings.is_empty());
        // An expression ends with its line there.
        let mut m = sample();
        m.entities[1].columns[2].default_value = Some("(1\n+ 2)".into());
        let out = text(&m, ExportFormat::Dbml);
        assert!(out.contains("[default: `(1 + 2)`]"), "{out}");
    }

    #[test]
    fn mermaid() {
        assert_eq!(
            text(&sample(), ExportFormat::Mermaid),
            r#"erDiagram
    customers["crm.customers"] {
        INTEGER id PK
        VARCHAR(80) name UK "First | last <b>"
    }
    my_orders["my orders"] {
        INTEGER id PK
        INTEGER customer_id FK
        NUMERIC(10_2) total "NUMERIC(10,2)"
        timestamp(3)_without_time_zone t__2_3 "=2+3; timestamp(3) without time zone"
    }
    customers |o--o{ my_orders : "customer_id"
"#
        );
        let mut m = sample();
        m.entities[0].name = "my-orders".into();
        m.entities[0].schema = None;
        let text = text(&m, ExportFormat::Mermaid);
        assert!(text.contains("my_orders[\"my-orders\"]"), "{text}");
        assert!(text.contains("my_orders_2[\"my orders\"]"), "{text}");
        assert!(text.contains("my_orders |o--o{ my_orders_2"), "{text}");
    }

    #[test]
    fn dictionaries() {
        let markdown = text(&sample(), ExportFormat::MarkdownDictionary);
        for line in [
            "# Shop",
            "## crm.customers",
            "| name | VARCHAR(80) | yes | UQ |  | First \\| last<br>&lt;b&gt; |  |",
            "| customer_id | INTEGER | yes | FK |  |  | crm.customers.id |",
        ] {
            assert!(markdown.lines().any(|l| l == line), "{line}\n{markdown}");
        }
        assert_eq!(
            text(&sample(), ExportFormat::CsvDictionary),
            "schema,table,column,type,nullable,key,default,description,references\n\
             crm,customers,id,INTEGER,no,PK,automatic number,,\n\
             crm,customers,name,VARCHAR(80),yes,UQ,,\"First | last\n<b>\",\n\
             ,my orders,id,INTEGER,no,PK,,,\n\
             ,my orders,customer_id,INTEGER,yes,FK,,,crm.customers.id\n\
             ,my orders,total,\"NUMERIC(10,2)\",yes,,0,,\n\
             ,my orders,'=2+3,timestamp(3) without time zone,yes,,calculated: total * 2,,\n",
            "a formula is written as text"
        );
    }

    #[test]
    fn selected_tables_only_and_files_are_replaced_only_when_asked() {
        let m = shop();
        let only = HashSet::from(["e2".to_string()]);
        let out = export_text(&m, ExportFormat::Sql, Some(&only)).expect("export");
        assert!(out.text.contains("\"orders\"") && !out.text.contains("customers"));
        assert_eq!(out.warnings.len(), 1);
        assert!(out.warnings[0].contains("orders → customers"));

        let dir = tempfile::tempdir().expect("tmp");
        let dest = dir.path().join("shop.sql");
        let warnings = export_file(&m, ExportFormat::Sql, None, &dest, false).expect("write");
        assert!(warnings.is_empty());
        let written = std::fs::read_to_string(&dest).expect("read");
        assert_eq!(written, text(&m, ExportFormat::Sql));
        assert!(matches!(
            export_file(&m, ExportFormat::Dbml, None, &dest, false),
            Err(ExportError::Store(_))
        ));
        assert_eq!(std::fs::read_to_string(&dest).expect("read"), written);

        // A model with errors does not cost the file that is there.
        let mut broken = m.clone();
        broken.entities[0].columns.clear();
        assert!(matches!(
            export_file(&broken, ExportFormat::Sql, None, &dest, true),
            Err(ExportError::Invalid(_))
        ));
        assert_eq!(std::fs::read_to_string(&dest).expect("read"), written);

        export_file(&m, ExportFormat::Dbml, None, &dest, true).expect("agreed to");
        assert_eq!(
            std::fs::read_to_string(&dest).expect("read"),
            text(&m, ExportFormat::Dbml)
        );
        assert_eq!(std::fs::read_dir(dir.path()).expect("ls").count(), 1);
    }
}
