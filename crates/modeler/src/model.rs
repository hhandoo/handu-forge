//! The model document stored in a project's `models/<id>.hdm.json`.
//!
//! Relationships point from the **parent** (the "one" side, whose key is
//! referenced) to the **child** (the side that holds the foreign key). For
//! one-to-many the child is the "many" side. Many-to-many relationships have
//! no column pairs: they are logical and must be resolved into a bridge table
//! ([`crate::resolve_many_to_many`]) before DDL can be generated.

use std::collections::HashSet;

use serde::{Deserialize, Serialize};

/// The newest version of the on-disk format this build reads and writes.
/// Newer files are refused rather than mangled. A model is written in the
/// lowest version that can hold it ([`DataModel::required_version`]), so
/// that older versions of the app open every model they can.
pub const MODEL_FORMAT_VERSION: u32 = 2;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DataModel {
    pub format_version: u32,
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub kind: ModelKind,
    /// Target SQL dialect for DDL and type checks.
    #[serde(default)]
    pub dialect: Dialect,
    #[serde(default)]
    pub entities: Vec<Entity>,
    #[serde(default)]
    pub relationships: Vec<Relationship>,
    /// Where an imported model came from.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<ModelSource>,
}

/// The database an import read. No connection, host or user: models are
/// shared.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelSource {
    pub database: String,
    /// Empty for engines without schemas.
    #[serde(default)]
    pub schemas: Vec<String>,
    /// RFC 3339, UTC.
    #[serde(default)]
    pub imported_at: String,
}

impl DataModel {
    pub fn new(id: impl Into<String>, name: impl Into<String>, dialect: Dialect) -> Self {
        Self {
            format_version: 1,
            id: id.into(),
            name: name.into(),
            description: String::new(),
            kind: ModelKind::Physical,
            dialect,
            entities: Vec::new(),
            relationships: Vec::new(),
            source: None,
        }
    }

    /// The lowest format version that can hold this model.
    pub fn required_version(&self) -> u32 {
        let column = |c: &Column| {
            c.native.is_some()
                || c.identity.is_some()
                || c.stored.is_some()
                || c.collation.is_some()
                || c.on_update.is_some()
        };
        let entity = |e: &Entity| {
            !(e.uniques.is_empty()
                && e.indexes.is_empty()
                && e.checks.is_empty()
                && e.notes.is_empty())
                || e.columns.iter().any(column)
        };
        let relationship = |r: &Relationship| {
            r.on_update != RefAction::NoAction
                || r.on_delete == RefAction::SetDefault
                || r.origin != Origin::Manual
        };
        if self.source.is_some()
            || self.entities.iter().any(entity)
            || self.relationships.iter().any(relationship)
        {
            2
        } else {
            1
        }
    }

    pub fn entity(&self, id: &str) -> Option<&Entity> {
        self.entities.iter().find(|e| e.id == id)
    }

    /// A fresh id that no entity, column or relationship uses yet.
    pub fn fresh_id(&self, prefix: &str) -> String {
        Ids::of(self).fresh(prefix)
    }
}

/// Hands out ids that nothing in a model has, also many at a time.
pub(crate) struct Ids {
    taken: HashSet<String>,
    next: usize,
}

impl Ids {
    pub(crate) fn of(model: &DataModel) -> Self {
        let entities = model.entities.iter();
        Self {
            taken: entities
                .flat_map(|e| std::iter::once(&e.id).chain(e.columns.iter().map(|c| &c.id)))
                .chain(model.relationships.iter().map(|r| &r.id))
                .cloned()
                .collect(),
            next: model.entities.len() + model.relationships.len() + 1,
        }
    }

