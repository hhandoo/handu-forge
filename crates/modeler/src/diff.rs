//! Diff-to-ALTER: the statements that bring a live database's tables in line
//! with a model.
//!
//! The live side is a model as well, read by [`read_live`], so both sides are
//! compared in the same terms. Tables are matched by schema and name and
//! columns by name, both ignoring case. A rename therefore looks like a drop
//! plus an add; the plan says so in its notes.
//!
//! Each step says whether it can destroy data (dropping a table or column,
//! narrowing a type). The caller shows that to the user and runs nothing
//! without confirmation. Changes a dialect cannot make with `ALTER TABLE`
//! (for example a type change on SQLite, which needs a table rebuild) are
//! not attempted: they are listed in [`MigrationPlan::manual`]. So are
//! differences of keys, indexes and checks, and everything about a table that
//! could not be read.
//!
//! MySQL and MariaDB restate a whole column to change one thing about it.
//! What the live column has and the model lacks (a comment, `ON UPDATE`, a
//! collation, `AUTO_INCREMENT`) is therefore written again, never dropped.

use std::collections::{HashMap, HashSet};

use hds_connectors::{ColumnMeta, Connector, ConnectorResult, ObjectKind, RowSink, TableDetails};
use serde::Serialize;

use crate::ddl::{
    MAX_COLUMN_COMMENT, MAX_TABLE_COMMENT, column_line, comment_on, comments, create_index,
    create_table, creation_order, fk_clause, fk_relationships, in_parentheses, kept_comment, quote,
    refers_to_own_index, table_name, translated_default,
};
use crate::dialect::ForeignKeys;
use crate::model::{
    Cardinality, Column, DataModel, Dialect, Entity, Origin, RefAction, Relationship,
};
use crate::names::Names;
use crate::reverse::{
    ImportOptions, ImportProgress, TableIndex, TableRef, build_model, dialect_of, read_tables,
};
use crate::types::{self, Kind};
use crate::validate::{Issue, Severity, validate};

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct MigrationStep {
    /// One SQL statement, ending with `;`.
    pub sql: String,
    /// What the statement does, in words.
    pub summary: String,
    /// Dropping a table or column, or changing a column's type, can lose data.
    pub destructive: bool,
}

impl MigrationStep {
    fn new(sql: String, summary: String) -> Self {
        Self {
            sql,
            summary,
            destructive: false,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize)]
pub struct MigrationPlan {
    pub steps: Vec<MigrationStep>,
    /// Differences that are not turned into SQL, with the reason.
    pub manual: Vec<String>,
    /// These statements were never run on a real database of this kind.
    pub untested: bool,
}

impl MigrationPlan {
    pub fn is_empty(&self) -> bool {
        self.steps.is_empty() && self.manual.is_empty()
    }

    pub fn has_destructive(&self) -> bool {
        self.steps.iter().any(|s| s.destructive)
    }

