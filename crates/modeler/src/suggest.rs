//! Relationship suggestions from names, keys and types, their check against
//! the data, and resolution of many-to-many relationships into bridge tables.
//!
//! Suggestions are only proposals: the app shows them with their evidence
//! and adds one only when the user accepts it. No number is attached to
//! them; [`Confidence`] says which rule applied:
//!
//! * **High**: the column names the table and its key (`customer_id` →
//!   `customers.id`), or all columns of a composite key are there by name;
//!   the same type, the same schema and one candidate.
//! * **Medium**: as above with another but compatible type, another key name
//!   or another schema; or the column has the name of a key that says more
//!   than `id`.
//! * **Low**: several candidates, a parent without a primary key, or a row
//!   that refers to its own table.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::time::Duration;

use hds_connectors::{ColumnMeta, Connector, ConnectorError, ConnectorResult, RowSink};
use serde::{Deserialize, Serialize};

use crate::layout::{CARD_WIDTH, GAP_X};
use crate::model::{
    Cardinality, Column, ColumnPair, DataModel, Entity, EntityRole, Origin, Point, RefAction,
    Relationship,
};
use crate::types::{self, Kind};

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Confidence {
    High,
    Medium,
    Low,
}

/// Why a relationship is suggested, or why not more firmly.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Evidence {
    ColumnNamesTable,
    SameNameAsKey,
    CompositeKeyMatch,
    /// `parent_id`: the table refers to itself.
    NamesParentRow,
    ExactType,
    CompatibleType,
    SameSchema,
    /// So many tables fit.
    SeveralCandidates(usize),
    /// The parent has no primary key, only a unique column.
    ParentKeyIsUniqueOnly,
}

