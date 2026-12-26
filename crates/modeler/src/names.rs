//! Names for the keys, checks and indexes of generated DDL.

use std::collections::{HashMap, HashSet};

use crate::ddl::fk_relationships;
use crate::dialect::NameLimit;
use crate::model::{DataModel, Dialect, Entity};

/// Hands out names that are used once in their scope and that the dialect
/// accepts: too long ones are cut, taken ones get `_2`, `_3`.
#[derive(Default)]
struct NameAllocator {
    limit: Option<NameLimit>,
    taken: HashSet<(String, String)>,
}

impl NameAllocator {
    /// Whether `name` was free in all `scopes`; it is taken from now on.
    fn reserve(&mut self, scopes: &[String], name: &str) -> bool {
        let key = |s: &String| (s.clone(), name.to_lowercase());
        let free = !scopes.iter().any(|s| self.taken.contains(&key(s)));
        self.taken.extend(scopes.iter().map(key));
        free
    }

    fn take(&mut self, scopes: &[String], wanted: &str) -> String {
        let cut = |suffix: &str| match self.limit {
            Some(l) => format!("{}{suffix}", l.cut(wanted, suffix.len())),
            None => format!("{wanted}{suffix}"),
        };
        let mut name = cut("");
        let mut n = 2;
        while scopes
            .iter()
            .any(|s| self.taken.contains(&(s.clone(), name.to_lowercase())))
        {
            name = cut(&format!("_{n}"));
            n += 1;
        }
        self.reserve(scopes, &name);
        name
    }
}

#[derive(Clone, Copy)]
enum Named {
    /// Foreign keys and checks.
    Constraint,
    /// Unique keys and indexes: an index stands behind both.
    Index,
}

/// Where a name must be unique.
fn scopes(d: Dialect, what: Named, e: &Entity) -> Vec<String> {
    let schema = e.schema.as_deref().unwrap_or_default().to_lowercase();
    let table = format!("table {schema}.{}", e.name.to_lowercase());
    match (d, what) {
        // Tables and indexes share their names; other constraints are
        // named within their table, unique keys too.
        (Dialect::Postgres | Dialect::Duckdb, Named::Index) => {
            vec![format!("relations {schema}"), table]
        }
        (Dialect::Postgres | Dialect::Duckdb, Named::Constraint) => vec![table],
        (Dialect::Mysql, Named::Constraint) => vec![format!("constraints {schema}")],
        (Dialect::Mysql, Named::Index) => vec![table],
        (Dialect::Sqlite, Named::Index) => vec!["relations ".into()],
        (Dialect::Sqlite, Named::Constraint) => vec![table],
    }
}

/// The names in a model's DDL.
pub(crate) struct Names {
    /// By relationship id.
    foreign_keys: HashMap<String, String>,
    /// By table id, in the order of the table's lists. Empty: not named.
    uniques: HashMap<String, Vec<String>>,
    checks: HashMap<String, Vec<String>>,
    indexes: HashMap<String, Vec<String>>,
}