    /// The steps as one script, destructive ones marked with a comment.
    pub fn script(&self) -> String {
        let mut out = String::new();
        if self.untested {
            out.push_str("-- Not tested on a real database of this kind: check it first.\n");
        }
        for s in &self.steps {
            out.push_str(&format!(
                "-- {}{}\n{}\n",
                if s.destructive {
                    "[may lose data] "
                } else {
                    ""
                },
                crate::ddl::comment_text(&s.summary),
                s.sql.trim()
            ));
        }
        for m in &self.manual {
            out.push_str(&format!(
                "-- Not changed: {}\n",
                crate::ddl::comment_text(m)
            ));
        }
        out
    }
}

/// Options for [`diff`] and [`diff_live`].
#[derive(Debug, Clone, Copy, Default)]
pub struct DiffOptions {
    /// Drop live tables that the model does not have. Off by default: a
    /// model often covers only part of a database.
    pub drop_missing_tables: bool,
}

// ---- the live side -------------------------------------------------------------------

/// The tables of a database that matter for a model.
#[derive(Debug, Clone)]
pub struct LiveSchema {
    /// The tables that were read: those of the model, and others only when
    /// the comparison needs them.
    pub model: DataModel,
    /// Tables in the model's schemas that the model does not have.
    pub extra_tables: Vec<TableRef>,
    /// Tables that are there, or may be, and could not be read, with the
    /// reason. They are neither created, changed nor dropped.
    pub unreadable: Vec<(TableRef, String)>,
    /// Where tables of the model without a schema are.
    default_schema: Option<String>,
    /// The schemas that were found, as the database spells them.
    schemas: Vec<String>,
    facts: Facts,
    untested: bool,
}

/// What a comparison must know about live tables and a model cannot say.
/// By the ids of the live model.
#[derive(Debug, Clone, Default)]
struct Facts {
    /// Tables with an index of any kind that is no key.
    indexed: HashSet<String>,
    /// Columns that cannot be restated, with the reason.
    fixed: HashMap<String, String>,
    /// Columns that a foreign key of a table outside the live model refers
    /// to, with that table's name.
    held: HashMap<String, String>,
}

/// Collects the rows of a small result.
struct Rows(Vec<Vec<Option<String>>>);

impl RowSink for Rows {
    fn columns(&mut self, _: &[ColumnMeta]) -> ConnectorResult<()> {
        Ok(())
    }
    fn row(&mut self, row: &[Option<String>]) -> ConnectorResult<()> {
        self.0.push(row.to_vec());
        Ok(())
    }
}

/// Read what [`diff_live`] compares `model` with: the names of all tables in
/// every schema the model uses, and the definitions of the model's tables.
/// A table of the model without a schema is looked for in `default_schema`.
///
/// `progress` is asked between batches; `false` ends the read with
/// `ConnectorError::Cancelled`.
pub fn read_live(
    conn: &mut dyn Connector,
    database: &str,
    default_schema: Option<&str>,
    model: &DataModel,
    opts: DiffOptions,
    progress: &mut dyn FnMut(ImportProgress) -> bool,
) -> ConnectorResult<LiveSchema> {
    let dialect = dialect_of(conn)?;
    let profile = dialect.profile();
    let caps = conn.capabilities();
    let default_schema = caps.schemas.then(|| {
        default_schema
            .filter(|s| !s.is_empty())
            .unwrap_or(profile.sql.default_schema)
            .to_string()
    });
    let schema_of = |e: &Entity| {
        let own = e.schema.clone().filter(|s| !s.is_empty());
        own.filter(|_| profile.schemas)
            .or_else(|| default_schema.clone())
    };
    // On engines without schemas, a model's schema is a database.
    let place = |schema: &Option<String>| match schema {
        Some(s) if !caps.schemas => (s.clone(), None),
        _ => (database.to_string(), schema.clone()),
    };
    let mut schemas: Vec<Option<String>> = Vec::new();
    for e in &model.entities {
        let schema = schema_of(e);
        if !schemas.contains(&schema) {
            schemas.push(schema);
        }
    }
    let known: Vec<String> = if caps.schemas {
        conn.list_schemas(database)?
    } else if schemas.iter().any(Option::is_some) {
        conn.list_databases()?
    } else {
        Vec::new()
    };

    let mut wanted: Vec<TableRef> = Vec::new();
    let mut extra_tables: Vec<TableRef> = Vec::new();
    let mut unreadable: Vec<(TableRef, String)> = Vec::new();
    let mut found: Vec<Option<String>> = Vec::new();
    for schema in &schemas {
        let own: Vec<&Entity> = model
            .entities
            .iter()
            .filter(|e| schema_of(e) == *schema)
            .collect();
        let mut none = |reason: &str| {
            unreadable.extend(own.iter().map(|e| {
                let table = TableRef {
                    schema: schema.clone(),
                    name: e.name.clone(),
                };
                (table, reason.to_string())
            }));
        };
        // Some engines answer with an empty list for a schema that is not
        // there or not open to this user.
        // PostgreSQL tells `Sales` and `sales` apart.
        let spelled = |s: &String| {
            let any_case = |k: &&String| dialect != Dialect::Postgres && k.eq_ignore_ascii_case(s);
            known
                .iter()
                .find(|k| *k == s)
                .or(known.iter().find(any_case))
        };
        let schema = match schema {
            None => None,
            Some(s) => match spelled(s) {
                Some(k) => Some(k.clone()),
                None => {
                    none(&format!("{s} does not exist, or this user cannot see it"));
                    continue;
                }
            },
        };
        if !found.contains(&schema) {
            found.push(schema.clone());
        }
        let (db, in_schema) = place(&schema);
        let objects = match conn.list_objects(&db, in_schema.as_deref()) {
            Ok(objects) => objects,
            Err(e) if e.stops_everything() => return Err(e),
            Err(e) => {
                none(&e.to_string());
                continue;
            }
        };
        let names: HashSet<String> = own.iter().map(|e| e.name.to_lowercase()).collect();
        for o in objects.into_iter().filter(|o| o.kind.is_relation()) {
            let ours = names.contains(&o.name.to_lowercase());
            let table = TableRef {
                schema: schema.clone(),
                name: o.name,
            };
            match (o.kind, ours) {
                (ObjectKind::Table, true) => wanted.push(table),
                (ObjectKind::Table, false) => extra_tables.push(table),
                (_, true) => unreadable.push((table, "a view has this name".into())),
                (_, false) => {}
            }
        }
    }
    // The order of drops follows from foreign keys, and DuckDB refuses to
    // change a table that any other one refers to.
    if opts.drop_missing_tables || dialect == Dialect::Duckdb {
        wanted.extend(extra_tables.iter().cloned());
    }
    let mut read = |schema: Option<&str>, names: &[String]| {
        let (db, in_schema) = place(&schema.map(str::to_string));
        conn.describe_many(&db, in_schema.as_deref(), names)
    };
    let (described, failed) = read_tables(&mut read, &wanted, progress)?;
    unreadable.extend(failed);
    let import = ImportOptions {
        dialect,
        database: database.into(),
        tables: Vec::new(),
        model_id: "live".into(),
        model_name: "live".into(),
    };
    let live = build_model(&import, &described).model;
    let mut facts = Facts {
        indexed: live
            .entities
            .iter()
            .zip(&described)
            .filter(|(_, (_, details))| has_index(details))
            .map(|(e, _)| e.id.clone())
            .collect(),
        ..Facts::default()
    };
    // What the import left out is still there, and a step would undo it.
    for (e, (_, details)) in live.entities.iter().zip(&described) {
        for (c, read) in e.columns.iter().zip(&details.columns) {
            let default = read.default_value.as_deref().unwrap_or("null").trim();
            let why = if read.generated.is_some() && c.expression.is_none() {
                "the column is calculated in a way the model cannot hold"
            } else if dialect == Dialect::Mysql
                && read.generated.is_none()
                && c.identity.is_none()
                && c.default_value.is_none()
                && !default.eq_ignore_ascii_case("null")
            {
                "the column has a default the model cannot hold"
            } else {
                continue;
            };
            facts.fixed.insert(c.id.clone(), why.into());
        }
    }
    if dialect == Dialect::Mysql {
        for schema in &found {
            let (db, _) = place(schema);
            let sql = format!(
                "SELECT TABLE_NAME, COLUMN_NAME, EXTRA FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = {} AND EXTRA <> ''",
                profile.sql.literal(&db)
            );
            let mut rows = Rows(Vec::new());
            conn.stream_query_read_only(Some(database), &sql, &mut rows)?;
            let index = TableIndex::new(&live);
            let sql = format!(
                "SELECT REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME, TABLE_SCHEMA, TABLE_NAME FROM information_schema.KEY_COLUMN_USAGE WHERE REFERENCED_TABLE_SCHEMA = {}",
                profile.sql.literal(&db)
            );
            let mut keys = Rows(Vec::new());
            conn.stream_query_read_only(Some(database), &sql, &mut keys)?;
            for row in keys.0 {
                let [Some(table), Some(column), Some(from), Some(child)] = row.as_slice() else {
                    continue;
                };
                // The live model names the connection's own database not at all.
                let read = |s: &Option<String>| {
                    place(s).0.eq_ignore_ascii_case(from)
                        && index
                            .find(s.as_deref().unwrap_or_default(), child, "")
                            .is_some()
                };
                if found.iter().any(read) {
                    continue;
                }
                let column = index
                    .find(schema.as_deref().unwrap_or_default(), table, "")
                    .and_then(|i| live.entities[i].column_by_name(column));
                if let Some(c) = column {
                    facts.held.insert(c.id.clone(), format!("{from}.{child}"));
                }
            }
            for row in rows.0 {
                let [Some(table), Some(column), Some(extra)] = row.as_slice() else {
                    continue;
                };
                let extra = extra.to_uppercase();
                let property = ["INVISIBLE", "WITHOUT SYSTEM VERSIONING"]
                    .into_iter()
                    .find(|p| extra.contains(p));
                let schema = schema.as_deref().unwrap_or_default();
                let column = index
                    .find(schema, table, "")
                    .and_then(|i| live.entities[i].column_by_name(column));
                if let (Some(property), Some(c)) = (property, column) {
                    facts
                        .fixed
                        .insert(c.id.clone(), format!("the column is {property}"));
                }
            }
        }
    }
    Ok(LiveSchema {
        model: live,
        extra_tables,
        unreadable,
        default_schema,
        schemas: found.into_iter().flatten().collect(),
        facts,
        untested: !conn.driver().modeling.ddl_tested,
    })
}

fn has_index(details: &TableDetails) -> bool {
    details
        .indexes
        .iter()
        .any(|i| !i.primary && !details.constraints.iter().any(|c| c.name == i.name))
}

/// The statements that make the database `live` was read from match `model`.
///
/// Refused (with the blocking issues) when the model has validation errors.
pub fn diff_live(
    model: &DataModel,
    live: &LiveSchema,
    opts: DiffOptions,
) -> Result<MigrationPlan, Vec<Issue>> {
    let mut model = model.clone();
    if live.default_schema.is_some() {
        // Named in full: the statements must not depend on a search path.
        for e in &mut model.entities {
            if e.schema.as_deref().unwrap_or_default().is_empty() {
                e.schema.clone_from(&live.default_schema);
            }
        }
    }
    for s in model.entities.iter_mut().filter_map(|e| e.schema.as_mut()) {
        if !live.schemas.contains(s)
            && let Some(k) = live.schemas.iter().find(|k| k.eq_ignore_ascii_case(s))
            && !live
                .unreadable
                .iter()
                .any(|(t, _)| t.schema.as_ref() == Some(s))
        {
            s.clone_from(k);
        }
    }
    let mut plan = Differ::new(&model, &live.model, &live.facts, &live.unreadable)?.plan(opts);
    plan.untested = live.untested;
    let index = TableIndex::new(&live.model);
    let left = live.extra_tables.iter().filter(|t| {
        let schema = t.schema.as_deref().unwrap_or_default();
        index.find(schema, &t.name, "").is_none() && !live.unreadable.iter().any(|(u, _)| u == *t)
    });
    let left: Vec<String> = left.map(TableRef::to_string).collect();
    plan.manual.extend(tables_left(&left));
    Ok(plan)
}

/// The statements that make `live` match `model`, for two models.
///
/// Refused (with the blocking issues) when the model has validation errors.
pub fn diff(
    model: &DataModel,
    live: &DataModel,
    opts: DiffOptions,
) -> Result<MigrationPlan, Vec<Issue>> {
    let facts = Facts {
        indexed: live
            .entities
            .iter()
            .filter(|e| !e.indexes.is_empty())
            .map(|e| e.id.clone())
            .collect(),
        ..Facts::default()
    };
    let mut plan = Differ::new(model, live, &facts, &[])?.plan(opts);
    plan.untested = !model.dialect.ddl_tested();
    Ok(plan)
}

/// One line about tables that stay as they are, however many they are.
fn tables_left(names: &[String]) -> Option<String> {
    const SHOWN: usize = 10;
    match names {
        [] => None,
        [name] => Some(format!(
            "table {name} is not in the model and is left as it is"
        )),
        _ => {
            let shown = names[..names.len().min(SHOWN)].join(", ");
            let more = match names.len().saturating_sub(SHOWN) {
                0 => String::new(),
                n => format!(" and {n} more"),
            };
            Some(format!(
                "{} tables are not in the model and are left as they are: {shown}{more}",
                names.len()
            ))
        }
    }
}

// ---- comparing values ------------------------------------------------------------------

/// `sql` with the spaces outside quotes left out and the letters outside
/// quotes in lower case. `also` names more characters to leave out.
fn normal(sql: &str, also: &[char]) -> String {
    let mut out = String::new();
    let mut in_text = false;
    for c in sql.chars() {
        if c == '\'' {
            in_text = !in_text;
        }
        if in_text {
            out.push(c);
        } else if !c.is_whitespace() && !also.contains(&c) {
            out.extend(c.to_lowercase());
        }
    }
    out
}

/// An expression for comparison: engines add parentheses and quotes of their
/// own, and DuckDB a cast around a calculated column.
fn canonical_expression(sql: &str) -> String {
    let lower = sql.trim().to_lowercase();
    let inner = lower
        .starts_with("cast(")
        .then(|| sql.trim().get(5..sql.trim().len().saturating_sub(1)))
        .flatten()
        .filter(|_| in_parentheses(&sql.trim()[4..]))
        .and_then(|s| s.to_lowercase().rfind(" as ").and_then(|i| s.get(..i)));
    normal(inner.unwrap_or(sql), &['(', ')', '`', '"'])
}

/// A default in canonical form: casts (`'a'::text`), outer parentheses and
/// the quotes of a single value removed, so `('0')` and `0` compare equal.
fn canonical_default(sql: &str, d: Dialect) -> String {
    // It also writes `\'` for the `''` of a text in an expression.
    let doubled = (d == Dialect::Mysql).then(|| sql.replace("\\'", "''"));
    let mut s = doubled.as_deref().unwrap_or(sql).trim();
    loop {
        let before = s;
        if let Some(i) = s.rfind("::")
            && types::parse_type(&s[i + 2..], Some(Dialect::Postgres)).is_ok()
        {
            s = s[..i].trim_end();
        }
        if in_parentheses(s) {
            s = s[1..s.len() - 1].trim();
        }
        if s == before {
            break;
        }
    }
    // MySQL names the character set of a text.
    if d == Dialect::Mysql
        && let Some(i) = s.find('\'')
        && s.starts_with('_')
        && s[..i]
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_')
    {
        s = &s[i..];
    }
    let text = s
        .strip_prefix('\'')
        .and_then(|t| t.strip_suffix('\''))
        .filter(|t| !t.replace("''", "").contains('\''));
    if let Some(text) = text {
        return text.replace("''", "'");
    }
    let s = normal(s, &[]);
    let s = match (s.as_str(), d) {
        (
            "now()" | "current_timestamp()" | "get_current_timestamp()" | "transaction_timestamp()",
            _,
        ) => "current_timestamp".into(),
        ("curdate()" | "current_date()" | "today()", _) => "current_date".into(),
        ("true", Dialect::Mysql) => "1".into(),
        ("false", Dialect::Mysql) => "0".into(),
        _ => match s.strip_prefix("now(") {
            Some(digits) => format!("current_timestamp({digits}"),
            None => s,
        },
    };
    // There the precision is always that of the column.
    if d == Dialect::Mysql && s.starts_with("current_timestamp(") {
        return "current_timestamp".into();
    }
    s
}

fn defaults_differ(model: &Column, live: &Column, d: Dialect) -> bool {
    let given = |c: &Column| {
        let v = c.default_value.as_deref();
        let v = v.filter(|v| !v.trim().eq_ignore_ascii_case("null"));
        v.map(|v| translated_default(c, v, d))
    };
    match (given(model), given(live)) {
        (None, None) => false,
        // Older models have the sequence's default of a numbered column.
        (Some(m), None) => {
            live.identity.is_none() || !m.to_ascii_lowercase().starts_with("nextval(")
        }
        // Older models did not take over what the database numbers itself.
        (None, Some(l)) => {
            model.native.is_some() || !l.to_ascii_lowercase().starts_with("nextval(")
        }
        (Some(m), Some(l)) => {
            let (a, b) = (canonical_default(&m, d), canonical_default(&l, d));
            // Engines echo numeric defaults in their own form (0 → 0.00).
            match (a.parse::<f64>(), b.parse::<f64>()) {
                // NaN is no number and equals nothing.
                (Ok(x), Ok(y)) => x != y && a != b,
                _ => a != b,
            }
        }
    }
}

/// Whether the types differ in `d`. A portable type also equals what its
/// name means in `d` itself: older imports kept `json` and `timestamp` as
/// the database said them, not as this crate writes them.
fn types_differ(model: &Column, live: &Column, d: Dialect) -> bool {
    let read = live.native.is_some();
    let live = types::render_column(live, d).sql;
    !types::same_type(&types::render_column(model, d).sql, &live, d)
        && !(model.native.is_none() && read && types::same_type(&model.data_type, &live, d))
}

fn effective(d: Dialect, action: RefAction) -> RefAction {
    match action {
        RefAction::Restrict if d.profile().restrict_is_no_action => RefAction::NoAction,
        a => a,
    }
}

// ---- the plan --------------------------------------------------------------------------

/// A foreign key by names, which both sides have in common: the live child
/// table's id, the live parent's and the pairs of live columns, sorted.
type Signature = (String, String, Vec<(String, String)>);

/// What differs about one column.
struct Change<'a> {
    c: &'a Column,
    l: &'a Column,
    kind: bool,
    null: bool,
    default: bool,
    collation: bool,
    on_update: bool,
    comment: bool,
}

impl Change<'_> {
    fn any(&self) -> bool {
        self.kind || self.null || self.default || self.collation || self.on_update || self.comment
    }

    /// The differences in words.
    fn words(&self) -> String {
        let mut parts = Vec::new();
        if self.kind {
            parts.push(format!(
                "type ({} → {})",
                self.l.data_type, self.c.data_type
            ));
        }
        for (differs, name) in [
            (self.null, "nullability"),
            (self.default, "default"),
            (self.collation, "collation"),
            (self.on_update, "ON UPDATE"),
            (self.comment, "comment"),
        ] {
            if differs {
                parts.push(name.into());
            }
        }
        parts.join(", ")
    }
}

