//! Reverse engineering: a model from a live database's tables and keys, and
//! its refresh when the database has changed.
//!
//! Types keep the spelling of their database ([`Column::native`]). What the
//! model cannot hold (an index on an expression, a default with a backslash)
//! is said in the table's notes and in the report's warnings, never left out
//! without a word.

use std::collections::{HashMap, HashSet};

use hds_connectors::{
    ColumnInfo, Connector, ConnectorError, ConnectorResult, ConstraintInfo, ConstraintKind,
    DescribedTable, IndexInfo, ObjectKind, TableDetails,
};
use hds_file_engine::sql_text::{self, TokenKind};
use serde::{Deserialize, Serialize};

use crate::ddl::in_parentheses;
use crate::layout::{CARD_WIDTH, GAP_X, auto_layout, snap};
use crate::model::{
    Cardinality, Column, ColumnPair, DataModel, Dialect, Entity, Identity, Ids, ModelCheck,
    ModelIndex, ModelSource, Origin, RefAction, Relationship, UniqueKey,
};
use crate::types::{self, Kind};
use crate::validate::fragment_problem;

/// Upper bound on the tables of one import. More are refused, never cut.
pub const MAX_IMPORT_TABLES: usize = 5_000;
/// Tables read at once: the connection is free between two batches.
const BATCH: usize = 100;

/// How the tables are read: a schema and names in, a description or what
/// went wrong for each table out. `Connector::describe_many` on a connection.
pub type ReadTables<'a> =
    dyn FnMut(Option<&str>, &[String]) -> ConnectorResult<Vec<DescribedTable>> + 'a;

#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct TableRef {
    /// `None` for engines without schemas.
    pub schema: Option<String>,
    pub name: String,
}

impl std::fmt::Display for TableRef {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self.schema.as_deref() {
            Some(s) if !s.is_empty() => write!(f, "{s}.{}", self.name),
            _ => f.write_str(&self.name),
        }
    }
}

