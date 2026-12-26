//! Data Modeler engine: the model document, validation, DDL generation per
//! dialect, import from a live connection and comparison with it,
//! relationship suggestions, many-to-many bridge resolution, conversion to
//! another dialect, automatic layout, model files and exports. The desktop app edits models; everything that decides whether a
//! model is correct or what SQL it produces lives here.

mod convert;
mod ddl;
pub mod dialect;
mod diff;
mod export;
mod layout;
mod model;
mod names;
mod reverse;
mod store;
mod suggest;
pub mod types;
mod validate;

pub use convert::{Conversion, TypeChange, convert};
pub use ddl::{fk_cycle, generate as generate_ddl, quote};
pub use diff::{DiffOptions, LiveSchema, MigrationPlan, MigrationStep, diff, diff_live, read_live};
pub use export::{ExportError, ExportFormat, ExportText, export_file, export_text};
pub use layout::{CARD_HEADER, CARD_PADDING, CARD_ROW, CARD_WIDTH, GRID, auto_layout, card_height};
pub use model::*;
pub use reverse::{
    ImportOptions, ImportProgress, ImportReport, MAX_IMPORT_TABLES, MergeError, MergeReport,
    ReadTables, TableRef, import_tables, merge_import, reverse_engineer,
};
pub use store::{
    EXTENSION, ModelSummary, StoreError, StoreResult, VersionSummary, delete_model, export_model,
    import_model, is_safe_id, list_models, list_versions, load_model, load_version, model_path,
    save_model, save_version,
};
pub use suggest::{
    BridgeError, Confidence, DataCheck, Evidence, Suggestion, bridge_candidates,
    check_relationship_data, resolve_many_to_many, singular, suggest_relationships,
};
pub use validate::{Issue, Severity, fragment_problem, has_errors, validate};

#[cfg(test)]
pub(crate) mod tests_support {
    use crate::model::*;

    /// customers (1) — (N) orders, SQLite.
    pub fn shop() -> DataModel {
        let mut m = DataModel::new("m1", "Shop", Dialect::Sqlite);
        let mut id = Column::new("c1", "id", "integer");
        id.primary_key = true;
        id.nullable = false;
        m.entities.push(Entity {
            role: EntityRole::Dimension,
            columns: vec![id.clone(), Column::new("c2", "name", "varchar(80)")],
            ..Entity::new("e1", "customers")
        });
        let mut oid = id.clone();
        oid.id = "c3".into();
        m.entities.push(Entity {
            role: EntityRole::Fact,
            columns: vec![
                oid,
                Column::new("c4", "customer_id", "integer"),
                Column::new("c5", "total", "decimal(10,2)"),
            ],
            ..Entity::new("e2", "orders")
        });
        m.relationships.push(Relationship {
            columns: vec![ColumnPair {
                parent: "c1".into(),
                child: "c4".into(),
            }],
            ..Relationship::new("r1", "e1", "e2")
        });
        m
    }
}