struct Differ<'a> {
    d: Dialect,
    model: &'a DataModel,
    live: &'a DataModel,
    facts: &'a Facts,
    names: Names,
    /// Live tables by the ids of the model's.
    live_of: HashMap<&'a str, &'a Entity>,
    /// Live tables that the model has.
    matched: HashSet<&'a str>,
    /// Model tables that may exist and were not read, with the reason.
    unread: HashMap<&'a str, &'a str>,
    unreadable: &'a [(TableRef, String)],
    /// Live foreign keys.
    live_keys: HashMap<Signature, &'a Relationship>,
    manual: Vec<String>,
    alters: Vec<MigrationStep>,
    fk_drops: Vec<MigrationStep>,
    fk_adds: Vec<MigrationStep>,
}

impl<'a> Differ<'a> {
    fn new(
        model: &'a DataModel,
        live: &'a DataModel,
        facts: &'a Facts,
        unreadable: &'a [(TableRef, String)],
    ) -> Result<Self, Vec<Issue>> {
        let mut errors = validate(model);
        errors.retain(|i| i.severity == Severity::Error);
        if !errors.is_empty() {
            return Err(errors);
        }
        let index = TableIndex::new(live);
        let mut live_of = HashMap::new();
        let mut unread = HashMap::new();
        for e in &model.entities {
            if let Some(i) = index.find_like(e) {
                live_of.insert(e.id.as_str(), &live.entities[i]);
                continue;
            }
            let schema = e.schema.as_deref().unwrap_or_default();
            let same = |t: &TableRef| {
                t.name.eq_ignore_ascii_case(&e.name)
                    && (!model.dialect.profile().schemas
                        || t.schema
                            .as_deref()
                            .unwrap_or_default()
                            .eq_ignore_ascii_case(schema))
            };
            if let Some((_, why)) = unreadable.iter().find(|(t, _)| same(t)) {
                unread.insert(e.id.as_str(), why.as_str());
            }
        }
        let live_keys = fk_relationships(live)
            .map(|r| {
                let mut pairs: Vec<(String, String)> = r
                    .columns
                    .iter()
                    .map(|p| (p.parent.clone(), p.child.clone()))
                    .collect();
                pairs.sort();
                ((r.child.clone(), r.parent.clone(), pairs), r)
            })
            .collect();
        Ok(Self {
            d: model.dialect,
            model,
            live,
            facts,
            names: Names::new(model, Some(live)),
            matched: live_of.values().map(|e: &&Entity| e.id.as_str()).collect(),
            live_of,
            unread,
            unreadable,
            live_keys,
            manual: Vec::new(),
            alters: Vec::new(),
            fk_drops: Vec::new(),
            fk_adds: Vec::new(),
        })
    }

    fn alterable_keys(&self) -> bool {
        self.d.profile().foreign_keys == ForeignKeys::Alterable
    }