#[derive(Debug, Clone)]
pub struct ImportOptions {
    pub dialect: Dialect,
    pub database: String,
    pub tables: Vec<TableRef>,
    pub model_id: String,
    pub model_name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ImportProgress {
    /// Tables read so far, of `total`.
    pub done: usize,
    pub total: usize,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ImportReport {
    pub model: DataModel,
    /// Tables that could not be read, with the reason.
    pub skipped: Vec<(TableRef, String)>,
    /// Foreign keys whose referenced table was not imported.
    pub unresolved_foreign_keys: Vec<String>,
    /// What the database has and the model could not take over.
    pub warnings: Vec<String>,
}

/// Read `opts.tables` through `read` (one batch of one schema at a time) and
/// build a physical model from them. The read is not one snapshot: a table
/// that has gone since it was listed is in [`ImportReport::skipped`].
///
/// `progress` is asked before every batch; `false` ends the import with
/// [`ConnectorError::Cancelled`].
pub fn import_tables(
    read: &mut ReadTables<'_>,
    opts: &ImportOptions,
    progress: &mut dyn FnMut(ImportProgress) -> bool,
) -> ConnectorResult<ImportReport> {
    let total = opts.tables.iter().collect::<HashSet<_>>().len();
    if total > MAX_IMPORT_TABLES {
        return Err(ConnectorError::Unsupported(format!(
            "{total} tables were selected; an import takes at most {MAX_IMPORT_TABLES}. Select fewer tables"
        )));
    }
    let (described, skipped) = read_tables(read, &opts.tables, progress)?;
    let mut report = build_model(opts, &described);
    report.skipped = skipped;
    Ok(report)
}

type Described = Vec<(TableRef, TableDetails)>;
type Skipped = Vec<(TableRef, String)>;

/// The first part of [`import_tables`]: what the database says of `tables`.
pub(crate) fn read_tables(
    read: &mut ReadTables<'_>,
    tables: &[TableRef],
    progress: &mut dyn FnMut(ImportProgress) -> bool,
) -> ConnectorResult<(Described, Skipped)> {
    let mut wanted = tables.to_vec();
    wanted.sort();
    wanted.dedup();
    let total = wanted.len();
    let mut skipped = Vec::new();
    let mut described = Vec::with_capacity(total);
    let mut done = 0;
    for same_schema in wanted.chunk_by(|a, b| a.schema == b.schema) {
        for batch in same_schema.chunks(BATCH) {
            if !progress(ImportProgress { done, total }) {
                return Err(ConnectorError::Cancelled);
            }
            let schema = batch[0].schema.as_deref();
            let names: Vec<String> = batch.iter().map(|t| t.name.clone()).collect();
            match read(schema, &names) {
                Ok(tables) => {
                    let mut found: HashMap<String, _> =
                        tables.into_iter().map(|t| (t.name, t.result)).collect();
                    for t in batch {
                        match found.remove(&t.name) {
                            Some(Ok(details)) => described.push((t.clone(), details)),
                            Some(Err(e)) if e.stops_everything() => return Err(e),
                            Some(Err(e)) => skipped.push((t.clone(), e.to_string())),
                            None => skipped.push((t.clone(), "it is no longer there".into())),
                        }
                    }
                }
                Err(e) if e.stops_everything() => return Err(e),
                Err(e) => skipped.extend(batch.iter().map(|t| (t.clone(), e.to_string()))),
            }
            done += batch.len();
        }
    }
    if !progress(ImportProgress { done, total }) {
        return Err(ConnectorError::Cancelled);
    }
    Ok((described, skipped))
}

/// Read every table of `database`/`schema` (or only `tables` when given).
pub fn reverse_engineer(
    conn: &mut dyn Connector,
    database: &str,
    schema: Option<&str>,
    tables: Option<&[String]>,
    model_id: &str,
    model_name: &str,
) -> ConnectorResult<ImportReport> {
    let dialect = dialect_of(conn)?;
    // Engines without schemas have no name to keep.
    let schema = schema.filter(|_| conn.capabilities().schemas);
    let tables = conn
        .list_objects(database, schema)?
        .into_iter()
        .filter(|o| o.kind == ObjectKind::Table)
        .map(|o| o.name)
        .filter(|n| tables.is_none_or(|t| t.contains(n)))
        .map(|name| TableRef {
            schema: schema.map(str::to_string),
            name,
        })
        .collect();
    let opts = ImportOptions {
        dialect,
        database: database.into(),
        tables,
        model_id: model_id.into(),
        model_name: model_name.into(),
    };
    import_tables(
        &mut |schema, names| conn.describe_many(database, schema, names),
        &opts,
        &mut |_| true,
    )
}

/// The dialect of models of this connection's tables.
pub(crate) fn dialect_of(conn: &dyn Connector) -> ConnectorResult<Dialect> {
    let driver = conn.driver();
    Dialect::from_driver(driver).ok_or_else(|| {
        ConnectorError::Unsupported(format!(
            "the data modeler does not support {}",
            driver.label()
        ))
    })
}

/// What was found and could not be taken over, for one table.
#[derive(Default)]
struct Notes {
    /// Shown at the table.
    notes: Vec<String>,
    /// Those that are also worth a warning after the import.
    warnings: Vec<String>,
}

impl Notes {
    fn lost(&mut self, text: String) {
        self.warnings.push(text.clone());
        self.notes.push(text);
    }
}

/// The pure part of [`import_tables`].
pub(crate) fn build_model(
    opts: &ImportOptions,
    tables: &[(TableRef, TableDetails)],
) -> ImportReport {
    let mut model = DataModel::new(&opts.model_id, &opts.model_name, opts.dialect);
    model.description = "Imported from the database".into();
    let mut schemas: Vec<String> = Vec::new();
    let mut warnings = Vec::new();
    for (n, (table, details)) in tables.iter().enumerate() {
        if let Some(s) = &table.schema
            && !schemas.contains(s)
        {
            schemas.push(s.clone());
        }
        let mut notes = Notes::default();
        let id = format!("e{}", n + 1);
        let e = entity(opts.dialect, id, table, details, &mut notes);
        warnings.extend(notes.warnings.iter().map(|w| format!("{table}: {w}")));
        model.entities.push(Entity {
            notes: notes.notes,
            ..e
        });
    }
    model.source = Some(ModelSource {
        database: opts.database.clone(),
        schemas,
        imported_at: chrono::Utc::now().to_rfc3339(),
    });

    let index = TableIndex::new(&model);
    let mut unresolved = Vec::new();
    let mut relationships = Vec::new();
    let mut key_notes: Vec<(usize, String)> = Vec::new();
    for (n, (table, details)) in tables.iter().enumerate() {
        let child = &model.entities[n];
        let keys = details.constraints.iter();
        for fk in keys.filter(|c| c.kind == ConstraintKind::ForeignKey) {
            let Some(target) = fk.referenced_table.as_deref() else {
                continue;
            };
            let database = fk.referenced_database.as_deref().unwrap_or_default();
            let elsewhere = !database.is_empty() && database != opts.database;
            let found = (!elsewhere)
                .then(|| index.resolve(fk.referenced_schema.as_deref(), target, child))
                .flatten()
                .map(|i| &model.entities[i]);
            let Some((parent, columns)) = found.and_then(|p| Some((p, pairs(fk, p, child)?)))
            else {
                let place = if elsewhere {
                    format!("{database}.")
                } else {
                    match fk.referenced_schema.as_deref() {
                        Some(s) if !s.is_empty() => format!("{s}."),
                        _ => String::new(),
                    }
                };
                unresolved.push(format!("{table} → {place}{target}"));
                continue;
            };
            if !fk.enforced || fk.definition.trim_end().ends_with("NOT VALID") {
                key_notes.push((
                    n,
                    format!(
                        "The database does not check the foreign key {} for all rows",
                        fk.name
                    ),
                ));
            }
            let mut ids: Vec<&str> = columns.iter().map(|p| p.child.as_str()).collect();
            ids.sort_unstable();
            relationships.push(Relationship {
                // SQLite has no names for them.
                name: if fk.name.starts_with("foreign key ") {
                    String::new()
                } else {
                    fk.name.clone()
                },
                // The foreign key is unique when it is a whole key.
                cardinality: if child.key_sets().contains(&ids) {
                    Cardinality::OneToOne
                } else {
                    Cardinality::OneToMany
                },
                columns,
                on_delete: action(opts.dialect, "DELETE", fk.on_delete.as_deref(), fk),
                on_update: action(opts.dialect, "UPDATE", fk.on_update.as_deref(), fk),
                origin: Origin::Declared,
                ..Relationship::new(
                    format!("r{}", relationships.len() + 1),
                    &parent.id,
                    &child.id,
                )
            });
        }
    }
    model.relationships = relationships;
    for (n, note) in key_notes {
        warnings.push(format!("{}: {note}", tables[n].0));
        model.entities[n].notes.push(note);
    }
    auto_layout(&mut model);
    ImportReport {
        model,
        skipped: Vec::new(),
        unresolved_foreign_keys: unresolved,
        warnings,
    }
}

fn entity(
    d: Dialect,
    id: String,
    table: &TableRef,
    details: &TableDetails,
    notes: &mut Notes,
) -> Entity {
    let of_kind = |kind| details.constraints.iter().filter(move |c| c.kind == kind);
    let pk: Vec<&str> = of_kind(ConstraintKind::PrimaryKey)
        .next()
        .map(|c| c.columns.iter().map(String::as_str).collect())
        .unwrap_or_default();
    let mut e = Entity {
        schema: table.schema.clone(),
        description: details.comment.clone(),
        ..Entity::new(id, &table.name)
    };
    // MariaDB has no JSON type: a long text with this check stands for it.
    let is_json = |c: &ColumnInfo| {
        d == Dialect::Mysql
            && c.data_type.eq_ignore_ascii_case("longtext")
            && of_kind(ConstraintKind::Check).any(|k| {
                k.name == c.name
                    && k.definition
                        .to_ascii_lowercase()
                        .contains(&format!("json_valid(`{}`)", c.name.to_ascii_lowercase()))
            })
    };
    for (n, c) in details.columns.iter().enumerate() {
        let id = format!("{}c{}", e.id, n + 1);
        let mut column = column(d, id, c, notes);
        column.primary_key |= pk.contains(&c.name.as_str());
        if is_json(c) {
            column.data_type = "json".into();
            column.collation = None;
        }
        e.columns.push(column);
    }
    let in_table: Vec<&str> = e.primary_key().iter().map(|c| c.name.as_str()).collect();
    if !pk.is_empty() && pk != in_table {
        notes.lost(format!(
            "The primary key is ({}); the model writes key columns in the order of the table",
            pk.join(", ")
        ));
    }

    // Keys and indexes, every set of columns once.
    let mut sets: HashSet<Vec<String>> = HashSet::new();
    let sorted = |ids: &[String]| {
        let mut ids = ids.to_vec();
        ids.sort_unstable();
        ids
    };
    let ids: Vec<String> = e.primary_key().iter().map(|c| c.id.clone()).collect();
    sets.insert(sorted(&ids));
    for key in of_kind(ConstraintKind::Unique) {
        match column_ids(&e, &key.columns) {
            Some(ids) if sets.insert(sorted(&ids)) => add_unique(&mut e, &key.name, ids),
            Some(_) => {}
            None => notes.lost(format!("The unique key {} was not read", key.name)),
        }
    }
    for index in details.indexes.iter().filter(|i| !i.primary) {
        let serves = |c: &&ConstraintInfo| {
            c.columns == index.columns
                && (c.name == index.name
                    || (c.kind == ConstraintKind::ForeignKey
                        && c.columns.first() == Some(&index.name)))
        };
        // The database makes these itself, for a key.
        if of_kind(ConstraintKind::Unique).any(|c| c.name == index.name)
            || (d == Dialect::Mysql
                && !index.unique
                && of_kind(ConstraintKind::ForeignKey).any(|c| serves(&c)))
        {
            continue;
        }
        let columns = index_columns(d, index).and_then(|names| {
            let ids = column_ids(&e, &names).ok_or("uses an expression")?;
            let large = |id: &String| {
                e.column(id)
                    .is_some_and(|c| Kind::of_column(c).is_large_object())
            };
            if d == Dialect::Mysql && ids.iter().any(large) {
                return Err(
                    "covers part of a text or binary column, or is a full text or spatial index",
                );
            }
            Ok(ids)
        });
        match columns {
            Ok(ids) if index.unique && ids.len() == 1 => {
                if sets.insert(sorted(&ids)) {
                    add_unique(&mut e, "", ids);
                }
            }
            Ok(ids) => e.indexes.push(ModelIndex {
                name: index.name.clone(),
                columns: ids,
                unique: index.unique,
            }),
            Err(why) => notes.lost(format!(
                "The {}index {} {why}; it is not in the model",
                if index.unique { "unique " } else { "" },
                index.name
            )),
        }
    }
    for check in of_kind(ConstraintKind::Check) {
        if details
            .columns
            .iter()
            .any(|c| c.name == check.name && is_json(c))
        {
            continue;
        }
        match check_expression(check) {
            Ok(expression) => e.checks.push(ModelCheck {
                name: check.name.clone(),
                expression,
            }),
            Err(why) => notes.lost(format!(
                "The check {} {why}; it is not in the model",
                check.name
            )),
        }
    }
    e
}

fn column(d: Dialect, id: String, c: &ColumnInfo, notes: &mut Notes) -> Column {
    let mut out = Column {
        nullable: c.nullable,
        primary_key: c.primary_key,
        description: c.comment.clone(),
        native: Some(d),
        on_update: c.on_update.clone(),
        ..Column::new(id, &c.name, c.data_type.trim())
    };
    if out.data_type.is_empty() {
        // SQLite treats a column without a type like a BLOB column: values
        // are kept as they are given.
        out.data_type = "BLOB".into();
        notes
            .notes
            .push(format!("{} has no type; BLOB does the same", c.name));
    } else if let Err(e) = types::parse_type(&out.data_type, Some(d)) {
        notes.lost(format!("The type of {} {e}: {}", c.name, c.data_type));
    }
    out.collation = c.collation.clone().filter(|name| {
        let known = types::is_sql_name(name);
        if !known {
            notes.lost(format!("The collation of {} is not a name", c.name));
        }
        known
    });
    let mut default = c
        .default_value
        .clone()
        .filter(|v| !v.trim().eq_ignore_ascii_case("null"));
    if let Some(i) = &c.identity {
        if default.take().is_some() {
            notes.notes.push(format!(
                "{} took its numbers from a sequence of its own; the model numbers it as an identity column",
                c.name
            ));
        }
        // 1 is what an engine does without being told.
        out.identity = Some(Identity {
            always: i.always,
            start: i.start.filter(|&n| n != 1),
            increment: i.increment.filter(|&n| n != 1),
        });
    }
    if let Some(g) = &c.generated {
        let sql = without_own_cast(&g.expression, &out.data_type, d);
        match fragment_problem(sql) {
            None => {
                out.expression = Some(sql.to_string());
                out.stored = Some(g.stored);
                default = None;
            }
            Some(_) if sql.is_empty() => notes.lost(format!(
                "{} is calculated, but the database did not say how; the model has it as a plain column",
                c.name
            )),
            Some(why) => notes.lost(format!(
                "{} is calculated by an expression that {why}; the model has it as a plain column",
                c.name
            )),
        }
    }
    out.default_value = default.filter(|v| match fragment_problem(v) {
        None => true,
        Some(why) => {
            notes.lost(format!(
                "The default of {} {why}; it is not in the model",
                c.name
            ));
            false
        }
    });
    out
}

/// `sql` without the parentheses around all of it.
pub(crate) fn without_parentheses(sql: &str) -> &str {
    let mut sql = sql.trim();
    while in_parentheses(sql) {
        sql = sql[1..sql.len() - 1].trim();
    }
    sql
}

/// The expression of a calculated column without the cast to the column's
/// own type that DuckDB puts around it, one more each time it is created.
fn without_own_cast<'a>(sql: &'a str, data_type: &str, dialect: Dialect) -> &'a str {
    let mut sql = without_parentheses(sql);
    while dialect == Dialect::Duckdb
        && sql.get(..4).is_some_and(|w| w.eq_ignore_ascii_case("CAST"))
        && in_parentheses(&sql[4..])
        && let inside = &sql[5..sql.len() - 1]
        && let Some(i) = inside.rfind(" AS ")
        && types::same_type(&inside[i + 4..], data_type, dialect)
    {
        sql = without_parentheses(&inside[..i]);
    }
    sql
}