impl Names {
    /// Names the model gives are kept (made unique and cut where the
    /// database would refuse them). Those made here also avoid the ones that
    /// `live` has.
    pub(crate) fn new(model: &DataModel, live: Option<&DataModel>) -> Self {
        let d = model.dialect;
        let mut names = NameAllocator {
            limit: d.profile().max_name,
            ..Default::default()
        };
        let by_id = |m: &'_ DataModel| -> HashMap<String, usize> {
            let ids = m.entities.iter().enumerate();
            ids.map(|(i, e)| (e.id.clone(), i)).collect()
        };
        for m in std::iter::once(model).chain(live) {
            for e in &m.entities {
                // Only where tables share their scope with indexes.
                if let [relations, ..] = scopes(d, Named::Index, e).as_slice()
                    && relations.starts_with("relations")
                {
                    names.reserve(std::slice::from_ref(relations), &e.name);
                }
            }
        }
        let mut out = Self {
            foreign_keys: HashMap::new(),
            uniques: HashMap::new(),
            checks: HashMap::new(),
            indexes: HashMap::new(),
        };
        let given = |names: &mut NameAllocator, what, e: &Entity, name: &str| match name.trim() {
            "" => String::new(),
            name => names.take(&scopes(d, what, e), name),
        };
        for e in &model.entities {
            let uniques = e.uniques.iter().map(|u| &u.name);
            let uniques = uniques.map(|n| given(&mut names, Named::Index, e, n));
            out.uniques.insert(e.id.clone(), uniques.collect());
            let checks = e.checks.iter().map(|c| &c.name);
            let checks = checks.map(|n| given(&mut names, Named::Constraint, e, n));
            out.checks.insert(e.id.clone(), checks.collect());
            let indexes = e.indexes.iter().map(|i| &i.name);
            let indexes = indexes.map(|n| given(&mut names, Named::Index, e, n));
            out.indexes.insert(e.id.clone(), indexes.collect());
        }
        let ids = by_id(model);
        for r in fk_relationships(model).filter(|r| !r.name.trim().is_empty()) {
            if let Some(&child) = ids.get(&r.child) {
                let e = &model.entities[child];
                let name = given(&mut names, Named::Constraint, e, &r.name);
                out.foreign_keys.insert(r.id.clone(), name);
            }
        }
        if let Some(live) = live {
            let ids = by_id(live);
            for r in fk_relationships(live) {
                if let Some(&child) = ids.get(&r.child) {
                    let e = &live.entities[child];
                    names.reserve(&scopes(d, Named::Constraint, e), r.name.trim());
                }
            }
            for e in &live.entities {
                for name in e.uniques.iter().map(|u| &u.name) {
                    names.reserve(&scopes(d, Named::Index, e), name);
                }
                for name in e.indexes.iter().map(|i| &i.name) {
                    names.reserve(&scopes(d, Named::Index, e), name);
                }
                for name in e.checks.iter().map(|c| &c.name) {
                    names.reserve(&scopes(d, Named::Constraint, e), name);
                }
            }
        }
        for e in &model.entities {
            for (n, index) in e.indexes.iter().enumerate() {
                let Some(slot) = out.indexes.get_mut(&e.id).and_then(|v| v.get_mut(n)) else {
                    continue;
                };
                if slot.is_empty() {
                    let columns = index.columns.iter().filter_map(|id| e.column(id));
                    let columns: Vec<&str> = columns.map(|c| c.name.as_str()).collect();
                    let wanted = format!("ix_{}_{}", e.name, columns.join("_"));
                    *slot = names.take(&scopes(d, Named::Index, e), &wanted);
                }
            }
        }
        for r in fk_relationships(model).filter(|r| r.name.trim().is_empty()) {
            if let (Some(&child), Some(&parent)) = (ids.get(&r.child), ids.get(&r.parent)) {
                let (child, parent) = (&model.entities[child], &model.entities[parent]);
                let wanted = format!("fk_{}_{}", child.name, parent.name);
                let name = names.take(&scopes(d, Named::Constraint, child), &wanted);
                out.foreign_keys.insert(r.id.clone(), name);
            }
        }
        out
    }

    pub(crate) fn foreign_key(&self, relationship: &str) -> &str {
        self.foreign_keys
            .get(relationship)
            .map_or("", String::as_str)
    }

    pub(crate) fn unique(&self, entity: &str, n: usize) -> &str {
        nth(&self.uniques, entity, n)
    }

    pub(crate) fn check(&self, entity: &str, n: usize) -> &str {
        nth(&self.checks, entity, n)
    }

    pub(crate) fn index(&self, entity: &str, n: usize) -> &str {
        nth(&self.indexes, entity, n)
    }
}

fn nth<'a>(names: &'a HashMap<String, Vec<String>>, entity: &str, n: usize) -> &'a str {
    names
        .get(entity)
        .and_then(|v| v.get(n))
        .map_or("", String::as_str)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn taken_names_are_numbered_and_long_ones_cut() {
        let mut names = NameAllocator {
            limit: Some(NameLimit::Bytes(10)),
            ..Default::default()
        };
        let here = ["a".to_string()];
        assert_eq!(names.take(&here, "fk_orders"), "fk_orders");
        assert_eq!(names.take(&here, "FK_orders"), "FK_order_2");
        assert_eq!(names.take(&here, "fk_orders"), "fk_order_3");
        assert_eq!(names.take(&["b".to_string()], "fk_orders"), "fk_orders");
        // Cut between characters, not inside one.
        assert_eq!(names.take(&here, "aääääääää"), "aääää");
        assert_eq!(names.take(&here, "aäääää"), "aäää_2");
    }
}