    /// The live foreign key that is relationship `r` of the model.
    fn live_key(&self, r: &Relationship) -> Option<&'a Relationship> {
        let child = self.live_of.get(r.child.as_str())?;
        let parent = self.live_of.get(r.parent.as_str())?;
        let (mc, mp) = (self.model.entity(&r.child)?, self.model.entity(&r.parent)?);
        let mut pairs = Vec::new();
        for p in &r.columns {
            let c = child.column_by_name(&mc.column(&p.child)?.name)?;
            let p = parent.column_by_name(&mp.column(&p.parent)?.name)?;
            pairs.push((p.id.clone(), c.id.clone()));
        }
        pairs.sort();
        let key = (child.id.clone(), parent.id.clone(), pairs);
        self.live_keys.get(&key).copied()
    }

    fn plan(mut self, opts: DiffOptions) -> MigrationPlan {
        let creates = self.new_tables();
        let blocked = self.columns();
        let kept = self.foreign_keys(&blocked);
        self.removed_foreign_keys(&kept);
        let drops = self.extra_tables(opts);
        // Order: old keys go first so columns can change, new tables come
        // after the columns they may refer to, and new keys after their
        // tables.
        let steps = [self.fk_drops, self.alters, creates, self.fk_adds, drops];
        MigrationPlan {
            steps: steps.into_iter().flatten().collect(),
            manual: self.manual,
            untested: false,
        }
    }

    /// Tables the model adds, parents first.
    fn new_tables(&mut self) -> Vec<MigrationStep> {
        let (d, model) = (self.d, self.model);
        let mut steps = Vec::new();
        let mut created: HashSet<&str> = HashSet::new();
        for e in creation_order(model) {
            if self.live_of.contains_key(e.id.as_str()) {
                continue;
            }
            if let Some(why) = self.unread.get(e.id.as_str()) {
                self.manual.push(format!(
                    "table {} was not read ({why}), so it is neither created nor compared",
                    e.qualified_name()
                ));
                continue;
            }
            let mut inline = Vec::new();
            for r in fk_relationships(model).filter(|r| r.child == e.id) {
                let Some(clause) = fk_clause(model, r, &self.names) else {
                    continue;
                };
                let parent = r.parent.as_str();
                let there = self.live_of.contains_key(parent)
                    || created.contains(parent)
                    || (parent == e.id && !refers_to_own_index(model, r));
                if self.unread.contains_key(parent) {
                    self.not_read_parent(&clause, &e.name);
                } else if d != Dialect::Sqlite && self.lacks_key(r) {
                    self.not_a_key(&clause, r);
                } else if there || !self.alterable_keys() {
                    inline.push(clause);
                } else {
                    self.fk_adds.push(add_key(d, e, &clause));
                }
            }
            steps.push(MigrationStep::new(
                create_table(model, e, &self.names, inline).trim().into(),
                format!("Create table {}", e.name),
            ));
            for n in 0..e.indexes.len() {
                if let Some(sql) = create_index(d, e, &self.names, n) {
                    let name = self.names.index(&e.id, n);
                    let summary = format!("Create index {name} of {}", e.name);
                    steps.push(MigrationStep::new(sql, summary));
                }
            }
            for sql in comments(d, e) {
                steps.push(MigrationStep::new(sql, format!("Describe {}", e.name)));
            }
            created.insert(e.id.as_str());
        }
        steps
    }

    fn not_read_parent(&mut self, clause: &str, child: &str) {
        self.manual.push(format!(
            "foreign key {clause} on {child}: its parent table was not read, so the key is not added"
        ));
    }

    /// Whether the parent of `r` is a live table without the key that `r`
    /// refers to: the plan adds no keys, so the database would refuse `r`.
    fn lacks_key(&self, r: &Relationship) -> bool {
        let (Some(live), Some(parent)) = (
            self.live_of.get(r.parent.as_str()),
            self.model.entity(&r.parent),
        ) else {
            return false;
        };
        let ids = r.columns.iter().map(|p| {
            let c = parent.column(&p.parent)?;
            live.column_by_name(&c.name).map(|c| c.id.as_str())
        });
        ids.collect::<Option<Vec<&str>>>().is_none_or(|mut ids| {
            ids.sort_unstable();
            !live.key_sets().contains(&ids)
        })
    }

    fn not_a_key(&mut self, clause: &str, r: &Relationship) {
        let name = |id: &str| self.model.entity(id).map_or("", |e| e.name.as_str());
        let (parent, child) = (name(&r.parent), name(&r.child));
        let line = format!(
            "foreign key {clause} on {child}: what it refers to is not a key of {parent} in the database; add that key by hand first"
        );
        self.manual.push(line);
    }

    /// Changes to the tables both sides have. Returns the columns (their
    /// model ids) whose type stays different.
    fn columns(&mut self) -> HashSet<&'a str> {
        let model = self.model;
        let mut changes: HashMap<&str, Change<'a>> = HashMap::new();
        let mut blocked: HashMap<&'a str, String> = HashMap::new();
        for e in &model.entities {
            let Some(&l) = self.live_of.get(e.id.as_str()) else {
                continue;
            };
            for c in &e.columns {
                let Some(lc) = l.column_by_name(&c.name) else {
                    continue;
                };
                let change = self.compare(c, lc);
                if change.any()
                    && let Some(why) = self.cannot_change(l, &change)
                {
                    blocked.insert(&c.id, why);
                }
                changes.insert(&c.id, change);
            }
        }
        let rebuilt = self.keys_in_the_way(&changes, &mut blocked);
        for (r, live) in rebuilt {
            self.replace_key(r, live, r.on_delete, r.on_update);
        }
        for e in &model.entities {
            if let Some(&l) = self.live_of.get(e.id.as_str()) {
                self.table(e, l, &changes, &blocked);
            }
        }
        blocked
            .into_keys()
            .filter(|id| changes.get(id).is_some_and(|c| c.kind))
            .collect()
    }

    fn compare(&self, c: &'a Column, l: &'a Column) -> Change<'a> {
        let d = self.d;
        let same_name = |a: &Option<String>, b: &Option<String>| {
            let plain = |s: &Option<String>| normal(s.as_deref().unwrap_or_default(), &['(', ')']);
            plain(a) == plain(b)
        };
        let calculated = c.expression.is_some() || l.expression.is_some();
        // What the model leaves open stays as it is.
        let collation =
            crate::ddl::collation(c, d).is_some() && !same_name(&c.collation, &l.collation);
        Change {
            c,
            l,
            kind: types_differ(c, l, d),
            null: c.nullable != l.nullable && !c.primary_key && !l.primary_key && !calculated,
            default: !calculated && defaults_differ(c, l, d),
            collation,
            on_update: d == Dialect::Mysql
                && c.on_update.is_some()
                && c.on_update.as_deref().map(|x| canonical_default(x, d))
                    != l.on_update.as_deref().map(|x| canonical_default(x, d)),
            comment: d.profile().comments != crate::dialect::CommentStyle::None
                && !c.description.is_empty()
                && kept_comment(d, &c.description, MAX_COLUMN_COMMENT) != l.description,
        }
    }

    /// Why a column of live table `l` cannot be changed in place.
    fn cannot_change(&self, l: &Entity, change: &Change<'_>) -> Option<String> {
        let lc = change.l;
        let in_check = || {
            let name = lc.name.to_lowercase();
            l.checks.iter().any(|k| mentions(&k.expression, &name))
        };
        // A comment is a statement of its own there.
        let only_comment = Change {
            comment: false,
            ..*change
        };
        match self.d {
            Dialect::Sqlite => {
                Some("SQLite cannot alter a column without rebuilding the table".into())
            }
            _ if self.facts.fixed.contains_key(&lc.id)
                && (self.d == Dialect::Mysql || only_comment.any()) =>
            {
                let why = self.facts.fixed.get(&lc.id);
                why.map(|why| format!("{why}, which a change would undo"))
            }
            _ if lc.expression.is_some() && only_comment.any() => {
                Some("the column is calculated; change it by hand".into())
            }
            Dialect::Postgres
                if (change.kind || change.collation)
                    && l.columns
                        .iter()
                        .filter_map(|c| c.expression.as_deref())
                        .any(|x| mentions(x, &lc.name.to_lowercase())) =>
            {
                Some("a calculated column reads it; change it by hand".into())
            }
            Dialect::Postgres => None,
            Dialect::Mysql => {
                let retyped = change.kind || change.collation;
                if let Some(other) = self.held_by(lc).filter(|_| retyped) {
                    Some(format!(
                        "a foreign key of {other}, which is not in the model, refers to it"
                    ))
                } else if change.collation && self.in_foreign_key(lc) {
                    Some(
                        "a foreign key needs the same collation on both sides; change both by hand"
                            .into(),
                    )
                } else if lc.expression.is_some() {
                    Some("the column is calculated; change it by hand".into())
                } else if matches!(Kind::of_column(lc), Kind::Spatial(_)) {
                    Some("a change would undo its coordinate system".into())
                } else if l
                    .checks
                    .iter()
                    .any(|k| k.name.eq_ignore_ascii_case(&lc.name))
                {
                    Some("a change would undo the check that belongs to the column".into())
                } else {
                    None
                }
            }
            Dialect::Duckdb if !(change.kind || change.null) => None,
            Dialect::Duckdb if self.facts.indexed.contains(&l.id) => Some(format!(
                "DuckDB cannot alter {} while it has an index; drop the index first",
                l.name
            )),
            Dialect::Duckdb if change.kind && (self.in_key(l, lc) || in_check()) => Some(
                "DuckDB cannot change the type of a column in a key, a foreign key or a check"
                    .into(),
            ),
            Dialect::Duckdb => None,
        }
    }

    /// A live table that the model does not have and that refers to the live
    /// column `c`.
    fn held_by(&self, c: &Column) -> Option<&str> {
        let from_extra = || {
            let refers = |r: &&Relationship| {
                !self.matched.contains(r.child.as_str())
                    && r.columns.iter().any(|p| p.parent == c.id)
            };
            let r = self.live.relationships.iter().find(refers)?;
            self.live.entity(&r.child).map(|e| e.name.as_str())
        };
        self.facts
            .held
            .get(&c.id)
            .map(String::as_str)
            .or_else(from_extra)
    }

    /// Whether a live foreign key has the live column `c` on either side.
    fn in_foreign_key(&self, c: &Column) -> bool {
        let mut pairs = self.live.relationships.iter().flat_map(|r| &r.columns);
        pairs.any(|p| p.parent == c.id || p.child == c.id)
    }

    /// Whether `c` is part of a key or foreign key of live table `l`.
    fn in_key(&self, l: &Entity, c: &Column) -> bool {
        c.primary_key
            || c.unique
            || l.uniques.iter().any(|u| u.columns.contains(&c.id))
            || self
                .live
                .relationships
                .iter()
                .any(|r| r.child == l.id && r.columns.iter().any(|p| p.child == c.id))
    }

    /// Foreign keys that must go while the types of their columns change,
    /// and come back after. Both sides of a key change together or not at
    /// all: what cannot is added to `blocked`.
    fn keys_in_the_way(
        &self,
        changes: &HashMap<&str, Change<'a>>,
        blocked: &mut HashMap<&'a str, String>,
    ) -> Vec<(&'a Relationship, &'a Relationship)> {
        if !self.alterable_keys() {
            return Vec::new();
        }
        let d = self.d;
        // PostgreSQL checks a key again by itself while the types compare.
        let matters = |id: &str| {
            changes.get(id).is_some_and(|c| {
                c.kind
                    && (d == Dialect::Mysql
                        || types::family(&types::render_column(c.c, d).sql)
                            != types::family(&types::render_column(c.l, d).sql))
            })
        };
        let affected: Vec<_> = fk_relationships(self.model)
            .filter(|r| {
                r.columns
                    .iter()
                    .any(|p| matters(&p.parent) || matters(&p.child))
            })
            .filter_map(|r| Some((r, self.live_key(r)?)))
            .collect();
        loop {
            let before = blocked.len();
            for (r, _) in &affected {
                let equal = r.columns.iter().all(|p| {
                    let sql = |id: &str| changes.get(id).map(|c| types::render_column(c.c, d).sql);
                    match (sql(&p.parent), sql(&p.child)) {
                        (Some(a), Some(b)) => types::same_type(&a, &b, d),
                        _ => false,
                    }
                });
                let ids = || r.columns.iter().flat_map(|p| [&p.parent, &p.child]);
                if equal && !ids().any(|id| blocked.contains_key(id.as_str())) {
                    continue;
                }
                for id in ids().filter(|id| changes.get(id.as_str()).is_some_and(|c| c.kind)) {
                    blocked.entry(id).or_insert_with(|| {
                        "a foreign key needs the same type on both sides; change both by hand"
                            .into()
                    });
                }
            }
            if blocked.len() == before {
                break;
            }
        }
        affected
            .into_iter()
            .filter(|(r, _)| {
                !r.columns.iter().any(|p| {
                    blocked.contains_key(p.parent.as_str())
                        || blocked.contains_key(p.child.as_str())
                })
            })
            .collect()
    }

    /// Drop a live foreign key and add it again as the model has it.
    fn replace_key(
        &mut self,
        r: &Relationship,
        live: &Relationship,
        on_delete: RefAction,
        on_update: RefAction,
    ) {
        let (Some(child), Some(e)) = (self.live.entity(&live.child), self.model.entity(&r.child))
        else {
            return;
        };
        self.fk_drops.push(drop_key(self.d, child, live));
        let r = Relationship {
            on_delete,
            on_update,
            ..r.clone()
        };
        if let Some(clause) = fk_clause(self.model, &r, &self.names) {
            self.fk_adds.push(add_key(self.d, e, &clause));
        }
    }

    fn table(
        &mut self,
        e: &'a Entity,
        l: &'a Entity,
        changes: &HashMap<&str, Change<'a>>,
        blocked: &HashMap<&'a str, String>,
    ) {
        let d = self.d;
        // The live table's own spelling.
        let t = table_name(d, l);
        let first = self.alters.len();
        for c in &e.columns {
            match changes.get(c.id.as_str()) {
                None => self.add_column(e, l, &t, c),
                Some(change) => match blocked.get(c.id.as_str()) {
                    Some(why) => self.manual.push(format!(
                        "{}.{}: {} differ; {why}",
                        e.name,
                        c.name,
                        change.words()
                    )),
                    None => self.alter_column(e, &t, change),
                },
            }
        }
        // Calculated columns first: they may read another one that goes.
        let (calculated, plain): (Vec<&Column>, Vec<&Column>) =
            l.columns.iter().partition(|c| c.expression.is_some());
        for lc in calculated.into_iter().chain(plain) {
            if e.column_by_name(&lc.name).is_none() {
                match self.cannot_drop(e, l, lc) {
                    Some(why) => self.manual.push(format!("{}.{} {why}", e.name, lc.name)),
                    None => self.alters.push(MigrationStep {
                        sql: format!("ALTER TABLE {t} DROP COLUMN {};", quote(d, &lc.name)),
                        summary: format!(
                            "Drop column {}.{} (a renamed column also shows as drop and add)",
                            e.name, lc.name
                        ),
                        destructive: true,
                    }),
                }
            }
        }
        if !e.description.is_empty()
            && kept_comment(d, &e.description, MAX_TABLE_COMMENT) != l.description
        {
            let comment = match d {
                Dialect::Mysql => Some(format!(
                    "ALTER TABLE {t} COMMENT = {};",
                    crate::ddl::table_comment(e)
                )),
                _ => comment_on(d, &named(l, e), None),
            };
            if let Some(sql) = comment {
                self.alters
                    .push(MigrationStep::new(sql, format!("Describe {}", e.name)));
            }
        }
        // DuckDB refuses ALTER TABLE on a table that other tables' foreign
        // keys depend on, so those changes cannot be applied in place.
        if d == Dialect::Duckdb
            && self.alters.len() > first
            && fk_relationships(self.live).any(|r| r.parent == l.id && r.child != l.id)
        {
            for step in self.alters.split_off(first) {
                self.manual.push(format!(
                    "{} (DuckDB cannot alter {} while other tables' foreign keys refer to it)",
                    step.summary, e.name
                ));
            }
        }
        let key = |e: &Entity| -> Vec<String> {
            let key = e.primary_key();
            key.iter().map(|c| c.name.to_lowercase()).collect()
        };
        if key(e) != key(l) {
            self.manual.push(format!(
                "the primary key of {} differs; changing primary keys is not automated",
                e.name
            ));
        }
        self.compare_keys(e, l);
        self.compare_kept(e, changes);
    }

    fn add_column(&mut self, e: &Entity, l: &Entity, t: &str, c: &Column) {
        let d = self.d;
        let default = c.default_value.as_deref().map(str::trim);
        let required = !c.nullable;
        let why = if c.expression.is_some() {
            Some("is a calculated column; add it by rebuilding the table")
        } else if required && default.is_none_or(|v| v.eq_ignore_ascii_case("null")) {
            Some(
                "is NOT NULL without a default, so it cannot be added to a table that may hold rows; give it a default first",
            )
        } else if c.primary_key || c.unique || c.identity.is_some() {
            Some("is a key column; adding key columns to an existing table is not automated")
        } else if d == Dialect::Sqlite && default.is_some_and(|v| !crate::ddl::is_constant(v)) {
            Some("has a default that is not a constant, which SQLite cannot add; rebuild the table")
        } else if d == Dialect::Duckdb && required && self.facts.indexed.contains(&l.id) {
            Some("is NOT NULL, which DuckDB cannot add while the table has an index")
        } else {
            None
        };
        if let Some(why) = why {
            self.manual.push(format!("{}.{} {why}", e.name, c.name));
            return;
        }
        // DuckDB takes no constraints here.
        let later = d == Dialect::Duckdb && required;
        let line = column_line(
            &Column {
                nullable: c.nullable || later,
                ..c.clone()
            },
            d,
        );
        self.alters.push(MigrationStep::new(
            format!("ALTER TABLE {t} ADD COLUMN {line};"),
            format!("Add column {}.{}", e.name, c.name),
        ));
        if later {
            self.alters.push(MigrationStep::new(
                format!(
                    "ALTER TABLE {t} ALTER COLUMN {} SET NOT NULL;",
                    quote(d, &c.name)
                ),
                format!("Require values in {}.{}", e.name, c.name),
            ));
        }
        if let Some(sql) = comment_on(d, &named(l, e), Some(c)) {
            let summary = format!("Describe {}.{}", e.name, c.name);
            self.alters.push(MigrationStep::new(sql, summary));
        }
    }

    /// Why live column `c` cannot be dropped by a step.
    fn cannot_drop(&self, e: &Entity, l: &Entity, c: &Column) -> Option<&'static str> {
        let name = c.name.to_lowercase();
        let indexed = |c: &Column| l.indexes.iter().any(|i| i.columns.contains(&c.id));
        let used = || {
            l.checks.iter().any(|k| mentions(&k.expression, &name))
                || l.columns
                    .iter()
                    .filter_map(|c| c.expression.as_deref())
                    .any(|x| mentions(x, &name))
        };
        if c.primary_key && self.d != Dialect::Sqlite {
            return Some("is in the primary key; changing primary keys is not automated");
        }
        match self.d {
            Dialect::Sqlite if self.in_key(l, c) || indexed(c) || used() => {
                Some("is a key column on SQLite, which cannot drop it without a table rebuild")
            }
            Dialect::Duckdb if self.facts.indexed.contains(&l.id) => {
                Some("cannot be dropped on DuckDB while the table has an index")
            }
            // Its key indexes know columns by position.
            Dialect::Duckdb
                if used()
                    || l.columns
                        .iter()
                        .skip_while(|other| other.id != c.id)
                        .any(|other| self.in_key(l, other)) =>
            {
                Some(
                    "cannot be dropped on DuckDB: a key, a foreign key or a check uses it or a column after it",
                )
            }
            Dialect::Mysql if self.held_by(c).is_some() => Some(
                "cannot be dropped: a foreign key of a table that is not in the model refers to it",
            ),
            // PostgreSQL drops a check with its column, and so does MariaDB
            // the one that is part of the column.
            Dialect::Mysql
                if l.checks.iter().any(|k| {
                    !k.name.eq_ignore_ascii_case(&c.name) && mentions(&k.expression, &name)
                }) =>
            {
                Some("cannot be dropped while a check uses it")
            }
            Dialect::Postgres | Dialect::Mysql
                if l.columns.iter().any(|other| {
                    e.column_by_name(&other.name).is_some()
                        && other
                            .expression
                            .as_deref()
                            .is_some_and(|x| mentions(x, &name))
                }) =>
            {
                Some("cannot be dropped while a calculated column reads it")
            }
            Dialect::Sqlite | Dialect::Duckdb | Dialect::Postgres | Dialect::Mysql => None,
        }
    }

    fn alter_column(&mut self, e: &Entity, t: &str, change: &Change<'_>) {
        if !change.any() {
            return;
        }
        let d = self.d;
        let (c, l) = (change.c, change.l);
        let col = quote(d, &c.name);
        let what = |s: &str| format!("{s} of {}.{}", e.name, c.name);
        let sql_type = types::render_column(c, d).sql;
        let default = c.default_value.as_deref();
        let default = default.map(|v| translated_default(c, v, d));
        let loses = change.kind && types::narrows(&types::render_column(l, d).sql, &sql_type, d);
        let same_family =
            types::family(&sql_type) == types::family(&types::render_column(l, d).sql);
        if d == Dialect::Mysql {
            // What it leaves out is lost, so the column is stated in full.
            let text = Kind::of(&sql_type, Some(d)).is_text();
            let whole = Column {
                name: l.name.clone(),
                data_type: sql_type,
                native: Some(d),
                default_value: default,
                collation: match crate::ddl::collation(c, d) {
                    Some(name) => Some(name.to_string()),
                    None => l.collation.clone().filter(|_| text),
                },
                on_update: c.on_update.clone().or(l.on_update.clone()),
                identity: c.identity.clone().or(l.identity.clone()),
                description: if c.description.is_empty() {
                    l.description.clone()
                } else {
                    c.description.clone()
                },
                ..c.clone()
            };
            // Without strict mode, NULL becomes 0 or an empty text.
            let fills = change.null && !c.nullable;
            self.alters.push(MigrationStep {
                sql: format!("ALTER TABLE {t} MODIFY COLUMN {};", column_line(&whole, d)),
                summary: format!("Change {}.{}: {}", e.name, c.name, change.words()),
                destructive: loses || fills,
            });
            return;
        }
        // A default of another kind of value stands in the way of the type.
        let default_first =
            d == Dialect::Postgres && change.kind && !same_family && l.default_value.is_some();
        if change.kind || change.collation {
            let collation = crate::ddl::collation(c, d).or(l.collation.as_deref());
            let collate = collation
                .filter(|_| Kind::of(&sql_type, Some(d)).is_text())
                .map(|name| format!(" COLLATE {name}"))
                .unwrap_or_default();
            let alter = format!("ALTER COLUMN {col} TYPE {sql_type}{collate}");
            let sql = match d {
                Dialect::Postgres if default_first => {
                    let set = default
                        .as_deref()
                        .map(|v| format!(", ALTER COLUMN {col} SET DEFAULT {v}"));
                    format!(
                        "ALTER TABLE {t} ALTER COLUMN {col} DROP DEFAULT, {alter} USING {col}::{sql_type}{};",
                        set.unwrap_or_default()
                    )
                }
                Dialect::Postgres => format!("ALTER TABLE {t} {alter} USING {col}::{sql_type};"),
                _ => format!("ALTER TABLE {t} {alter};"),
            };
            self.alters.push(MigrationStep {
                sql,
                summary: if change.kind {
                    format!(
                        "Change {} ({} → {})",
                        what("the type"),
                        l.data_type,
                        c.data_type
                    )
                } else {
                    format!("Change {}", what("the collation"))
                },
                destructive: loses,
            });
        }
        if change.default && !default_first {
            let sql = match &default {
                Some(v) => format!("ALTER TABLE {t} ALTER COLUMN {col} SET DEFAULT {v};"),
                None => format!("ALTER TABLE {t} ALTER COLUMN {col} DROP DEFAULT;"),
            };
            let summary = format!("Change {}", what("the default"));
            self.alters.push(MigrationStep::new(sql, summary));
        }
        if change.null {
            self.alters.push(MigrationStep::new(
                format!(
                    "ALTER TABLE {t} ALTER COLUMN {col} {} NOT NULL;",
                    if c.nullable { "DROP" } else { "SET" }
                ),
                if c.nullable {
                    format!("Allow NULL in {}.{}", e.name, c.name)
                } else {
                    format!(
                        "Require values in {}.{} (fails if rows hold NULL)",
                        e.name, c.name
                    )
                },
            ));
        }
        if change.comment
            && let Some(live) = self.live_of.get(e.id.as_str())
            && let Some(sql) = comment_on(d, &named(live, e), Some(c))
        {
            let summary = format!("Describe {}.{}", e.name, c.name);
            self.alters.push(MigrationStep::new(sql, summary));
        }
    }

    /// Unique keys, indexes and checks are compared and not changed.
    fn compare_keys(&mut self, e: &Entity, l: &Entity) {
        // Older models did not know what the database has beyond columns.
        let complete = e.columns.iter().any(|c| c.native.is_some())
            || !(e.uniques.is_empty() && e.indexes.is_empty() && e.checks.is_empty());
        let names = |e: &Entity, ids: &[&str]| -> Vec<String> {
            let columns = ids.iter().filter_map(|id| e.column(id));
            columns.map(|c| c.name.to_lowercase()).collect()
        };
        let sorted = |e: &Entity, ids: &[&str]| {
            let mut names = names(e, ids);
            names.sort();
            names
        };
        let sets = |e: &Entity| -> Vec<Vec<String>> {
            let mut sets: Vec<Vec<String>> = e.key_sets().iter().map(|s| sorted(e, s)).collect();
            let key: Vec<&str> = e.primary_key().iter().map(|c| c.id.as_str()).collect();
            let key = sorted(e, &key);
            sets.retain(|s| *s != key);
            sets
        };
        let mut wanted = sets(e);
        let primary: Vec<&str> = e.primary_key().iter().map(|c| c.id.as_str()).collect();
        let primary = sorted(e, &primary);
        for r in fk_relationships(self.model)
            .filter(|r| r.child == e.id && r.cardinality == Cardinality::OneToOne)
        {
            let ids: Vec<&str> = r.columns.iter().map(|p| p.child.as_str()).collect();
            let set = sorted(e, &ids);
            if set != primary && !wanted.contains(&set) {
                wanted.push(set);
            }
        }
        let there = sets(l);
        let indexes = |e: &Entity| -> Vec<Vec<String>> {
            let plain = e.indexes.iter().filter(|i| !i.unique);
            plain
                .map(|i| {
                    let ids: Vec<&str> = i.columns.iter().map(String::as_str).collect();
                    names(e, &ids)
                })
                .collect()
        };
        for (what, model, live) in [
            ("unique key", wanted, there),
            ("index", indexes(e), indexes(l)),
        ] {
            for set in model.iter().filter(|s| !live.contains(s)) {
                self.manual.push(format!(
                    "the {what} ({}) of {} is not in the database; add it by hand",
                    set.join(", "),
                    e.name
                ));
            }
            for set in live.iter().filter(|s| complete && !model.contains(s)) {
                self.manual.push(format!(
                    "the {what} ({}) of {} is not in the model and is left as it is",
                    set.join(", "),
                    e.name
                ));
            }
        }
        let same = |a: &crate::model::ModelCheck, b: &crate::model::ModelCheck| {
            (!a.name.is_empty() && a.name.eq_ignore_ascii_case(&b.name))
                || canonical_expression(&a.expression) == canonical_expression(&b.expression)
        };
        for k in &e.checks {
            if !l.checks.iter().any(|x| same(k, x)) {
                self.manual.push(format!(
                    "the check ({}) of {} is not in the database; add it by hand",
                    k.expression, e.name
                ));
            }
        }
        for k in l.checks.iter().filter(|_| complete) {
            if !e.checks.iter().any(|x| same(k, x)) {
                self.manual.push(format!(
                    "the check {} ({}) of {} is not in the model and is left as it is",
                    k.name, k.expression, e.name
                ));
            }
        }
    }

    /// Properties of columns that no step changes.
    fn compare_kept(&mut self, e: &Entity, changes: &HashMap<&str, Change<'a>>) {
        for c in &e.columns {
            let Some(change) = changes.get(c.id.as_str()) else {
                continue;
            };
            let l = change.l;
            let calculated = |c: &Column| c.expression.as_deref().map(canonical_expression);
            if calculated(c) != calculated(l) {
                self.manual.push(format!(
                    "{}.{} is calculated differently in the model and in the database; change it by hand",
                    e.name, c.name
                ));
            }
            // An older model does not know these.
            let known = c.native == Some(self.d);
            if (known || c.identity.is_some())
                && c.identity.is_some() != l.identity.is_some()
                && self.d.profile().identity != crate::dialect::IdentityStyle::None
            {
                let place = |has| if has { "model" } else { "database" };
                self.manual.push(format!(
                    "{}.{} is numbered automatically only in the {}; change it by hand",
                    e.name,
                    c.name,
                    place(c.identity.is_some())
                ));
            }
            for (name, mine, theirs) in [
                ("collation", &c.collation, &l.collation),
                ("ON UPDATE", &c.on_update, &l.on_update),
            ] {
                if let (true, None, Some(value)) = (known, mine, theirs) {
                    self.manual.push(format!(
                        "{}.{} has {name} {value} only in the database, where it stays",
                        e.name, c.name
                    ));
                }
            }
        }
    }

    /// Foreign keys of tables that both sides have. Returns the live ones
    /// that the model has too.
    fn foreign_keys(&mut self, blocked: &HashSet<&str>) -> HashSet<&'a str> {
        let (d, model) = (self.d, self.model);
        let mut kept = HashSet::new();
        for r in fk_relationships(model) {
            let Some(child) = model.entity(&r.child) else {
                continue;
            };
            if !self.live_of.contains_key(r.child.as_str()) {
                continue;
            }
            if let Some(live) = self.live_key(r) {
                kept.insert(live.id.as_str());
                self.compare_actions(r, live, child);
                continue;
            }
            let Some(clause) = fk_clause(model, r, &self.names) else {
                continue;
            };
            if self.unread.contains_key(r.parent.as_str()) {
                self.not_read_parent(&clause, &child.name);
            } else if self.alterable_keys() && self.lacks_key(r) {
                self.not_a_key(&clause, r);
            } else if !self.alterable_keys() {
                self.manual.push(format!(
                    "foreign key {clause} on {}: {} cannot add foreign keys to an existing table",
                    child.name,
                    d.token()
                ));
            } else if r
                .columns
                .iter()
                .any(|p| blocked.contains(p.parent.as_str()) || blocked.contains(p.child.as_str()))
            {
                self.manual.push(format!(
                    "foreign key {clause} on {}: the type of one of its columns must be changed by hand first",
                    child.name
                ));
            } else {
                self.fk_adds.push(add_key(d, child, &clause));
            }
        }
        kept
    }

    /// `ON DELETE` and `ON UPDATE` of a foreign key both sides have.
    fn compare_actions(&mut self, r: &Relationship, live: &Relationship, child: &Entity) {
        let d = self.d;
        // Older models did not read ON UPDATE, nor MySQL's ON DELETE.
        let unsure = |action: RefAction, read_before: bool| {
            r.origin == Origin::Manual && action == RefAction::NoAction && !read_before
        };
        let (mut on_delete, mut on_update) = (r.on_delete, r.on_update);
        let mut changed = false;
        for (action, live, clause, read_before) in [
            (
                &mut on_delete,
                live.on_delete,
                "DELETE",
                d != Dialect::Mysql,
            ),
            (&mut on_update, live.on_update, "UPDATE", false),
        ] {
            if effective(d, *action) == effective(d, live) {
                continue;
            }
            if unsure(*action, read_before) {
                self.manual.push(format!(
                    "the foreign key {} of {} has ON {clause} {} only in the database, where it stays",
                    r.name,
                    child.name,
                    live.sql().unwrap_or(RefAction::NO_ACTION)
                ));
                *action = live;
            } else {
                changed = true;
            }
        }
        if !changed {
            return;
        }
        if !self.alterable_keys() || live.name.trim().is_empty() {
            self.manual.push(format!(
                "the foreign key from {} to {} does something else when rows of the parent change; {} cannot alter it without rebuilding the table",
                child.name,
                self.model.entity(&r.parent).map_or("", |p| p.name.as_str()),
                d.token()
            ));
            return;
        }
        // It may already be on its way out and back for a change of type.
        let drop = self.live.entity(&live.child).map(|l| drop_key(d, l, live));
        if let Some(n) = drop.and_then(|s| self.fk_drops.iter().position(|x| *x == s)) {
            self.fk_drops.remove(n);
            if let Some(clause) = fk_clause(self.model, r, &self.names) {
                let add = add_key(d, child, &clause);
                self.fk_adds.retain(|x| *x != add);
            }
        }
        self.replace_key(r, live, on_delete, on_update);
    }

    /// Live foreign keys the model does not have.
    fn removed_foreign_keys(&mut self, kept: &HashSet<&str>) {
        let d = self.d;
        let live = self.live;
        for r in fk_relationships(live).filter(|r| !kept.contains(r.id.as_str())) {
            // Only for tables the model keeps; dropped tables take their
            // keys along.
            if !self.matched.contains(r.child.as_str()) {
                continue;
            }
            let (Some(child), Some(parent)) = (live.entity(&r.child), live.entity(&r.parent))
            else {
                continue;
            };
            if self.alterable_keys() && !r.name.trim().is_empty() {
                self.fk_drops.push(drop_key(d, child, r));
            } else {
                self.manual.push(format!(
                    "the foreign key from {} to {} is not in the model; removing it is not automated on {}",
                    child.name,
                    parent.name,
                    d.token()
                ));
            }
        }
    }

    /// Live tables the model does not have.
    fn extra_tables(&mut self, opts: DiffOptions) -> Vec<MigrationStep> {
        let (d, live) = (self.d, self.live);
        let extra = |id: &str| !self.matched.contains(id);
        // Children first, so foreign keys do not block the drops.
        let order: Vec<&Entity> = creation_order(live);
        if !opts.drop_missing_tables {
            let left: Vec<String> = live
                .entities
                .iter()
                .filter(|l| extra(&l.id))
                .map(|l| l.name.clone())
                .collect();
            self.manual.extend(tables_left(&left));
            return Vec::new();
        }
        for (t, why) in self.unreadable {
            if !self
                .model
                .entities
                .iter()
                .any(|e| e.name.eq_ignore_ascii_case(&t.name))
            {
                self.manual.push(format!(
                    "table {t} was not read ({why}), so it is not dropped"
                ));
            }
        }
        let position: HashMap<&str, usize> = order
            .iter()
            .enumerate()
            .map(|(i, e)| (e.id.as_str(), i))
            .collect();
        let mut needed: HashSet<&str> = HashSet::new();
        for r in fk_relationships(live).filter(|r| extra(&r.parent) && r.parent != r.child) {
            if !self.alterable_keys() {
                if !extra(&r.child) {
                    needed.insert(&r.parent);
                }
            } else if extra(&r.child)
                && position.get(r.parent.as_str()) > position.get(r.child.as_str())
                && let Some(child) = live.entity(&r.child)
            {
                // A circle: no order is right.
                self.fk_drops.push(drop_key(d, child, r));
            }
        }
        let mut drops = Vec::new();
        for l in order.into_iter().rev().filter(|l| extra(&l.id)) {
            if needed.contains(l.id.as_str()) {
                self.manual.push(format!(
                    "table {} is not in the model, but a table that is refers to it, so it is not dropped",
                    l.name
                ));
                continue;
            }
            drops.push(MigrationStep {
                sql: format!("DROP TABLE {};", table_name(d, l)),
                summary: format!("Drop table {} (not in the model)", l.name),
                destructive: true,
            });
        }
        drops
    }
}