fn check_expression(check: &ConstraintInfo) -> Result<String, String> {
    if !check.enforced {
        return Err("is not enforced".into());
    }
    let sql = check.definition.trim();
    let sql = match sql.get(..5) {
        Some(word) if word.eq_ignore_ascii_case("check") => sql[5..].trim(),
        _ => sql,
    };
    if !in_parentheses(sql) {
        return Err("has options (it does not cover all rows or tables)".into());
    }
    let sql = without_parentheses(sql);
    match fragment_problem(sql) {
        None => Ok(sql.to_string()),
        Some(why) => Err(why.into()),
    }
}

/// The names of an index's columns, or why it is more than a list of
/// columns.
fn index_columns(d: Dialect, index: &IndexInfo) -> Result<Vec<String>, &'static str> {
    let sql = index.definition.trim();
    if sql.is_empty() {
        return Ok(index.columns.clone());
    }
    let tokens = sql_text::tokenize(sql, d.profile().sql.lexer);
    let mut tokens = tokens.iter().filter(|t| !t.is_trivia()).peekable();
    let is = |t: &sql_text::Token, word: &str| t.text(sql).eq_ignore_ascii_case(word);
    // CREATE [UNIQUE] INDEX name ON table [USING method] (…)
    tokens.by_ref().find(|t| is(t, "on"));
    while let Some(t) = tokens.next_if(|t| t.text(sql) != "(") {
        if is(t, "using") && !tokens.peek().is_some_and(|m| is(m, "btree")) {
            return Err("is of another kind than usual");
        }
    }
    tokens.next();
    let mut columns = Vec::new();
    loop {
        let Some(name) = tokens.next() else {
            return Err("was not understood");
        };
        columns.push(match name.kind {
            TokenKind::Word => name.text(sql).to_string(),
            TokenKind::QuotedIdent => unquoted(name.text(sql)),
            _ => return Err("uses an expression"),
        });
        match tokens.next().map(|t| t.text(sql)) {
            Some(",") => {}
            Some(")") => break,
            _ => return Err("uses an expression, or an order or collation of its own"),
        }
    }
    match tokens.next() {
        None => Ok(columns),
        Some(t) if t.text(sql) == ";" => Ok(columns),
        Some(t) if is(t, "where") => Err("covers only some rows"),
        Some(_) => Err("has options"),
    }
}