impl Evidence {
    /// For the user.
    pub fn sentence(self) -> String {
        match self {
            Evidence::ColumnNamesTable => "The column is named after the table.".into(),
            Evidence::SameNameAsKey => "The column has the name of the table's key.".into(),
            Evidence::CompositeKeyMatch => {
                "All columns of the table's key are there by name.".into()
            }
            Evidence::NamesParentRow => "The column names a parent row of the same table.".into(),
            Evidence::ExactType => "The types are the same.".into(),
            Evidence::CompatibleType => "The types differ, but can be compared.".into(),
            Evidence::SameSchema => "Both tables are in the same schema.".into(),
            Evidence::SeveralCandidates(n) => format!("{n} tables fit the column."),
            Evidence::ParentKeyIsUniqueOnly => {
                "The table has no primary key, only a unique column.".into()
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Suggestion {
    pub parent: String,
    pub child: String,
    pub columns: Vec<ColumnPair>,
    pub cardinality: Cardinality,
    /// A row of the child can have no parent: the foreign key allows NULL.
    pub child_optional: bool,
    pub confidence: Confidence,
    pub evidence: Vec<Evidence>,
}

impl Suggestion {
    /// The relationship to add when the user accepts it.
    pub fn relationship(&self, id: impl Into<String>) -> Relationship {
        Relationship {
            cardinality: self.cardinality,
            columns: self.columns.clone(),
            origin: Origin::Suggested,
            ..Relationship::new(id, &self.parent, &self.child)
        }
    }
}

/// Key names too common to mean anything in another table.
const GENERIC: [&str; 6] = ["id", "code", "name", "type", "status", "key"];

fn is_generic(name: &str) -> bool {
    GENERIC.contains(&name.to_lowercase().as_str())
}

/// The singular of an English table name, in lower case.
pub fn singular(name: &str) -> String {
    let n = name.to_lowercase();
    if let Some(stem) = n.strip_suffix("ies") {
        format!("{stem}y")
    } else if n.ends_with("sses")
        || n.ends_with("xes")
        || n.ends_with("ches")
        || n.ends_with("shes")
    {
        n[..n.len() - 2].to_string()
    } else if let Some(stem) = n
        .strip_suffix('s')
        .filter(|s| !s.ends_with('s') && !s.ends_with('u'))
    {
        stem.to_string()
    } else {
        n
    }
}

/// The table a column name points at: `customer_id`, `customerId` and
/// `customerid` all name `customer`.
fn referenced_stem(column: &str) -> Option<String> {
    let lower = column.to_lowercase();
    let stem = lower
        .strip_suffix("_id")
        .or_else(|| column.strip_suffix("Id").and_then(|s| lower.get(..s.len())))
        .or_else(|| lower.strip_suffix("id").filter(|s| s.len() >= 3))?;
    let stem = stem.trim_end_matches('_');
    (!stem.is_empty()).then(|| stem.to_string())
}

/// A name without its underscores, in lower case.
fn joined(name: &str) -> String {
    name.to_lowercase().replace('_', "")
}

/// A table that a column can refer to, and its key.
#[derive(Clone, Copy)]
struct Parent<'a> {
    e: &'a Entity,
    key: &'a Column,
    unique_only: bool,
}

/// How a column's name fits a parent, best first.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Fit {
    /// `customer_id` → `customers.id`
    TableAndKey,
    /// `customer_id` → `customers.nr`
    Table,
    /// `sku` → `products.sku`
    KeyName,
}

pub fn suggest_relationships(model: &DataModel) -> Vec<Suggestion> {
    let related: HashSet<(&str, &str)> = model
        .relationships
        .iter()
        .flat_map(|r| {
            r.columns
                .iter()
                .map(|p| (r.child.as_str(), p.child.as_str()))
        })
        .collect();
    let mut out = Vec::new();

    // Parents by what a column that refers to them can be called.
    let mut by_name: HashMap<String, Vec<(Fit, Parent<'_>)>> = HashMap::new();
    let mut by_table: HashMap<String, Vec<Parent<'_>>> = HashMap::new();
    let mut composite: HashMap<String, Vec<&Entity>> = HashMap::new();
    for e in &model.entities {
        let (keys, unique_only) = match e.primary_key().as_slice() {
            [key] => (vec![*key], false),
            [] => (e.columns.iter().filter(|c| c.unique).collect(), true),
            key => {
                if let Some(c) = key.iter().find(|c| !is_generic(&c.name)) {
                    composite.entry(c.name.to_lowercase()).or_default().push(e);
                }
                continue;
            }
        };
        let table = joined(&e.name);
        let stem = joined(&singular(&e.name));
        let mut stems = vec![stem];
        if !stems.contains(&table) {
            stems.push(table);
        }
        for key in keys {
            let parent = Parent {
                e,
                key,
                unique_only,
            };
            let name = joined(&key.name);
            let mut names: Vec<(String, Fit)> = Vec::new();
            for stem in &stems {
                names.push((format!("{stem}{name}"), Fit::TableAndKey));
                if !unique_only {
                    by_table.entry(stem.clone()).or_default().push(parent);
                }
            }
            let own = stems
                .iter()
                .any(|s| name.starts_with(s.as_str()) && name != *s);
            if own {
                names.push((name, Fit::TableAndKey));
            } else if !is_generic(&key.name) {
                names.push((name, Fit::KeyName));
            }
            for (name, fit) in names {
                by_name.entry(name).or_default().push((fit, parent));
            }
        }
    }

    for child in &model.entities {
        let child_key = child.primary_key();
        for c in &child.columns {
            if c.expression.is_some() || related.contains(&(child.id.as_str(), c.id.as_str())) {
                continue;
            }
            if let Some(s) = own_table(child, c) {
                out.push(s);
                continue;
            }
            let name = joined(&c.name);
            // `customers.customer_id` is a key and refers to nothing.
            let own_key = matches!(child_key.as_slice(), [key] if key.id == c.id)
                && [singular(&child.name), child.name.clone()]
                    .iter()
                    .any(|t| name.starts_with(&joined(t)));
            if own_key {
                continue;
            }
            let mut fits: Vec<(Fit, Parent<'_>)> = by_name.get(&name).cloned().unwrap_or_default();
            // `paid` names no table `pa`.
            let split = c.name.contains('_') || c.name.chars().any(char::is_uppercase);
            fits.retain(|(fit, p)| {
                *fit == Fit::KeyName
                    || split
                    || singular(&p.e.name).chars().count() >= 3
                    || c.name.eq_ignore_ascii_case(&p.key.name)
            });
            if let Some(stem) = referenced_stem(&c.name) {
                let tables = by_table.get(&joined(&stem)).into_iter().flatten();
                fits.extend(tables.map(|p| (Fit::Table, *p)));
            }
            out.extend(best(child, c, fits));
        }
    }

    for child in &model.entities {
        let mut seen: HashSet<&str> = HashSet::new();
        for c in &child.columns {
            for parent in composite.get(&c.name.to_lowercase()).into_iter().flatten() {
                if parent.id != child.id && seen.insert(&parent.id) {
                    out.extend(whole_key(model, parent, child));
                }
            }
        }
    }

    once(&mut out);
    out.sort_by_key(|s| s.confidence);
    out
}

/// Whether two columns can be joined, and whether their types are equal.
fn type_evidence(child: &Column, key: &Column) -> Option<Evidence> {
    if Kind::of_column(child) == Kind::of_column(key) {
        Some(Evidence::ExactType)
    } else {
        types::compatible_columns(child, key).then_some(Evidence::CompatibleType)
    }
}

fn same_schema(a: &Entity, b: &Entity) -> bool {
    let schema = |e: &Entity| e.schema.as_deref().unwrap_or_default().to_lowercase();
    schema(a) == schema(b)
}

fn suggestion(
    parent: &Entity,
    child: &Entity,
    columns: &[(&Column, &Column)],
    confidence: Confidence,
    evidence: Vec<Evidence>,
) -> Suggestion {
    let mut ids: Vec<&str> = columns.iter().map(|(_, c)| c.id.as_str()).collect();
    ids.sort_unstable();
    Suggestion {
        parent: parent.id.clone(),
        child: child.id.clone(),
        columns: columns
            .iter()
            .map(|(p, c)| ColumnPair {
                parent: p.id.clone(),
                child: c.id.clone(),
            })
            .collect(),
        cardinality: if child.key_sets().contains(&ids) {
            Cardinality::OneToOne
        } else {
            Cardinality::OneToMany
        },
        child_optional: columns.iter().any(|(_, c)| c.nullable),
        confidence,
        evidence,
    }
}

/// `parent_id`, `parent_<key>`
fn own_table(e: &Entity, c: &Column) -> Option<Suggestion> {
    let pk = e.primary_key();
    let [key] = pk.as_slice() else {
        return None;
    };
    let name = joined(&c.name);
    if key.id == c.id || !(name == "parentid" || name == format!("parent{}", joined(&key.name))) {
        return None;
    }
    let kind = type_evidence(c, key)?;
    let evidence = vec![Evidence::NamesParentRow, kind];
    Some(suggestion(e, e, &[(*key, c)], Confidence::Low, evidence))
}

/// The suggestions for one column: those of its best fit.
fn best(child: &Entity, c: &Column, fits: Vec<(Fit, Parent<'_>)>) -> Vec<Suggestion> {
    let mut fits: Vec<(Fit, Parent<'_>, Evidence)> = fits
        .into_iter()
        .filter(|(_, p)| p.e.id != child.id)
        .filter_map(|(fit, p)| Some((fit, p, type_evidence(c, p.key)?)))
        .collect();
    // Tables of the child's own schema win over others.
    if fits.iter().any(|(_, p, _)| same_schema(p.e, child)) {
        fits.retain(|(_, p, _)| same_schema(p.e, child));
    }
    fits.sort_by_key(|(fit, ..)| *fit);
    let Some(&(first, ..)) = fits.first() else {
        return Vec::new();
    };
    let mut seen = HashSet::new();
    fits.retain(|(fit, p, _)| *fit == first && seen.insert(p.key.id.as_str()));
    let several = fits.len();
    let suggestions = fits.into_iter().map(|(fit, p, kind)| {
        let mut evidence = vec![match fit {
            Fit::TableAndKey | Fit::Table => Evidence::ColumnNamesTable,
            Fit::KeyName => Evidence::SameNameAsKey,
        }];
        evidence.push(kind);
        let near = same_schema(p.e, child);
        if near {
            evidence.push(Evidence::SameSchema);
        }
        let mut confidence = match (fit, kind) {
            (Fit::TableAndKey, Evidence::ExactType) if near => Confidence::High,
            _ => Confidence::Medium,
        };
        if several > 1 {
            evidence.push(Evidence::SeveralCandidates(several));
            confidence = Confidence::Low;
        }
        if p.unique_only {
            evidence.push(Evidence::ParentKeyIsUniqueOnly);
            confidence = Confidence::Low;
        }
        suggestion(p.e, child, &[(p.key, c)], confidence, evidence)
    });
    suggestions.collect()
}

/// A composite key whose columns all are in `child` by name.
fn whole_key(model: &DataModel, parent: &Entity, child: &Entity) -> Option<Suggestion> {
    let mut columns = Vec::new();
    let mut exact = true;
    for key in parent.primary_key() {
        let c = child
            .column_by_name(&key.name)
            .filter(|c| c.expression.is_none())?;
        exact &= type_evidence(c, key)? == Evidence::ExactType;
        columns.push((key, c));
    }
    let known = model.relationships.iter().any(|r| {
        r.child == child.id
            && r.parent == parent.id
            && columns
                .iter()
                .all(|(_, c)| r.columns.iter().any(|p| p.child == c.id))
    });
    if known {
        return None;
    }
    let near = same_schema(parent, child);
    let mut evidence = vec![
        Evidence::CompositeKeyMatch,
        if exact {
            Evidence::ExactType
        } else {
            Evidence::CompatibleType
        },
    ];
    if near {
        evidence.push(Evidence::SameSchema);
    }
    let confidence = if exact && near {
        Confidence::High
    } else {
        Confidence::Medium
    };
    Some(suggestion(parent, child, &columns, confidence, evidence))
}

/// Two tables with the same key suggest each other; keep the better of the
/// two, or the first.
fn once(suggestions: &mut Vec<Suggestion>) {
    let side = |s: &Suggestion, turned: bool| {
        let mut ids: Vec<(String, String)> = s
            .columns
            .iter()
            .map(|p| {
                if turned {
                    (p.child.clone(), p.parent.clone())
                } else {
                    (p.parent.clone(), p.child.clone())
                }
            })
            .collect();
        ids.sort();
        ids
    };
    let index: HashMap<_, usize> = suggestions
        .iter()
        .enumerate()
        .map(|(i, s)| (side(s, false), i))
        .collect();
    let drop: HashSet<usize> = suggestions
        .iter()
        .enumerate()
        .filter(|(i, s)| {
            index.get(&side(s, true)).is_some_and(|&other| {
                other != *i && (suggestions[other].confidence, other) < (s.confidence, *i)
            })
        })
        .map(|(i, _)| i)
        .collect();
    let mut i = 0;
    suggestions.retain(|_| {
        i += 1;
        !drop.contains(&(i - 1))
    });
}

/// Tables that look like bridges and have no such role yet: the primary key
/// is two foreign keys.
pub fn bridge_candidates(model: &DataModel) -> Vec<String> {
    let mut keys: HashMap<&str, Vec<&Relationship>> = HashMap::new();
    for r in &model.relationships {
        if r.cardinality != Cardinality::ManyToMany {
            keys.entry(&r.child).or_default().push(r);
        }
    }
    model
        .entities
        .iter()
        .filter(|e| e.role == EntityRole::Table)
        .filter(|e| {
            let pk: HashSet<&str> = e.primary_key().iter().map(|c| c.id.as_str()).collect();
            let parts: Vec<HashSet<&str>> = keys
                .get(e.id.as_str())
                .into_iter()
                .flatten()
                .map(|r| r.columns.iter().map(|p| p.child.as_str()).collect())
                .filter(|ids: &HashSet<&str>| !ids.is_empty() && ids.is_subset(&pk))
                .collect();
            matches!(parts.as_slice(), [a, b] if a.is_disjoint(b) && a.len() + b.len() == pk.len())
        })
        .map(|e| e.id.clone())
        .collect()
}

// ---- the data ----------------------------------------------------------------------------

/// How long a check may take when the connection sets no limit.
const CHECK_TIMEOUT_SECS: u32 = 30;

/// What a sample of the child's rows says about a suggestion.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct DataCheck {
    /// Rows with a value that were looked at.
    pub sampled: u64,
    /// Those whose value is in the parent.
    pub matched: u64,
    /// Different values among them.
    pub distinct: u64,
}

impl DataCheck {
    /// The confidence after the check. Values without a parent lower it; a
    /// match raises nothing, since a sample proves no constraint.
    pub fn confidence(&self, before: Confidence) -> Confidence {
        if self.matched < self.sampled {
            Confidence::Low
        } else {
            before
        }
    }
}

struct FirstRow(Vec<Option<String>>);

impl RowSink for FirstRow {
    fn columns(&mut self, _: &[ColumnMeta]) -> ConnectorResult<()> {
        Ok(())
    }
    fn row(&mut self, row: &[Option<String>]) -> ConnectorResult<()> {
        if self.0.is_empty() {
            self.0 = row.to_vec();
        }
        Ok(())
    }
}

/// Look up the first `sample` values of the suggested foreign key in the
/// parent. Reads only. Ends with an error after `timeout_secs`, the limit of
/// the connection (0, none, is 30 seconds here).
pub fn check_relationship_data(
    conn: &mut dyn Connector,
    database: &str,
    model: &DataModel,
    s: &Suggestion,
    sample: usize,
    timeout_secs: u32,
) -> ConnectorResult<DataCheck> {
    let driver = conn.driver();
    if !driver.modeling.import_tested {
        return Err(ConnectorError::Unsupported(format!(
            "this check was not tested on {}",
            driver.label()
        )));
    }
    let [pair] = s.columns.as_slice() else {
        return Err(ConnectorError::Unsupported(
            "only keys of one column can be checked against the data".into(),
        ));
    };
    let side = |entity: &str, column: &str| {
        let e = model.entity(entity)?;
        Some((e, e.column(column)?))
    };
    let (Some((parent, key)), Some((child, fk))) =
        (side(&s.parent, &pair.parent), side(&s.child, &pair.child))
    else {
        return Err(ConnectorError::Query(
            "the suggestion refers to a table that is no longer in the model".into(),
        ));
    };
    let sql = driver.sql();
    let schemas = conn.capabilities().schemas;
    let table = |e: &Entity| match e.schema.as_deref().filter(|s| !s.is_empty()) {
        // There a schema is a database.
        Some(s) if !schemas && model.dialect.profile().schemas => sql.table(s, "", &e.name),
        s => sql.table(database, s.unwrap_or_default(), &e.name),
    };
    let fk = sql.ident(&fk.name);
    let sampled = sql.select_top(
        &format!("{fk} AS v"),
        &format!("FROM {} WHERE {fk} IS NOT NULL", table(child)),
        sample.max(1),
    );
    let query = format!(
        "SELECT count(*), sum(hit), count(DISTINCT v) FROM (\
         SELECT c.v AS v, CASE WHEN EXISTS (SELECT 1 FROM {} p WHERE p.{} = c.v) THEN 1 ELSE 0 END AS hit \
         FROM ({sampled}) c) x",
        table(parent),
        sql.ident(&key.name),
    );
    let limit = match timeout_secs {
        0 => CHECK_TIMEOUT_SECS,
        n => n,
    };
    let row = within(conn, limit, |conn| {
        let mut row = FirstRow(Vec::new());
        conn.stream_query_read_only(Some(database), &query, &mut row)?;
        Ok(row.0)
    })?;
    // sum() gives a decimal number on some engines, and NULL for no rows.
    let number = |n: usize| {
        let text = row.get(n).cloned().flatten().unwrap_or_default();
        text.parse::<f64>().unwrap_or_default() as u64
    };
    Ok(DataCheck {
        sampled: number(0),
        matched: number(1),
        distinct: number(2),
    })
}

/// Run `f` and cancel it on the server after `limit` seconds.
fn within<T>(
    conn: &mut dyn Connector,
    limit: u32,
    f: impl FnOnce(&mut dyn Connector) -> ConnectorResult<T>,
) -> ConnectorResult<T> {
    let cancel = conn.cancel_handle();
    let late = Arc::new(AtomicBool::new(false));
    let (done, wait) = mpsc::channel::<()>();
    let watch = {
        let late = late.clone();
        std::thread::spawn(move || {
            if wait.recv_timeout(Duration::from_secs(limit.into()))
                == Err(mpsc::RecvTimeoutError::Timeout)
            {
                late.store(true, Ordering::SeqCst);
                // The query's own error tells how it ended.
                let _ = cancel.cancel();
            }
        })
    };
    let result = f(conn);
    drop(done);
    // It only waits or cancels, and cannot panic.
    let _ = watch.join();
    // Some engines end a cancelled statement without an error.
    if late.load(Ordering::SeqCst) {
        return Err(ConnectorError::Timeout(limit));
    }
    result
}

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum BridgeError {
    #[error("the relationship does not exist or is not many-to-many")]
    NotManyToMany,
    #[error("{0} has no primary key, so a bridge table cannot reference it")]
    NoPrimaryKey(String),
}

/// Replace many-to-many relationship `rel_id` with a bridge table holding the
/// keys of both sides and two one-to-many relationships into it.
pub fn resolve_many_to_many(model: &mut DataModel, rel_id: &str) -> Result<String, BridgeError> {
    let rel = model
        .relationships
        .iter()
        .find(|r| r.id == rel_id && r.cardinality == Cardinality::ManyToMany)
        .cloned()
        .ok_or(BridgeError::NotManyToMany)?;
    let a = model
        .entity(&rel.parent)
        .cloned()
        .ok_or(BridgeError::NotManyToMany)?;
    let b = model
        .entity(&rel.child)
        .cloned()
        .ok_or(BridgeError::NotManyToMany)?;
    for e in [&a, &b] {
        if e.primary_key().is_empty() {
            return Err(BridgeError::NoPrimaryKey(e.name.clone()));
        }
    }
    let bridge_id = model.fresh_id("e");
    let mut bridge = Entity {
        schema: a.schema.clone(),
        role: EntityRole::Bridge,
        description: format!("Bridge between {} and {}", a.name, b.name),
        position: Point {
            x: (a.position.x + b.position.x) / 2.0,
            y: a.position.y.max(b.position.y) + CARD_WIDTH / 2.0 + GAP_X,
        },
        ..Entity::new(
            bridge_id.clone(),
            unique_name(model, &format!("{}_{}", a.name, b.name)),
        )
    };
    let on_delete = [RefAction::Cascade]
        .into_iter()
        .find(|a| model.dialect.profile().on_delete.contains(a))
        .unwrap_or_default();
    let mut rels = Vec::new();
    for side in [&a, &b] {
        let mut pairs = Vec::new();
        for key in side.primary_key() {
            let id = format!("{bridge_id}c{}", bridge.columns.len() + 1);
            let mut name = format!("{}_{}", singular(&side.name), key.name);
            if bridge
                .columns
                .iter()
                .any(|c| c.name.eq_ignore_ascii_case(&name))
            {
                name = format!("{}_{}", side.name, key.name);
            }
            bridge.columns.push(Column {
                primary_key: true,
                nullable: false,
                native: key.native,
                collation: key.collation.clone(),
                ..Column::new(id.clone(), name, key.data_type.clone())
            });
            pairs.push(ColumnPair {
                parent: key.id.clone(),
                child: id,
            });
        }
        rels.push(Relationship {
            columns: pairs,
            on_delete,
            ..Relationship::new("", &side.id, &bridge_id)
        });
    }
    model.relationships.retain(|r| r.id != rel_id);
    model.entities.push(bridge);
    for mut r in rels {
        r.id = model.fresh_id("r");
        model.relationships.push(r);
    }
    Ok(bridge_id)
}

fn unique_name(model: &DataModel, base: &str) -> String {
    let mut name = base.to_string();
    let mut n = 2;
    while model
        .entities
        .iter()
        .any(|e| e.name.eq_ignore_ascii_case(&name))
    {
        name = format!("{base}_{n}");
        n += 1;
    }
    name
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::*;
    use crate::tests_support::shop;

    #[test]
    fn suggests_references_by_name_and_skips_existing_ones() {
        let mut m = shop();
        assert!(suggest_relationships(&m).is_empty(), "already related");
        m.relationships.clear();
        let s = suggest_relationships(&m);
        assert_eq!(s.len(), 1);
        assert_eq!(
            (s[0].parent.as_str(), s[0].columns[0].child.as_str()),
            ("e1", "c4")
        );
        assert_eq!(s[0].cardinality, Cardinality::OneToMany);
        assert_eq!(s[0].confidence, Confidence::High);
        assert!(s[0].child_optional);
        assert_eq!(s[0].relationship("r").origin, Origin::Suggested);

        // Type mismatches are not proposed.
        m.entities[1].columns[1].data_type = "text".into();
        assert!(suggest_relationships(&m).is_empty());
    }

    #[test]
    fn stems() {
        assert_eq!(referenced_stem("customer_id").as_deref(), Some("customer"));
        assert_eq!(referenced_stem("customerId").as_deref(), Some("customer"));
        assert_eq!(referenced_stem("id"), None);
        assert_eq!(singular("categories"), "category");
        assert_eq!(singular("addresses"), "address");
        assert_eq!(singular("status"), "status");
    }

    #[test]
    fn many_to_many_becomes_a_bridge_with_a_composite_key() {
        let mut m = shop();
        m.relationships[0].cardinality = Cardinality::ManyToMany;
        m.relationships[0].columns.clear();
        let id = resolve_many_to_many(&mut m, "r1").expect("bridge");
        let bridge = m.entity(&id).expect("bridge entity");
        assert_eq!(bridge.name, "customers_orders");
        assert_eq!(bridge.role, EntityRole::Bridge);
        let names: Vec<_> = bridge.columns.iter().map(|c| c.name.as_str()).collect();
        assert_eq!(names, ["customer_id", "order_id"]);
        assert!(bridge.columns.iter().all(|c| c.primary_key && !c.nullable));
        assert_eq!(m.relationships.len(), 2);
        assert!(
            m.relationships
                .iter()
                .all(|r| r.child == id && r.cardinality == Cardinality::OneToMany)
        );
        assert!(
            crate::validate::validate(&m).is_empty(),
            "{:?}",
            crate::validate::validate(&m)
        );
        assert!(crate::ddl::generate(&m).is_ok());

        assert_eq!(
            resolve_many_to_many(&mut m, "r1"),
            Err(BridgeError::NotManyToMany)
        );
    }

    /// `name: columns`, the first the primary key unless it is `-`; `a+b` is
    /// a composite one. All columns are integers.
    fn model(tables: &[(&str, &str)]) -> DataModel {
        let mut m = DataModel::new("m", "m", Dialect::Postgres);
        for (name, columns) in tables {
            let (schema, table) = name.split_once('.').unwrap_or(("s", name));
            let mut columns = columns.split(' ');
            let key: Vec<&str> = columns.next().expect("key").split('+').collect();
            let mut e = Entity {
                schema: Some(schema.into()),
                ..Entity::new(*name, table)
            };
            for c in key.iter().copied().filter(|c| *c != "-") {
                e.columns.push(Column {
                    primary_key: true,
                    nullable: false,
                    ..Column::new(format!("{name}/{c}"), c, "integer")
                });
            }
            e.columns
                .extend(columns.map(|c| Column::new(format!("{name}/{c}"), c, "integer")));
            m.entities.push(e);
        }
        m
    }

    /// `child/columns → parent (confidence)`
    fn found(m: &DataModel) -> Vec<String> {
        suggest_relationships(m)
            .iter()
            .map(|s| {
                let columns: Vec<&str> = s.columns.iter().map(|p| p.child.as_str()).collect();
                format!("{} → {} {:?}", columns.join("+"), s.parent, s.confidence)
            })
            .collect()
    }

    #[test]
    fn confidence_follows_the_rules() {
        use Confidence::*;
        // Names of the table and its key, in every spelling.
        let m = model(&[
            ("customers", "id"),
            ("a", "id customer_id"),
            ("b", "id customerId"),
            ("c", "id customerid"),
            ("products", "sku"),
            ("d", "id product_sku sku product_id"),
        ]);
        assert_eq!(
            found(&m),
            [
                "a/customer_id → customers High",
                "b/customerId → customers High",
                "c/customerid → customers High",
                "d/product_sku → products High",
                "d/sku → products Medium",
                "d/product_id → products Medium",
            ]
        );
        // Another type or schema.
        let mut m = model(&[("customers", "id"), ("a", "id customer_id")]);
        m.entities[1].columns[1].data_type = "bigint".into();
        let s = &suggest_relationships(&m)[0];
        assert_eq!(s.confidence, Medium);
        assert!(s.evidence.contains(&Evidence::CompatibleType));
        let m = model(&[("crm.customers", "id"), ("a", "id customer_id")]);
        let s = &suggest_relationships(&m)[0];
        assert_eq!(s.confidence, Medium);
        assert!(!s.evidence.contains(&Evidence::SameSchema));
        // The own schema wins; two others are several candidates.
        let tables = [
            ("x.customers", "id"),
            ("y.customers", "id"),
            ("s.customers", "id"),
            ("a", "id customer_id"),
        ];
        assert_eq!(found(&model(&tables)), ["a/customer_id → s.customers High"]);
        let without: Vec<_> = tables
            .iter()
            .filter(|t| t.0 != "s.customers")
            .copied()
            .collect();
        let m = model(&without);
        let several = suggest_relationships(&m);
        assert_eq!(several.len(), 2);
        assert!(several.iter().all(|s| {
            s.confidence == Low && s.evidence.contains(&Evidence::SeveralCandidates(2))
        }));
        // A unique column stands in for a missing key.
        let mut m = model(&[("customers", "- nr"), ("a", "id customer_nr")]);
        m.entities[0].columns[0].unique = true;
        let s = &suggest_relationships(&m)[0];
        assert_eq!(s.confidence, Low);
        assert!(s.evidence.contains(&Evidence::ParentKeyIsUniqueOnly));
        for e in &s.evidence {
            assert!(e.sentence().ends_with('.'));
        }
    }

    #[test]
    fn generic_names_and_own_keys_suggest_nothing() {
        for tables in [
            &[("a", "id"), ("b", "id")][..],
            &[("types", "code"), ("b", "id code")],
            &[("orders", "order_id"), ("customers", "customer_id")],
            &[("pa", "id"), ("b", "id paid")],
            &[("a", "id parent_id2")],
        ] {
            let found = found(&model(tables));
            assert!(found.is_empty(), "{tables:?}: {found:?}");
        }
        assert_eq!(
            found(&model(&[
                ("nodes", "id parent_id"),
                ("tags", "tag_id parent_tag_id")
            ])),
            [
                "nodes/parent_id → nodes Low",
                "tags/parent_tag_id → tags Low"
            ]
        );
    }

    #[test]
    fn tables_with_one_key_are_related_once() {
        // The key names its own table: the other one refers to it.
        let m = model(&[("profiles", "customer_id"), ("customers", "customer_id")]);
        let s = suggest_relationships(&m);
        assert_eq!(found(&m), ["profiles/customer_id → customers High"]);
        assert_eq!(s[0].cardinality, Cardinality::OneToOne);
        // Neither does: the first is the parent, once.
        let m = model(&[("a", "nr"), ("b", "nr")]);
        assert_eq!(found(&m).len(), 1, "{:?}", found(&m));
    }

    #[test]
    fn composite_keys_match_by_all_their_columns() {
        let mut m = model(&[
            ("lines", "order_nr+line_nr"),
            ("parcels", "id order_nr line_nr"),
            ("notes", "id line_nr"),
        ]);
        let s = suggest_relationships(&m);
        assert_eq!(found(&m), ["parcels/order_nr+parcels/line_nr → lines High"]);
        assert_eq!(s[0].evidence[0], Evidence::CompositeKeyMatch);
        m.relationships.push(s[0].relationship("r1"));
        assert!(found(&m).is_empty(), "already related");
    }

    #[test]
    fn bridge_tables_are_recognised() {
        let mut m = model(&[
            ("orders", "id"),
            ("products", "id"),
            ("lines", "order_id+product_id qty"),
        ]);
        assert!(bridge_candidates(&m).is_empty(), "no foreign keys yet");
        for (n, s) in suggest_relationships(&m).iter().enumerate() {
            m.relationships.push(s.relationship(format!("r{n}")));
        }
        assert_eq!(bridge_candidates(&m), ["lines"]);
        m.entities[2].role = EntityRole::Bridge;
        assert!(bridge_candidates(&m).is_empty());
    }

    /// HDS-160: DuckDB refuses `ON DELETE CASCADE`, which a bridge had
    /// there too.
    #[test]
    fn a_bridge_uses_the_actions_of_its_dialect_and_exact_types() {
        let mut m = shop();
        m.dialect = Dialect::Duckdb;
        m.entities[0].columns[0].data_type = "HUGEINT".into();
        m.entities[0].columns[0].native = Some(Dialect::Duckdb);
        m.relationships[0].cardinality = Cardinality::ManyToMany;
        m.relationships[0].columns.clear();
        let id = resolve_many_to_many(&mut m, "r1").expect("bridge");
        let bridge = m.entity(&id).expect("bridge entity");
        assert_eq!(bridge.columns[0].native, Some(Dialect::Duckdb));
        let ddl = crate::ddl::generate(&m).expect("valid on DuckDB");
        assert!(ddl.contains("\"customer_id\" HUGEINT"), "{ddl}");
    }

    #[test]
    fn unmatched_rows_lower_the_confidence() {
        let check = |matched| DataCheck {
            sampled: 10,
            matched,
            distinct: 3,
        };
        assert_eq!(check(10).confidence(Confidence::Medium), Confidence::Medium);
        assert_eq!(check(9).confidence(Confidence::High), Confidence::Low);
    }
}