/// `e` under the name and schema of the live table.
fn named(live: &Entity, e: &Entity) -> Entity {
    Entity {
        name: live.name.clone(),
        schema: live.schema.clone(),
        description: e.description.clone(),
        ..Entity::new("", "")
    }
}

fn add_key(d: Dialect, child: &Entity, clause: &str) -> MigrationStep {
    MigrationStep::new(
        format!("ALTER TABLE {} ADD {clause};", table_name(d, child)),
        format!("Add foreign key from {}", child.name),
    )
}

fn drop_key(d: Dialect, child: &Entity, r: &Relationship) -> MigrationStep {
    let word = match d {
        Dialect::Mysql => "FOREIGN KEY",
        Dialect::Postgres | Dialect::Duckdb | Dialect::Sqlite => "CONSTRAINT",
    };
    let name = r.name.trim();
    MigrationStep::new(
        format!(
            "ALTER TABLE {} DROP {word} {};",
            table_name(d, child),
            quote(d, name)
        ),
        format!("Drop foreign key {name} from {}", child.name),
    )
}

/// Whether an expression uses the column `name` (in lower case). A text that
/// holds the name counts too: the answer only makes the plan more careful.
fn mentions(expression: &str, name: &str) -> bool {
    let lower = expression.to_lowercase();
    lower.match_indices(name).any(|(i, _)| {
        let part = |c: char| c.is_alphanumeric() || c == '_';
        !lower[..i].ends_with(part) && !lower[i + name.len()..].starts_with(part)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::*;
    use crate::tests_support::shop;

    fn sqls(p: &MigrationPlan) -> Vec<&str> {
        p.steps.iter().map(|s| s.sql.as_str()).collect()
    }

    #[test]
    fn identical_models_need_nothing() {
        let m = shop();
        let plan = diff(&m, &m, DiffOptions::default()).expect("valid");
        assert!(plan.is_empty(), "{plan:?}");
    }

    #[test]
    fn aliases_and_display_widths_are_not_changes() {
        let mut live = shop();
        live.dialect = Dialect::Mysql;
        let mut m = live.clone();
        live.entities[0].columns[0].data_type = "int(11)".into();
        m.entities[0].columns[0].data_type = "integer".into();
        live.entities[1].columns[2].data_type = "NUMERIC(10, 2)".into();
        live.entities[1].columns[2].default_value = Some("'0'".into());
        m.entities[1].columns[2].default_value = Some("0".into());
        let plan = diff(&m, &live, DiffOptions::default()).expect("valid");
        assert!(plan.steps.is_empty(), "{plan:?}");
        let default = |sql| canonical_default(sql, Dialect::Postgres);
        assert_eq!(default("('abc'::character varying)"), "abc");
        assert_eq!(default("'a'::\"Mood x\""), "a");
        assert_eq!(default("now()"), default("CURRENT_TIMESTAMP"));
        assert_ne!(default("'Abc'"), default("'abc'"), "HDS-159");
    }

    #[test]
    fn new_tables_and_columns_on_postgres() {
        let live = DataModel {
            dialect: Dialect::Postgres,
            ..shop()
        };
        let mut m = live.clone();
        m.entities[0]
            .columns
            .push(Column::new("c9", "email", "varchar(200)"));
        m.entities.push(Entity {
            columns: vec![
                Column {
                    primary_key: true,
                    nullable: false,
                    ..Column::new("p1", "id", "integer")
                },
                Column::new("p2", "order_id", "integer"),
            ],
            ..Entity::new("e3", "payments")
        });
        m.relationships.push(Relationship {
            columns: vec![ColumnPair {
                parent: "c3".into(),
                child: "p2".into(),
            }],
            on_delete: RefAction::Cascade,
            ..Relationship::new("r9", "e2", "e3")
        });
        let plan = diff(&m, &live, DiffOptions::default()).expect("valid");
        let s = sqls(&plan);
        assert!(s[1].starts_with("CREATE TABLE \"payments\""), "{s:?}");
        assert!(
            s[1].contains("REFERENCES \"orders\" (\"id\") ON DELETE CASCADE"),
            "{s:?}"
        );
        assert!(
            s.contains(&"ALTER TABLE \"customers\" ADD COLUMN \"email\" VARCHAR(200);"),
            "{s:?}"
        );
        assert!(!plan.has_destructive());
    }

    #[test]
    fn type_nullability_and_default_changes_per_dialect() {
        for d in [
            Dialect::Postgres,
            Dialect::Duckdb,
            Dialect::Mysql,
            Dialect::Sqlite,
        ] {
            let live = DataModel {
                dialect: d,
                ..shop()
            };
            let mut m = live.clone();
            // orders.total: decimal(10,2) → decimal(8,2), NOT NULL, default 0.
            let total = &mut m.entities[1].columns[2];
            total.data_type = "decimal(8,2)".into();
            total.nullable = false;
            total.default_value = Some("0".into());
            let plan = diff(&m, &live, DiffOptions::default()).expect("valid");
            match d {
                Dialect::Sqlite => {
                    assert!(plan.steps.is_empty(), "{plan:?}");
                    assert!(plan.manual[0].contains("rebuilding the table"), "{plan:?}");
                }
                Dialect::Mysql => {
                    assert_eq!(
                        sqls(&plan),
                        [
                            "ALTER TABLE `orders` MODIFY COLUMN `total` DECIMAL(8,2) NOT NULL DEFAULT 0;"
                        ]
                    );
                    assert!(plan.steps[0].destructive, "precision shrinks");
                    assert!(plan.steps[0].summary.contains("type"), "{plan:?}");
                }
                _ => {
                    let s = sqls(&plan);
                    assert_eq!(s.len(), 3, "{s:?}");
                    assert!(s[0].contains("ALTER COLUMN \"total\" TYPE"), "{s:?}");
                    assert!(s.iter().any(|x| x.ends_with("SET DEFAULT 0;")), "{s:?}");
                    assert!(s.iter().any(|x| x.ends_with("SET NOT NULL;")), "{s:?}");
                    assert!(plan.steps[0].destructive);
                }
            }
        }
    }

    /// The plan for changing orders.total from `from` to `to` on `d`.
    fn retype(d: Dialect, from: &str, to: &str) -> Result<MigrationPlan, Vec<Issue>> {
        let mut live = DataModel {
            dialect: d,
            ..shop()
        };
        live.entities[1].columns[2].data_type = from.into();
        let mut m = live.clone();
        m.entities[1].columns[2].data_type = to.into();
        diff(&m, &live, DiffOptions::default())
    }

    /// Security scan C88: changes within one family that can lose values
    /// are marked as able to lose data; widening changes are not.
    #[test]
    fn narrowing_within_a_family_may_lose_data() {
        for d in [Dialect::Postgres, Dialect::Duckdb, Dialect::Mysql] {
            for (from, to) in [
                ("bigint", "integer"),
                ("integer", "smallint"),
                ("timestamp", "date"),
                ("timestamptz", "timestamp"),
                ("timestamp", "time"),
                ("double", "real"),
                ("decimal(10,2)", "decimal(10,4)"),
                ("decimal(10,2)", "integer"),
                ("text", "char(1)"),
                ("text", "varchar(10)"),
                ("varchar(20)", "char(10)"),
                ("integer", "utinyint"),
            ] {
                if d == Dialect::Duckdb && types::family(from) == types::TypeFamily::Text {
                    // DuckDB's VARCHAR has no length: these are no change there.
                    assert!(retype(d, from, to).expect("valid").steps.is_empty());
                    continue;
                }
                let plan = retype(d, from, to).expect("valid");
                assert!(plan.has_destructive(), "{d:?} {from} -> {to}: {plan:?}");
            }
            for (from, to) in [
                ("integer", "bigint"),
                ("smallint", "integer"),
                ("date", "timestamp"),
                ("real", "double"),
                ("decimal(8,2)", "decimal(10,2)"),
                ("varchar(10)", "varchar(20)"),
                ("char(10)", "varchar(10)"),
            ] {
                let plan = retype(d, from, to).expect("valid");
                assert!(
                    !plan.is_empty() || d == Dialect::Duckdb,
                    "{d:?} {from} -> {to}: {plan:?}"
                );
                assert!(!plan.has_destructive(), "{d:?} {from} -> {to}: {plan:?}");
            }
        }
        // Dropping the precision: unlimited on PostgreSQL, DECIMAL(10,0) on
        // MySQL and DECIMAL(18,3) on DuckDB.
        let p = |d, from| retype(d, from, "decimal").expect("valid");
        assert!(!p(Dialect::Postgres, "decimal(10,2)").has_destructive());
        assert!(p(Dialect::Mysql, "decimal(10,2)").has_destructive());
        assert!(!p(Dialect::Duckdb, "decimal(10,2)").has_destructive());
        assert!(p(Dialect::Duckdb, "decimal(20,2)").has_destructive());
        // A length dropped: unlimited, except MySQL's VARCHAR(255).
        assert!(
            !retype(Dialect::Postgres, "varchar(1000)", "varchar")
                .expect("valid")
                .has_destructive()
        );
        assert!(
            retype(Dialect::Mysql, "varchar(1000)", "varchar")
                .expect("valid")
                .has_destructive()
        );
        assert!(
            !retype(Dialect::Postgres, "varchar(20)", "text")
                .expect("valid")
                .has_destructive()
        );
    }

    /// Security scan C103: a type cannot carry clauses such as DuckDB's
    /// `USING`, which would fill the column from another one.
    #[test]
    fn types_cannot_carry_clauses() {
        for to in [
            "geometry using name",
            "geometry USING customer_id",
            "integer default 5",
            "integer primary key",
            "varchar collate nocase",
            "integer not null",
            "integer references users",
        ] {
            match retype(Dialect::Duckdb, "geometry", to) {
                Err(issues) => assert!(
                    issues.iter().any(|i| i.code == "invalid_type"),
                    "{to}: {issues:?}"
                ),
                Ok(plan) => panic!("{to}: planned {plan:?}"),
            }
        }
    }

    #[test]
    fn drops_are_marked_and_tables_are_only_dropped_when_asked() {
        let live = DataModel {
            dialect: Dialect::Postgres,
            ..shop()
        };
        let mut m = live.clone();
        let removed = m.entities[1].columns.remove(2);
        m.relationships.clear();
        m.entities.remove(0);
        let plan = diff(&m, &live, DiffOptions::default()).expect("valid");
        assert!(
            plan.steps
                .iter()
                .any(|s| s.destructive
                    && s.sql.contains(&format!("DROP COLUMN \"{}\"", removed.name))),
            "{plan:?}"
        );
        assert!(
            plan.manual
                .iter()
                .any(|x| x.contains("customers is not in the model")),
            "{plan:?}"
        );
        assert!(!plan.steps.iter().any(|s| s.sql.starts_with("DROP TABLE")));
        let plan = diff(
            &m,
            &live,
            DiffOptions {
                drop_missing_tables: true,
            },
        )
        .expect("valid");
        let drop = plan
            .steps
            .iter()
            .find(|s| s.sql.starts_with("DROP TABLE"))
            .expect("drop");
        assert!(
            drop.destructive && drop.sql.contains("customers"),
            "{plan:?}"
        );
    }

    #[test]
    fn foreign_keys_are_added_and_dropped_where_the_dialect_can() {
        let mut live = DataModel {
            dialect: Dialect::Postgres,
            ..shop()
        };
        live.relationships[0].name = "orders_customer_fk".into();
        let mut m = live.clone();
        m.relationships.clear();
        let plan = diff(&m, &live, DiffOptions::default()).expect("valid");
        assert_eq!(
            sqls(&plan),
            vec!["ALTER TABLE \"orders\" DROP CONSTRAINT \"orders_customer_fk\";"]
        );
        let plan = diff(&live, &m, DiffOptions::default()).expect("valid");
        assert!(
            sqls(&plan)[0].starts_with(
                "ALTER TABLE \"orders\" ADD CONSTRAINT \"orders_customer_fk\" FOREIGN KEY"
            ),
            "{plan:?}"
        );

        let lite = DataModel {
            dialect: Dialect::Sqlite,
            ..m.clone()
        };
        let lite_target = DataModel {
            dialect: Dialect::Sqlite,
            ..live.clone()
        };
        let plan = diff(&lite_target, &lite, DiffOptions::default()).expect("valid");
        assert!(
            plan.steps.is_empty() && plan.manual[0].contains("cannot add foreign keys"),
            "{plan:?}"
        );
    }

    #[test]
    fn not_null_columns_without_default_are_not_added() {
        let live = DataModel {
            dialect: Dialect::Postgres,
            ..shop()
        };
        let mut m = live.clone();
        m.entities[0].columns.push(Column {
            nullable: false,
            ..Column::new("c9", "code", "text")
        });
        let plan = diff(&m, &live, DiffOptions::default()).expect("valid");
        assert!(plan.steps.is_empty());
        assert!(
            plan.manual[0].contains("NOT NULL without a default"),
            "{plan:?}"
        );
    }

    #[test]
    fn invalid_models_are_refused() {
        let live = shop();
        let mut m = live.clone();
        m.entities[0].columns[0].data_type = "int; drop table x".into();
        assert!(diff(&m, &live, DiffOptions::default()).is_err());
    }

    #[test]
    fn script_marks_destructive_steps() {
        let plan = MigrationPlan {
            steps: vec![MigrationStep {
                sql: "DROP TABLE t;".into(),
                summary: "Drop table t".into(),
                destructive: true,
            }],
            manual: vec!["x".into()],
            untested: false,
        };
        assert_eq!(
            plan.script(),
            "-- [may lose data] Drop table t\nDROP TABLE t;\n-- Not changed: x\n"
        );
    }

    #[test]
    fn duckdb_does_not_alter_referenced_tables() {
        let live = DataModel {
            dialect: Dialect::Duckdb,
            ..shop()
        };
        let mut m = live.clone();
        m.entities[0]
            .columns
            .push(Column::new("c9", "email", "text"));
        m.entities[1]
            .columns
            .push(Column::new("c8", "note", "text"));
        let plan = diff(&m, &live, DiffOptions::default()).expect("valid");
        assert_eq!(
            sqls(&plan),
            vec!["ALTER TABLE \"orders\" ADD COLUMN \"note\" VARCHAR;"],
            "orders is not referenced"
        );
        assert!(
            plan.manual[0].contains("Add column customers.email (DuckDB cannot alter customers"),
            "{plan:?}"
        );
    }

    /// `shop` as both sides on `d`, the model changed by `edit`.
    fn edited(d: Dialect, edit: impl FnOnce(&mut DataModel, &mut DataModel)) -> MigrationPlan {
        let mut live = DataModel {
            dialect: d,
            ..shop()
        };
        live.relationships[0].name = "fk".into();
        for c in live.entities.iter_mut().flat_map(|e| &mut e.columns) {
            c.data_type = types::render(&c.data_type, d);
            c.native = Some(d);
        }
        let mut model = live.clone();
        edit(&mut model, &mut live);
        diff(&model, &live, DiffOptions::default()).expect("valid")
    }

    /// HDS-156: `MODIFY` drops what it does not repeat.
    #[test]
    fn mysql_restates_what_the_live_column_has() {
        let plan = edited(Dialect::Mysql, |m, live| {
            let c = &mut live.entities[1].columns[2];
            c.description = "It's the total".into();
            c.on_update = Some("CURRENT_TIMESTAMP".into());
            live.entities[1].columns[0].identity = Some(crate::Identity::default());
            m.entities[1].columns[0].data_type = "BIGINT".into();
            m.entities[1].columns[2].data_type = "DECIMAL(12,2)".into();
        });
        assert_eq!(
            sqls(&plan),
            [
                "ALTER TABLE `orders` MODIFY COLUMN `id` BIGINT NOT NULL AUTO_INCREMENT;",
                "ALTER TABLE `orders` MODIFY COLUMN `total` DECIMAL(12,2) ON UPDATE CURRENT_TIMESTAMP COMMENT 'It''s the total';",
            ]
        );
        assert!(!plan.has_destructive());
        let says = |t: &str| plan.manual.iter().any(|m| m.contains(t));
        assert!(says(
            "orders.id is numbered automatically only in the database"
        ));
        assert!(says(
            "orders.total has ON UPDATE CURRENT_TIMESTAMP only in the database"
        ));
    }

    #[test]
    fn a_foreign_key_makes_way_for_a_change_of_both_types() {
        let plan = edited(Dialect::Mysql, |m, _| {
            m.entities[0].columns[0].data_type = "BIGINT".into();
            m.entities[1].columns[1].data_type = "bigint".into();
        });
        let s = sqls(&plan);
        assert_eq!(s.len(), 4, "{s:?}");
        assert_eq!(s[0], "ALTER TABLE `orders` DROP FOREIGN KEY `fk`;");
        assert!(s[3].starts_with("ALTER TABLE `orders` ADD CONSTRAINT `fk` FOREIGN KEY"));
        assert!(plan.manual.is_empty(), "{plan:?}");
        // Only one side: MySQL would refuse the key.
        let plan = edited(Dialect::Mysql, |m, _| {
            m.entities[0].columns[0].data_type = "BIGINT".into();
        });
        assert!(plan.steps.is_empty(), "{plan:?}");
        assert!(plan.manual[0].contains("same type on both sides"));
        // PostgreSQL widens under the key, but not to another kind of type.
        let plan = edited(Dialect::Postgres, |m, _| {
            m.entities[0].columns[0].data_type = "bigint".into();
        });
        assert_eq!(plan.steps.len(), 1, "{plan:?}");
        let plan = edited(Dialect::Postgres, |m, live| {
            for m in [m, live] {
                m.entities[1].columns[1].default_value = Some("1".into());
            }
        });
        assert!(plan.is_empty(), "{plan:?}");
        let plan = edited(Dialect::Postgres, |m, live| {
            live.entities[1].columns[1].default_value = Some("1".into());
            m.entities[1].columns[1].default_value = Some("'1'".into());
            m.entities[0].columns[0].data_type = "text".into();
            m.entities[1].columns[1].data_type = "text".into();
        });
        let s = sqls(&plan);
        assert_eq!(s.len(), 4, "{s:?}");
        assert_eq!(
            s[2],
            "ALTER TABLE \"orders\" ALTER COLUMN \"customer_id\" DROP DEFAULT, ALTER COLUMN \"customer_id\" TYPE text USING \"customer_id\"::text, ALTER COLUMN \"customer_id\" SET DEFAULT '1';"
        );
    }

    #[test]
    fn changed_actions_replace_the_foreign_key() {
        let plan = edited(Dialect::Postgres, |m, _| {
            m.relationships[0].on_delete = RefAction::Cascade;
        });
        let s = sqls(&plan);
        assert_eq!(s[0], "ALTER TABLE \"orders\" DROP CONSTRAINT \"fk\";");
        assert!(s[1].ends_with("ON DELETE CASCADE;"), "{s:?}");
        let plan = edited(Dialect::Sqlite, |m, _| {
            m.relationships[0].on_delete = RefAction::Cascade;
        });
        assert!(plan.steps.is_empty() && plan.manual.len() == 1, "{plan:?}");
        // What an older model did not read is no wish to change it.
        let plan = edited(Dialect::Mysql, |_, live| {
            live.relationships[0].on_update = RefAction::Cascade;
            live.relationships[0].on_delete = RefAction::Cascade;
        });
        assert!(plan.steps.is_empty(), "{plan:?}");
        assert_eq!(plan.manual.len(), 2, "{plan:?}");
        // The same there.
        let plan = edited(Dialect::Mysql, |_, live| {
            live.relationships[0].on_delete = RefAction::Restrict;
        });
        assert!(plan.is_empty(), "{plan:?}");
    }

    /// Models from before version 2 hold what the database said, under the
    /// names of portable types.
    #[test]
    fn older_imports_need_no_changes() {
        for (d, native) in [
            (Dialect::Postgres, "json"),
            (Dialect::Mysql, "timestamp"),
            (Dialect::Postgres, "double precision"),
            (Dialect::Mysql, "int(11)"),
        ] {
            let plan = edited(d, |m, live| {
                live.entities[1].columns[2].data_type = native.into();
                live.entities[0].columns[0].identity = Some(crate::Identity::default());
                live.entities[1].indexes.push(ModelIndex {
                    name: "ix".into(),
                    columns: vec!["c5".into()],
                    unique: false,
                });
                m.entities[1].columns[2].data_type = native.into();
                for c in m.entities.iter_mut().flat_map(|e| &mut e.columns) {
                    c.native = None;
                }
            });
            assert!(plan.is_empty(), "{d:?} {native}: {plan:?}");
        }
    }

    #[test]
    fn keys_indexes_and_checks_are_compared() {
        let plan = edited(Dialect::Postgres, |m, live| {
            m.entities[1].uniques.push(UniqueKey {
                name: String::new(),
                columns: vec!["c5".into(), "c4".into()],
            });
            m.entities[1].checks.push(ModelCheck {
                name: String::new(),
                expression: "total > 0".into(),
            });
            live.entities[1].checks.push(ModelCheck {
                name: "ck".into(),
                expression: "(total)  > 0".into(),
            });
            live.entities[1].indexes.push(ModelIndex {
                name: "ix".into(),
                columns: vec!["c5".into()],
                unique: false,
            });
        });
        assert!(plan.steps.is_empty());
        assert_eq!(
            plan.manual,
            [
                "the unique key (customer_id, total) of orders is not in the database; add it by hand",
                "the index (total) of orders is not in the model and is left as it is",
            ]
        );
    }

    #[test]
    fn duckdb_leaves_indexed_tables_and_key_columns() {
        let index = ModelIndex {
            name: "ix".into(),
            columns: vec!["c5".into()],
            unique: false,
        };
        let plan = edited(Dialect::Duckdb, |m, live| {
            for m in [&mut *m, &mut *live] {
                m.entities[1].indexes.push(index.clone());
            }
            m.entities[1].columns[2].data_type = "DECIMAL(12,2)".into();
            m.entities[1].columns[2].default_value = Some("1".into());
            m.entities[1]
                .columns
                .push(Column::new("c9", "note", "text"));
        });
        assert_eq!(
            sqls(&plan),
            ["ALTER TABLE \"orders\" ADD COLUMN \"note\" VARCHAR;"]
        );
        assert!(plan.manual[0].contains("while it has an index"), "{plan:?}");
    }

    /// Extra tables that refer to each other in a circle have no order.
    #[test]
    fn dropped_circles_lose_their_foreign_keys_first() {
        let live = {
            let mut m = DataModel {
                dialect: Dialect::Postgres,
                ..shop()
            };
            let mut back = m.relationships[0].clone();
            back.id = "r2".into();
            back.name = "back".into();
            std::mem::swap(&mut back.parent, &mut back.child);
            back.columns = vec![ColumnPair {
                parent: "c3".into(),
                child: "c1".into(),
            }];
            m.relationships[0].name = "fk".into();
            m.relationships.push(back);
            m
        };
        let mut model = DataModel::new("m", "m", Dialect::Postgres);
        model.entities.push(Entity {
            columns: vec![Column::new("x", "x", "integer")],
            ..Entity::new("n", "new")
        });
        let opts = DiffOptions {
            drop_missing_tables: true,
        };
        let plan = diff(&model, &live, opts).expect("valid");
        let s = sqls(&plan);
        assert!(s[0].contains("DROP CONSTRAINT"), "{s:?}");
        assert_eq!(s.iter().filter(|s| s.starts_with("DROP TABLE")).count(), 2);
    }

    /// A model whose dialect was changed keeps the defaults of the old one.
    #[test]
    fn defaults_of_another_dialect_are_compared_and_written_translated() {
        let flag = |default: &str, native: Dialect, ty: &str| Column {
            native: Some(native),
            default_value: Some(default.into()),
            ..Column::new("n", "flag", ty)
        };
        for (live_default, steps) in [("true", 0), ("false", 1)] {
            let plan = edited(Dialect::Postgres, |m, live| {
                let live_flag = flag(live_default, Dialect::Postgres, "boolean");
                live.entities[0].columns.push(live_flag);
                let mine = flag("1", Dialect::Mysql, "tinyint(1)");
                m.entities[0].columns.push(mine);
            });
            assert_eq!(plan.steps.len(), steps, "{plan:?}");
            for sql in sqls(&plan) {
                assert!(sql.ends_with("SET DEFAULT TRUE;"), "{sql}");
            }
        }
        let plan = edited(Dialect::Mysql, |m, live| {
            let live_flag = flag("'b'", Dialect::Mysql, "varchar(5)");
            live.entities[0].columns.push(live_flag);
            let ty = "character varying(9)";
            let mine = flag("'a'::character varying", Dialect::Postgres, ty);
            m.entities[0].columns.push(mine);
        });
        assert_eq!(
            sqls(&plan),
            ["ALTER TABLE `customers` MODIFY COLUMN `flag` VARCHAR(9) DEFAULT 'a';"]
        );
    }

    /// `NaN` is no number to compare, and equals itself.
    #[test]
    fn equal_defaults_never_differ() {
        for text in ["'nan'", "'NaN'::double precision", "'inf'", "'x'"] {
            let plan = edited(Dialect::Postgres, |m, live| {
                for m in [m, live] {
                    m.entities[0].columns[1].default_value = Some(text.into());
                }
            });
            assert!(plan.is_empty(), "{text}: {plan:?}");
        }
    }

    /// MySQL has the beginning of a long description; that is all it can.
    #[test]
    fn descriptions_that_were_cut_are_not_changes() {
        let plan = edited(Dialect::Mysql, |m, live| {
            m.entities[0].description = "t".repeat(2_100);
            live.entities[0].description = "t".repeat(2_048);
            m.entities[0].columns[1].description = "ä".repeat(1_100);
            live.entities[0].columns[1].description = "ä".repeat(1_024);
        });
        assert!(plan.steps.is_empty(), "{plan:?}");
    }

    /// Unique keys are added by hand, so a foreign key to one that is not
    /// there would fail after the steps before it ran.
    #[test]
    fn foreign_keys_wait_for_the_key_they_refer_to() {
        let plan = edited(Dialect::Postgres, |m, _| {
            m.entities[0].columns[1].unique = true;
            m.entities[1]
                .columns
                .push(Column::new("cn", "customer_name", "varchar(80)"));
            let to_name = |id: &str, child: &str, column: &str| Relationship {
                columns: vec![ColumnPair {
                    parent: "c2".into(),
                    child: column.into(),
                }],
                ..Relationship::new(id, "e1", child)
            };
            let mut new = Entity::new("e3", "notes");
            new.columns
                .push(Column::new("n1", "customer_name", "varchar(80)"));
            m.entities.push(new);
            m.relationships.push(to_name("r2", "e2", "cn"));
            m.relationships.push(to_name("r3", "e3", "n1"));
        });
        assert!(
            sqls(&plan).iter().all(|s| !s.contains("FOREIGN KEY")),
            "{plan:?}"
        );
        let waiting = plan.manual.iter().filter(|m| m.contains("is not a key of"));
        assert_eq!(waiting.count(), 2, "{plan:?}");
    }
}