fn unquoted(name: &str) -> String {
    let mut chars = name.chars();
    let (open, close) = (chars.next(), chars.next_back());
    let doubled: String = [close, close].into_iter().flatten().collect();
    match (open, close) {
        (Some(_), Some(c)) => chars.as_str().replace(&doubled, &c.to_string()),
        _ => name.to_string(),
    }
}

/// The ids of the columns with these names, when there are any and all exist.
fn column_ids(e: &Entity, names: &[String]) -> Option<Vec<String>> {
    let ids: Option<Vec<String>> = names
        .iter()
        .map(|n| e.column_by_name(n).map(|c| c.id.clone()))
        .collect();
    ids.filter(|ids| !ids.is_empty())
}

fn add_unique(e: &mut Entity, name: &str, ids: Vec<String>) {
    if let [id] = ids.as_slice() {
        if let Some(c) = e.columns.iter_mut().find(|c| c.id == *id) {
            c.unique = true;
        }
        return;
    }
    // SQLite keeps the names of its own indexes to itself.
    let name = if name.starts_with("sqlite_autoindex_") {
        ""
    } else {
        name
    };
    e.uniques.push(UniqueKey {
        name: name.into(),
        columns: ids,
    });
}

/// The columns of a foreign key, when all of them were imported.
fn pairs(fk: &ConstraintInfo, parent: &Entity, child: &Entity) -> Option<Vec<ColumnPair>> {
    // SQLite omits the referenced columns when they are the primary key.
    let parent_columns: Vec<String> = if fk.referenced_columns.is_empty() {
        let key = parent.primary_key();
        key.iter().map(|c| c.name.clone()).collect()
    } else {
        fk.referenced_columns.clone()
    };
    let children = column_ids(child, &fk.columns)?;
    let parents = column_ids(parent, &parent_columns)?;
    (children.len() == parents.len()).then(|| {
        let pairs = parents.into_iter().zip(children);
        pairs
            .map(|(parent, child)| ColumnPair { parent, child })
            .collect()
    })
}