    pub(crate) fn fresh(&mut self, prefix: &str) -> String {
        loop {
            let id = format!("{prefix}{}", self.next);
            self.next += 1;
            if self.taken.insert(id.clone()) {
                return id;
            }
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ModelKind {
    /// Business entities; many-to-many relationships allowed, no DDL.
    Logical,
    /// Tables for one dialect; DDL can be generated.
    #[default]
    Physical,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Dialect {
    #[default]
    Sqlite,
    Postgres,
    Mysql,
    Duckdb,
}

impl Dialect {
    pub fn from_token(token: &str) -> Option<Dialect> {
        match token {
            "sqlite" => Some(Dialect::Sqlite),
            "postgres" | "postgresql" => Some(Dialect::Postgres),
            "mysql" | "mariadb" => Some(Dialect::Mysql),
            "duckdb" => Some(Dialect::Duckdb),
            _ => None,
        }
    }

    pub fn token(self) -> &'static str {
        match self {
            Dialect::Sqlite => "sqlite",
            Dialect::Postgres => "postgres",
            Dialect::Mysql => "mysql",
            Dialect::Duckdb => "duckdb",
        }
    }

    /// The dialect models of this database are written in; `None` when the
    /// modeler does not support it.
    pub fn from_driver(driver: hds_connectors::Driver) -> Option<Dialect> {
        driver.modeling.dialect.and_then(Dialect::from_token)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EntityRole {
    #[default]
    Table,
    Fact,
    Dimension,
    Bridge,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Entity {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub schema: Option<String>,
    #[serde(default)]
    pub role: EntityRole,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub columns: Vec<Column>,
    #[serde(default)]
    pub position: Point,
    /// Unique keys of several columns, and those with a name to keep. One
    /// column alone is usually [`Column::unique`].
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub uniques: Vec<UniqueKey>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub indexes: Vec<ModelIndex>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub checks: Vec<ModelCheck>,
    /// What an import found and the model cannot hold ("Index ix_a uses an
    /// expression"). For the reader; never part of the DDL.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub notes: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct UniqueKey {
    /// Empty: the database chooses one.
    #[serde(default)]
    pub name: String,
    /// Column ids.
    pub columns: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelIndex {
    /// Empty: a name is made from the table and its columns.
    #[serde(default)]
    pub name: String,
    /// Column ids.
    pub columns: Vec<String>,
    #[serde(default)]
    pub unique: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelCheck {
    /// Empty: the database chooses one.
    #[serde(default)]
    pub name: String,
    /// The condition, without `CHECK` ([`crate::fragment_problem`] applies).
    pub expression: String,
}

impl Entity {
    /// A table without columns.
    pub fn new(id: impl Into<String>, name: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            name: name.into(),
            schema: None,
            role: EntityRole::Table,
            description: String::new(),
            columns: Vec::new(),
            position: Point::default(),
            uniques: Vec::new(),
            indexes: Vec::new(),
            checks: Vec::new(),
            notes: Vec::new(),
        }
    }

    /// `schema.name`, or the name alone.
    pub fn qualified_name(&self) -> String {
        match self.schema.as_deref() {
            Some(s) if !s.is_empty() => format!("{s}.{}", self.name),
            _ => self.name.clone(),
        }
    }

    /// The sets of column ids that identify a row: the primary key, unique
    /// columns, unique keys and unique indexes. Each set is sorted.
    pub fn key_sets(&self) -> Vec<Vec<&str>> {
        fn sorted(mut ids: Vec<&str>) -> Vec<&str> {
            ids.sort_unstable();
            ids
        }
        let mut sets = Vec::new();
        let pk = self.primary_key();
        if !pk.is_empty() {
            sets.push(sorted(pk.iter().map(|c| c.id.as_str()).collect()));
        }
        sets.extend(
            self.columns
                .iter()
                .filter(|c| c.unique)
                .map(|c| vec![c.id.as_str()]),
        );
        let uniques = self.uniques.iter().map(|u| &u.columns);
        let indexes = self.indexes.iter().filter(|i| i.unique).map(|i| &i.columns);
        sets.extend(
            uniques
                .chain(indexes)
                .map(|ids| sorted(ids.iter().map(String::as_str).collect())),
        );
        sets
    }

    pub fn column(&self, id: &str) -> Option<&Column> {
        self.columns.iter().find(|c| c.id == id)
    }

    pub fn column_by_name(&self, name: &str) -> Option<&Column> {
        self.columns
            .iter()
            .find(|c| c.name.eq_ignore_ascii_case(name))
    }

    pub fn primary_key(&self) -> Vec<&Column> {
        self.columns.iter().filter(|c| c.primary_key).collect()
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Column {
    pub id: String,
    pub name: String,
    /// A portable type (`integer`, `varchar(50)`, `decimal(10,2)`, …, see
    /// [`crate::types`]) or a dialect-specific one, passed through.
    pub data_type: String,
    #[serde(default = "yes")]
    pub nullable: bool,
    #[serde(default)]
    pub primary_key: bool,
    #[serde(default)]
    pub unique: bool,
    /// SQL default expression, written as it should appear after `DEFAULT`.
    #[serde(default)]
    pub default_value: Option<String>,
    /// Calculated column: a generated-column expression.
    #[serde(default)]
    pub expression: Option<String>,
    #[serde(default)]
    pub description: String,
    /// Set when `data_type` is the exact spelling of this dialect, as its
    /// database reported it. It is used unchanged in that dialect's DDL and
    /// translated for the others ([`crate::types::render_column`]).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub native: Option<Dialect>,
    /// The database numbers new rows itself.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<Identity>,
    /// Whether a calculated column is kept in the table (`STORED`) or
    /// computed when read (`VIRTUAL`). Not set: what the dialect prefers.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stored: Option<bool>,
    /// As SQL names it, quoted where the dialect needs that.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub collation: Option<String>,
    /// MySQL and MariaDB: `ON UPDATE CURRENT_TIMESTAMP`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub on_update: Option<String>,
}

/// An identity column, `AUTO_INCREMENT` or `AUTOINCREMENT`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Identity {
    /// `GENERATED ALWAYS`: a value given for the column is refused.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub always: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub increment: Option<i64>,
}

fn yes() -> bool {
    true
}

impl Column {
    pub fn new(
        id: impl Into<String>,
        name: impl Into<String>,
        data_type: impl Into<String>,
    ) -> Self {
        Self {
            id: id.into(),
            name: name.into(),
            data_type: data_type.into(),
            nullable: true,
            primary_key: false,
            unique: false,
            default_value: None,
            expression: None,
            description: String::new(),
            native: None,
            identity: None,
            stored: None,
            collation: None,
            on_update: None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Cardinality {
    OneToOne,
    OneToMany,
    ManyToMany,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RefAction {
    #[default]
    NoAction,
    Restrict,
    Cascade,
    SetNull,
    SetDefault,
}

impl RefAction {
    /// What [`RefAction::sql`] leaves out, for messages.
    pub(crate) const NO_ACTION: &str = "NO ACTION";

    pub fn token(self) -> &'static str {
        match self {
            RefAction::NoAction => "no_action",
            RefAction::Restrict => "restrict",
            RefAction::Cascade => "cascade",
            RefAction::SetNull => "set_null",
            RefAction::SetDefault => "set_default",
        }
    }

    fn is_no_action(&self) -> bool {
        *self == RefAction::NoAction
    }

    pub fn sql(self) -> Option<&'static str> {
        match self {
            RefAction::NoAction => None,
            RefAction::Restrict => Some("RESTRICT"),
            RefAction::Cascade => Some("CASCADE"),
            RefAction::SetNull => Some("SET NULL"),
            RefAction::SetDefault => Some("SET DEFAULT"),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ColumnPair {
    /// Column of the parent entity (part of its key).
    pub parent: String,
    /// Column of the child entity (the foreign key).
    pub child: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Relationship {
    pub id: String,
    #[serde(default)]
    pub name: String,
    pub parent: String,
    pub child: String,
    pub cardinality: Cardinality,
    #[serde(default)]
    pub columns: Vec<ColumnPair>,
    #[serde(default)]
    pub on_delete: RefAction,
    #[serde(default, skip_serializing_if = "RefAction::is_no_action")]
    pub on_update: RefAction,
    #[serde(default, skip_serializing_if = "Origin::is_manual")]
    pub origin: Origin,
}

/// How a relationship came into the model.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Origin {
    /// Drawn by the person, or from a file older than format 2.
    #[default]
    Manual,
    /// A foreign key of the imported database.
    Declared,
    /// Accepted from the suggestions.
    Suggested,
}

impl Origin {
    fn is_manual(&self) -> bool {
        *self == Origin::Manual
    }
}

impl Relationship {
    /// One parent to many children, without columns yet.
    pub fn new(id: impl Into<String>, parent: impl Into<String>, child: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            name: String::new(),
            parent: parent.into(),
            child: child.into(),
            cardinality: Cardinality::OneToMany,
            columns: Vec::new(),
            on_delete: RefAction::NoAction,
            on_update: RefAction::NoAction,
            origin: Origin::Manual,
        }
    }
}