fn action(d: Dialect, clause: &str, said: Option<&str>, fk: &ConstraintInfo) -> RefAction {
    let definition = fk.definition.to_ascii_uppercase();
    let text = said.unwrap_or_else(|| {
        let start = format!("ON {clause} ");
        definition.split(&start).nth(1).unwrap_or_default()
    });
    let is = |a: &RefAction| a.sql().is_some_and(|sql| text.trim().starts_with(sql));
    let found = [
        RefAction::Cascade,
        RefAction::SetNull,
        RefAction::SetDefault,
        RefAction::Restrict,
    ]
    .into_iter()
    .find(is)
    .unwrap_or_default();
    // MariaDB says RESTRICT when nothing was written.
    if found == RefAction::Restrict && d.profile().restrict_is_no_action {
        RefAction::NoAction
    } else {
        found
    }
}

/// Tables by schema and name.
pub(crate) struct TableIndex<'a> {
    model: &'a DataModel,
    /// By the name in lower case.
    by_name: HashMap<String, Vec<usize>>,
}

impl<'a> TableIndex<'a> {
    pub(crate) fn new(model: &'a DataModel) -> Self {
        let mut by_name: HashMap<String, Vec<usize>> = HashMap::new();
        for (i, e) in model.entities.iter().enumerate() {
            by_name.entry(e.name.to_lowercase()).or_default().push(i);
        }
        Self { model, by_name }
    }

    /// The table `name` in `schema`. An entity without a schema is in
    /// `default`. Its exact name wins over one that differs in case.
    pub(crate) fn find(&self, schema: &str, name: &str, default: &str) -> Option<usize> {
        let of = |i: &&usize| {
            let e = &self.model.entities[**i];
            let own = e.schema.as_deref().filter(|s| !s.is_empty());
            own.unwrap_or(default).eq_ignore_ascii_case(schema)
        };
        let found: Vec<&usize> = self
            .by_name
            .get(&name.to_lowercase())?
            .iter()
            .filter(of)
            .collect();
        let exact = |i: &&&usize| self.model.entities[***i].name == name;
        found.iter().find(exact).or(found.first()).map(|i| **i)
    }

    /// The table that `e`, of another model, stands for: of its schema, or,
    /// when one side does not name a schema, the only one of its name.
    pub(crate) fn find_like(&self, e: &Entity) -> Option<usize> {
        let schema = |e: &Entity| match e.schema.as_deref() {
            Some(s) if self.model.dialect.profile().schemas => s.to_string(),
            _ => String::new(),
        };
        let own = schema(e);
        let same: Vec<usize> = self
            .by_name
            .get(&e.name.to_lowercase())?
            .iter()
            .copied()
            .filter(|&i| {
                let other = schema(&self.model.entities[i]);
                own.is_empty() || other.is_empty() || own.eq_ignore_ascii_case(&other)
            })
            .collect();
        let schemas = same.iter().map(|&i| schema(&self.model.entities[i]));
        let of_schema = same
            .iter()
            .copied()
            .zip(schemas)
            .filter(|(_, s)| s.eq_ignore_ascii_case(&own))
            .map(|(i, _)| i);
        let of_schema: Vec<usize> = of_schema.collect();
        let found = if of_schema.is_empty() {
            same
        } else {
            of_schema
        };
        let exact = found
            .iter()
            .find(|&&i| self.model.entities[i].name == e.name);
        match (exact, found.as_slice()) {
            (Some(&i), _) | (None, &[i]) => Some(i),
            _ => None,
        }
    }

    /// The table a foreign key of `child` names: in the schema it says; when
    /// it says none, in the child's own, then the only one of that name.
    fn resolve(&self, schema: Option<&str>, name: &str, child: &Entity) -> Option<usize> {
        let own = child.schema.as_deref().unwrap_or_default();
        match schema.filter(|s| !s.is_empty()) {
            Some(s) => self.find(s, name, ""),
            None => self.find(own, name, "").or_else(|| {
                match self.by_name.get(&name.to_lowercase())?.as_slice() {
                    [only] => Some(*only),
                    _ => None,
                }
            }),
        }
    }
}

// ---- refresh ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct MergeReport {
    pub model: DataModel,
    /// Tables the import has and the model had not.
    pub added: Vec<String>,
    /// Tables whose columns, keys or foreign keys changed.
    pub changed: Vec<String>,
    /// Tables of the model that the import does not have. They are kept.
    pub missing: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum MergeError {
    #[error("the model is for {model}, and the import is from {import}")]
    Dialect {
        model: &'static str,
        import: &'static str,
    },
}

/// Bring `existing` up to date with a new import of its database. Tables are
/// matched by schema and name, columns by name. Ids, positions, roles,
/// descriptions, relationships the person made and tables the import does not
/// have are kept; columns, keys and declared foreign keys are those of the
/// import.
pub fn merge_import(existing: &DataModel, imported: &DataModel) -> Result<MergeReport, MergeError> {
    if existing.dialect != imported.dialect {
        return Err(MergeError::Dialect {
            model: existing.dialect.profile().label,
            import: imported.dialect.profile().label,
        });
    }
    let default = existing.dialect.profile().sql.default_schema;
    let mut model = existing.clone();
    let mut ids = Ids::of(existing);
    // Imported ids to those of the merged model.
    let mut renamed: HashMap<&str, String> = HashMap::new();
    let (mut added, mut changed) = (Vec::new(), Vec::new());
    let index = TableIndex::new(existing);
    let mut matched: HashSet<usize> = HashSet::new();

    let right = existing.entities.iter().map(|e| e.position.x + CARD_WIDTH);
    let right = right.fold(f64::NEG_INFINITY, f64::max);
    let bottom = existing.entities.iter().map(|e| e.position.y);
    let top = bottom.fold(f64::INFINITY, f64::min);
    let shift = if existing.entities.is_empty() {
        (0.0, 0.0)
    } else {
        (snap(right + GAP_X), snap(top))
    };
    let mut fresh = DataModel::new("", "", existing.dialect);

    for new in &imported.entities {
        let schema = new.schema.as_deref().filter(|s| !s.is_empty());
        let old = index
            .find(schema.unwrap_or(default), &new.name, default)
            .filter(|&i| matched.insert(i));
        let id = match old {
            Some(i) => existing.entities[i].id.clone(),
            None => ids.fresh("e"),
        };
        renamed.insert(&new.id, id.clone());
        let mut e = Entity { id, ..new.clone() };
        for (c, from) in e.columns.iter_mut().zip(&new.columns) {
            let same = old.and_then(|i| existing.entities[i].column_by_name(&c.name));
            c.id = match same {
                Some(o) => o.id.clone(),
                None => ids.fresh("c"),
            };
            if let Some(o) = same.filter(|o| !o.description.is_empty()) {
                c.description = o.description.clone();
            }
            renamed.insert(&from.id, c.id.clone());
        }
        let columns = e.uniques.iter_mut().map(|u| &mut u.columns);
        for list in columns.chain(e.indexes.iter_mut().map(|i| &mut i.columns)) {
            for id in list {
                if let Some(new) = renamed.get(id.as_str()) {
                    *id = new.clone();
                }
            }
        }
        match old {
            Some(i) => {
                let o = &existing.entities[i];
                e.position = o.position;
                e.role = o.role;
                // Without a schema, the table stays in the default one.
                e.schema = o.schema.clone();
                if !o.description.is_empty() {
                    e.description = o.description.clone();
                }
                if e != *o {
                    changed.push(e.qualified_name());
                }
                model.entities[i] = e;
            }
            None => {
                added.push(e.qualified_name());
                fresh.entities.push(e);
            }
        }
    }

    // A foreign key by its columns; both sides are found by id.
    let signature = |r: &Relationship| {
        let mut pairs: Vec<(String, String)> = r
            .columns
            .iter()
            .map(|p| (p.parent.clone(), p.child.clone()))
            .collect();
        pairs.sort();
        (r.parent.clone(), r.child.clone(), pairs)
    };
    let rename = |id: &str| renamed.get(id).cloned().unwrap_or_else(|| id.to_string());
    let mut declared: HashMap<_, Relationship> = HashMap::new();
    let mut order = Vec::new();
    for r in &imported.relationships {
        let mut r = r.clone();
        r.parent = rename(&r.parent);
        r.child = rename(&r.child);
        for p in &mut r.columns {
            p.parent = rename(&p.parent);
            p.child = rename(&p.child);
        }
        let key = signature(&r);
        if declared.insert(key.clone(), r).is_none() {
            order.push(key);
        }
    }
    let read: HashSet<&String> = renamed.values().collect();
    let mut key_changes: HashSet<String> = HashSet::new();
    let mut kept = Vec::new();
    for r in &existing.relationships {
        match declared.remove(&signature(r)) {
            Some(new) => {
                let new = Relationship {
                    id: r.id.clone(),
                    ..new
                };
                if new != *r {
                    key_changes.insert(r.child.clone());
                }
                kept.push(new);
            }
            // The database had it, and no longer has.
            None if r.origin == Origin::Declared
                && read.contains(&r.child)
                && read.contains(&r.parent) =>
            {
                key_changes.insert(r.child.clone());
            }
            None => kept.push(r.clone()),
        }
    }
    for key in order {
        if let Some(mut r) = declared.remove(&key) {
            r.id = ids.fresh("r");
            key_changes.insert(r.child.clone());
            kept.push(r);
        }
    }
    let new_ids: HashSet<&str> = fresh.entities.iter().map(|e| e.id.as_str()).collect();
    fresh.relationships = kept
        .iter()
        .filter(|r| new_ids.contains(r.parent.as_str()) && new_ids.contains(r.child.as_str()))
        .cloned()
        .collect();
    model.relationships = kept;
    // New tables are not in there yet: they are added, not changed.
    for e in model
        .entities
        .iter()
        .filter(|e| key_changes.contains(&e.id))
    {
        let name = e.qualified_name();
        if !changed.contains(&name) {
            changed.push(name);
        }
    }
    auto_layout(&mut fresh);
    for mut e in fresh.entities {
        e.position.x += shift.0;
        e.position.y += shift.1;
        model.entities.push(e);
    }
    model.source = imported.source.clone();
    let missing = existing.entities.iter().enumerate();
    let missing = missing
        .filter(|(i, _)| !matched.contains(i))
        .map(|(_, e)| e.qualified_name())
        .collect();
    Ok(MergeReport {
        model,
        added,
        changed,
        missing,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::validate::{has_errors, validate};

    fn table(name: &str, columns: &[&str]) -> TableDetails {
        let mut t = TableDetails {
            columns: columns
                .iter()
                .map(|c| ColumnInfo::new(*c, "integer"))
                .collect(),
            ..TableDetails::default()
        };
        t.columns[0].primary_key = true;
        t.columns[0].nullable = false;
        t.constraints.push(ConstraintInfo::new(
            format!("{name}_pkey"),
            ConstraintKind::PrimaryKey,
            vec![columns[0].into()],
        ));
        t
    }

    fn foreign_key(name: &str, column: &str, schema: Option<&str>, table: &str) -> ConstraintInfo {
        ConstraintInfo {
            referenced_table: Some(table.into()),
            referenced_schema: schema.map(Into::into),
            referenced_columns: vec!["id".into()],
            ..ConstraintInfo::new(name, ConstraintKind::ForeignKey, vec![column.into()])
        }
    }

    fn at(schema: &str, name: &str) -> TableRef {
        TableRef {
            schema: Some(schema.into()),
            name: name.into(),
        }
    }

    fn options(tables: Vec<TableRef>) -> ImportOptions {
        ImportOptions {
            dialect: Dialect::Postgres,
            database: "db".into(),
            tables,
            model_id: "m".into(),
            model_name: "M".into(),
        }
    }

    fn index(definition: &str) -> Result<Vec<String>, &'static str> {
        let index = IndexInfo {
            name: "i".into(),
            columns: Vec::new(),
            unique: false,
            primary: false,
            definition: definition.into(),
        };
        index_columns(Dialect::Postgres, &index)
    }

    /// HDS-161: a table of the same name in another schema was taken, and a
    /// name with a dot was split.
    #[test]
    fn foreign_keys_find_the_table_of_their_schema() {
        let mut orders = table("orders", &["id", "a", "b", "c", "d"]);
        orders.constraints.extend([
            foreign_key("f1", "a", Some("crm"), "customers"),
            foreign_key("f2", "b", None, "customers"),
            foreign_key("f3", "c", Some("crm"), "a.b"),
            foreign_key("f4", "d", Some("other"), "customers"),
        ]);
        let tables = [
            (at("crm", "a.b"), table("a.b", &["id"])),
            (at("crm", "customers"), table("customers", &["id"])),
            (at("sales", "customers"), table("customers", &["id"])),
            (at("sales", "orders"), orders),
        ];
        let report = build_model(&options(Vec::new()), &tables);
        let parents: Vec<String> = report
            .model
            .relationships
            .iter()
            .map(|r| {
                report
                    .model
                    .entity(&r.parent)
                    .expect("parent")
                    .qualified_name()
            })
            .collect();
        assert_eq!(parents, ["crm.customers", "sales.customers", "crm.a.b"]);
        assert_eq!(
            report.unresolved_foreign_keys,
            ["sales.orders → other.customers"]
        );
    }

    #[test]
    fn only_plain_indexes_are_taken() {
        assert_eq!(
            index("CREATE INDEX i ON public.t USING btree (a, \"My \"\"C\")"),
            Ok(vec!["a".into(), "My \"C".into()])
        );
        for other in [
            "CREATE INDEX i ON t USING hash (a)",
            "CREATE INDEX i ON t (a DESC)",
            "CREATE INDEX i ON t (lower(a))",
            "CREATE INDEX i ON t ((a + 1))",
            "CREATE INDEX i ON t (a) WHERE b > 1",
            "CREATE INDEX i ON t (a) INCLUDE (b)",
            "CREATE INDEX i ON t (a text_pattern_ops)",
            "CREATE INDEX i ON t",
        ] {
            assert!(index(other).is_err(), "{other}");
        }
    }

    #[test]
    fn what_the_model_cannot_hold_is_said() {
        let mut t = table("t", &["id", "a", "g"]);
        t.columns[1].default_value = Some("E'a\\nb'".into());
        t.columns[2].generated = Some(hds_connectors::Generated::default());
        t.constraints.push(ConstraintInfo {
            definition: "CHECK ((a > 0)) NOT VALID".into(),
            ..ConstraintInfo::new("ck", ConstraintKind::Check, Vec::new())
        });
        t.indexes.push(IndexInfo {
            name: "part".into(),
            columns: vec!["a".into()],
            unique: true,
            primary: false,
            definition: "CREATE UNIQUE INDEX part ON t USING btree (a) WHERE (g > 1)".into(),
        });
        let report = build_model(&options(Vec::new()), &[(at("s", "t"), t)]);
        let e = &report.model.entities[0];
        assert!(!e.columns[1].unique, "only some rows are unique");
        assert!(e.columns[1].default_value.is_none());
        assert!(e.columns[2].expression.is_none());
        assert!(e.checks.is_empty() && e.indexes.is_empty());
        assert_eq!(e.notes.len(), 4, "{:?}", e.notes);
        assert_eq!(report.warnings.len(), 4);
        assert!(report.warnings[0].starts_with("s.t: "));
        assert!(!has_errors(&validate(&report.model)));
    }

    #[test]
    fn import_reads_in_batches_and_reports_what_failed() {
        let tables: Vec<TableRef> = (0..250)
            .map(|n| at(if n < 120 { "a" } else { "b" }, &format!("t{n:03}")))
            .collect();
        let mut batches = Vec::new();
        let mut seen = Vec::new();
        let report = import_tables(
            &mut |schema, names| {
                batches.push((schema.map(str::to_string), names.len()));
                Ok(names
                    .iter()
                    .filter(|n| *n != "t200")
                    .map(|n| DescribedTable {
                        name: n.clone(),
                        result: if n == "t007" {
                            Err(ConnectorError::Query("permission denied".into()))
                        } else {
                            Ok(table(n, &["id"]))
                        },
                    })
                    .collect())
            },
            &options(tables),
            &mut |p| {
                seen.push(p.done);
                true
            },
        )
        .expect("import");
        let a = Some("a".to_string());
        let b = Some("b".to_string());
        assert_eq!(
            batches,
            [(a.clone(), 100), (a, 20), (b.clone(), 100), (b, 30)]
        );
        assert_eq!(seen, [0, 100, 120, 220, 250]);
        assert_eq!(report.model.entities.len(), 248);
        let skipped: Vec<String> = report.skipped.iter().map(|(t, _)| t.to_string()).collect();
        assert_eq!(skipped, ["a.t007", "b.t200"]);
        assert!(report.skipped[0].1.contains("permission denied"));
        let source = report.model.source.expect("source");
        assert_eq!((source.database.as_str(), source.schemas.len()), ("db", 2));
    }

    #[test]
    fn import_stops_when_asked_and_when_the_connection_is_lost() {
        let opts = options(vec![at("a", "t")]);
        let stopped = import_tables(&mut |_, _| panic!("not read"), &opts, &mut |_| false);
        assert!(matches!(stopped, Err(ConnectorError::Cancelled)));
        let lost = import_tables(
            &mut |_, _| Err(ConnectorError::Disconnected("gone".into())),
            &opts,
            &mut |_| true,
        );
        assert!(matches!(lost, Err(ConnectorError::Disconnected(_))));
        let many = (0..=MAX_IMPORT_TABLES).map(|n| at("a", &n.to_string()));
        let refused = import_tables(
            &mut |_, _| panic!("not read"),
            &options(many.collect()),
            &mut |_| true,
        );
        let message = refused.expect_err("too many").to_string();
        assert!(message.contains("5001 tables were selected"), "{message}");
    }

    #[test]
    fn a_refresh_keeps_what_the_person_did() {
        let mut orders = table("orders", &["id", "customer_id", "old"]);
        orders
            .constraints
            .push(foreign_key("fk", "customer_id", Some("s"), "customers"));
        let first = [
            (at("s", "customers"), table("customers", &["id"])),
            (at("s", "gone"), table("gone", &["id"])),
            (at("s", "orders"), orders.clone()),
        ];
        let mut model = build_model(&options(Vec::new()), &first).model;
        let same = merge_import(&model, &build_model(&options(Vec::new()), &first).model)
            .expect("same dialect");
        assert!(same.added.is_empty() && same.changed.is_empty() && same.missing.is_empty());
        assert_eq!(same.model.entities, model.entities);
        assert_eq!(same.model.relationships, model.relationships);

        model.entities[2].position.x = 5_000.0;
        model.entities[2].description = "Mine".into();
        model.entities[2].role = crate::EntityRole::Fact;
        let order_id = model.entities[2].columns[1].id.clone();
        let mut drawn = Relationship::new("mine", "e2", "e3");
        drawn.columns.push(ColumnPair {
            parent: "e2c1".into(),
            child: "e3c1".into(),
        });
        model.relationships.push(drawn.clone());

        // `old` is dropped, `note` and a table are new, `gone` is not read.
        orders.columns[2].name = "note".into();
        orders.comment = "Theirs".into();
        orders.constraints.pop();
        let mut lines = table("lines", &["id", "order_id"]);
        lines
            .constraints
            .push(foreign_key("fl", "order_id", Some("s"), "orders"));
        let second = [
            (at("s", "customers"), table("customers", &["id"])),
            (at("s", "lines"), lines),
            (at("s", "orders"), orders),
        ];
        let report = merge_import(&model, &build_model(&options(Vec::new()), &second).model)
            .expect("same dialect");
        assert_eq!(report.added, ["s.lines"]);
        assert_eq!(report.changed, ["s.orders"]);
        assert_eq!(report.missing, ["s.gone"]);
        let m = &report.model;
        let o = m.entity("e3").expect("orders keeps its id");
        assert_eq!((o.position.x, o.description.as_str()), (5_000.0, "Mine"));
        assert_eq!(o.role, crate::EntityRole::Fact);
        assert_eq!(o.columns[1].id, order_id);
        assert_eq!(o.columns[2].name, "note");
        assert!(m.relationships.contains(&drawn));
        assert_eq!(m.relationships.len(), 2, "the dropped key is gone");
        let lines = m.entities.last().expect("added");
        assert!(lines.position.x > 5_000.0, "outside what was there");
        assert!(!has_errors(&validate(m)), "{:?}", validate(m));

        let mut other = model.clone();
        other.dialect = Dialect::Mysql;
        assert!(merge_import(&other, &model).is_err());
    }
}
