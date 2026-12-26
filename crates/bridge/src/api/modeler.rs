//! Data Modeler API. Models cross the boundary as JSON documents (the
//! `hds_modeler::DataModel` format): the app edits them, the engine checks,
//! stores and turns them into SQL.

use std::collections::HashSet;
use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, Context, Result};
use hds_connectors::ConnectorError;
use hds_modeler::{
    Cardinality, Confidence, DataModel, Dialect, ExportError, ExportFormat, ImportOptions,
    ImportReport, Suggestion, TableRef,
};

use crate::api::connections::with_conn;
use crate::frb_generated::StreamSink;
use crate::ops::Ops;
use crate::state;

pub struct ModelSummaryDto {
    pub id: String,
    pub name: String,
    pub entities: u32,
    pub relationships: u32,
    pub modified: String,
    /// Set when the file could not be read.
    pub error: Option<String>,
}

pub struct ModelVersionDto {
    pub path: String,
    pub label: String,
    pub saved_at: String,
}

pub struct ModelIssueDto {
    /// `error` or `warning`.
    pub severity: String,
    pub code: String,
    pub message: String,
    pub entity_id: Option<String>,
    pub column_id: Option<String>,
    pub relationship_id: Option<String>,
}

pub struct DdlResultDto {
    /// The script, or `None` when errors block generation.
    pub ddl: Option<String>,
    pub issues: Vec<ModelIssueDto>,
}

/// A dialect models can be made for, and what it knows.
pub struct ModelDialectDto {
    pub token: String,
    pub label: String,
    /// Tables have a schema.
    pub schemas: bool,
    /// `alterable`, or `create_only`: only a new table can get them.
    pub foreign_keys: String,
    /// Tokens such as `no_action`, `cascade` and `set_null`.
    pub on_delete: Vec<String>,
    pub on_update: Vec<String>,
    /// Types to offer beside the portable ones.
    pub native_types: Vec<String>,
    /// Its DDL was run on a real database by the tests.
    pub ddl_tested: bool,
}

/// Column ids.
pub struct ColumnPairDto {
    pub parent: String,
    pub child: String,
}

pub struct RelationshipSuggestionDto {
    pub parent_id: String,
    pub child_id: String,
    pub columns: Vec<ColumnPairDto>,
    /// `one_to_one` or `one_to_many`.
    pub cardinality: String,
    /// A row of the child can have no parent.
    pub child_optional: bool,
    /// `high`, `medium` or `low`.
    pub confidence: String,
    /// Why, in sentences.
    pub evidence: Vec<String>,
}

pub struct DataCheckDto {
    /// Rows with a value that were looked at.
    pub sampled: i64,
    /// Those whose value is in the parent.
    pub matched: i64,
    /// Different values among them.
    pub distinct: i64,
    /// Of the suggestion after the check. A sample proves no relationship,
    /// so it is never higher than before.
    pub confidence: String,
}

pub struct TableRefDto {
    /// None for engines without schemas.
    pub schema: Option<String>,
    pub name: String,
}

pub struct SkippedTableDto {
    pub table: String,
    pub reason: String,
}

pub struct ModelImportResultDto {
    pub model_json: String,
    /// Tables that could not be read.
    pub skipped: Vec<SkippedTableDto>,
    /// Foreign keys whose referenced table was not part of the import.
    pub unresolved_foreign_keys: Vec<String>,
    /// What the database has and the model could not take over.
    pub warnings: Vec<String>,
    /// Into an existing model: tables that are new, and that changed.
    pub added: Vec<String>,
    pub changed: Vec<String>,
    /// Tables of the model that were not imported. They are kept.
    pub missing: Vec<String>,
    /// Columns (`table.column`) that only the model has: they go when the
    /// result is applied, so the person has to see them before.
    pub removed_columns: Vec<String>,
}

/// The last event has `result` or `cancelled`.
pub struct ModelImportEventDto {
    /// Tables read so far, of `total`.
    pub done: u32,
    pub total: u32,
    pub result: Option<ModelImportResultDto>,
    pub cancelled: bool,
}

pub struct TypeChangeDto {
    pub entity_id: String,
    pub column_id: String,
    pub from: String,
    pub to: String,
    /// What the new type cannot hold; none when nothing is lost.
    pub loss: Option<String>,
}

/// How a dialect's DDL writes the type of a column.
pub struct ColumnTypeDdlDto {
    pub sql: String,
    /// What this spelling cannot hold; none when nothing is lost.
    pub loss: Option<String>,
    /// The dialect has nothing like the type: `sql` is the text as it was,
    /// which it will not accept.
    pub unavailable: bool,
}

pub struct ConvertResultDto {
    pub model_json: String,
    pub changes: Vec<TypeChangeDto>,
    /// What was left out, or has to be looked at.
    pub notes: Vec<String>,
}

pub struct ModelExportDto {
    /// None when `issues` keep it from being written.
    pub text: Option<String>,
    /// What the format cannot say.
    pub warnings: Vec<String>,
    pub issues: Vec<ModelIssueDto>,
}

pub struct MigrationStepDto {
    pub sql: String,
    pub summary: String,
    /// Dropping a table or column, or narrowing a type, can lose data.
    pub destructive: bool,
}

pub struct MigrationPlanDto {
    /// Statements to run, in order. Empty when the database already matches
    /// or when `issues` block the comparison.
    pub steps: Vec<MigrationStepDto>,
    /// Differences that are not turned into SQL, with the reason.
    pub manual: Vec<String>,
    /// The steps as one script, destructive ones marked with comments.
    pub script: String,
    /// Validation errors of the model that block the comparison.
    pub issues: Vec<ModelIssueDto>,
    /// Statements like these were never run on a real database of this
    /// kind.
    pub untested: bool,
}

fn parse(json: &str) -> Result<DataModel> {
    serde_json::from_str(json).context("the model document is not valid")
}

fn to_json(model: &DataModel) -> Result<String> {
    Ok(serde_json::to_string(model)?)
}

/// `<project>/models`, for the open project.
fn models_dir() -> Result<PathBuf> {
    let st = state::get()?;
    let guard = st.project.lock();
    let p = guard
        .as_ref()
        .context("open or create a project to keep data models")?;
    Ok(p.root().join("models"))
}

fn issue(i: hds_modeler::Issue) -> ModelIssueDto {
    ModelIssueDto {
        severity: match i.severity {
            hds_modeler::Severity::Error => "error".into(),
            hds_modeler::Severity::Warning => "warning".into(),
        },
        code: i.code,
        message: i.message,
        entity_id: i.entity,
        column_id: i.column,
        relationship_id: i.relationship,
    }
}

/// A new model id: random, short and safe as a file name.
fn new_model_id() -> String {
    let hex = uuid::Uuid::new_v4().simple().to_string();
    format!("m{}", &hex[..12])
}

// ---- files --------------------------------------------------------------------------------

pub fn list_models() -> Result<Vec<ModelSummaryDto>> {
    let dir = models_dir()?;
    Ok(hds_modeler::list_models(&dir)?
        .into_iter()
        .map(|s| ModelSummaryDto {
            id: s.id,
            name: s.name,
            entities: s.entities as u32,
            relationships: s.relationships as u32,
            modified: s.modified,
            error: s.error,
        })
        .collect())
}

/// A new, empty physical model saved in the project.
pub fn create_model(name: String, dialect: String) -> Result<String> {
    let dialect = dialect_of(&dialect)?;
    let name = name.trim();
    anyhow::ensure!(!name.is_empty(), "the model needs a name");
    let model = DataModel::new(new_model_id(), name, dialect);
    hds_modeler::save_model(&models_dir()?, &model)?;
    to_json(&model)
}

pub fn load_model(id: String) -> Result<String> {
    let dir = models_dir()?;
    to_json(&hds_modeler::load_model(&hds_modeler::model_path(
        &dir, &id,
    )?)?)
}

pub fn save_model(model_json: String) -> Result<()> {
    let model = parse(&model_json)?;
    hds_modeler::save_model(&models_dir()?, &model)?;
    Ok(())
}

/// Moves the model into its history (recoverable), see `hds_modeler::delete_model`.
pub fn delete_model(id: String) -> Result<()> {
    hds_modeler::delete_model(&models_dir()?, &id)?;
    Ok(())
}

pub fn save_model_version(model_json: String, label: String) -> Result<()> {
    let model = parse(&model_json)?;
    hds_modeler::save_version(&models_dir()?, &model, &label)?;
    Ok(())
}

pub fn list_model_versions(id: String) -> Result<Vec<ModelVersionDto>> {
    Ok(hds_modeler::list_versions(&models_dir()?, &id)?
        .into_iter()
        .map(|v| ModelVersionDto {
            path: v.path,
            label: v.label,
            saved_at: v.saved_at,
        })
        .collect())
}

pub fn load_model_version(path: String) -> Result<String> {
    to_json(&hds_modeler::load_version(
        &models_dir()?,
        Path::new(&path),
    )?)
}

pub fn import_model_file(path: String) -> Result<String> {
    to_json(&hds_modeler::import_model(
        &models_dir()?,
        Path::new(&path),
    )?)
}

/// Write the model to `path`. An existing file is refused unless `overwrite`
/// says that the person agreed to replace it.
pub fn export_model_file(model_json: String, path: String, overwrite: bool) -> Result<()> {
    hds_modeler::export_model(&parse(&model_json)?, Path::new(&path), overwrite)?;
    Ok(())
}

// ---- analysis -----------------------------------------------------------------------------

pub fn validate_model(model_json: String) -> Result<Vec<ModelIssueDto>> {
    Ok(hds_modeler::validate(&parse(&model_json)?)
        .into_iter()
        .map(issue)
        .collect())
}

pub fn generate_model_ddl(model_json: String) -> Result<DdlResultDto> {
    let model = parse(&model_json)?;
    let warnings: Vec<ModelIssueDto> = hds_modeler::validate(&model)
        .into_iter()
        .filter(|i| i.severity == hds_modeler::Severity::Warning)
        .map(issue)
        .collect();
    Ok(match hds_modeler::generate_ddl(&model) {
        Ok(ddl) => DdlResultDto {
            ddl: Some(ddl),
            issues: warnings,
        },
        Err(errors) => DdlResultDto {
            ddl: None,
            issues: errors.into_iter().map(issue).collect(),
        },
    })
}

fn confidence_token(c: Confidence) -> String {
    match c {
        Confidence::High => "high",
        Confidence::Medium => "medium",
        Confidence::Low => "low",
    }
    .into()
}

pub fn suggest_model_relationships(model_json: String) -> Result<Vec<RelationshipSuggestionDto>> {
    Ok(hds_modeler::suggest_relationships(&parse(&model_json)?)
        .into_iter()
        .map(|s| RelationshipSuggestionDto {
            parent_id: s.parent,
            child_id: s.child,
            columns: s
                .columns
                .into_iter()
                .map(|p| ColumnPairDto {
                    parent: p.parent,
                    child: p.child,
                })
                .collect(),
            cardinality: match s.cardinality {
                Cardinality::OneToOne => "one_to_one".into(),
                _ => "one_to_many".into(),
            },
            child_optional: s.child_optional,
            confidence: confidence_token(s.confidence),
            evidence: s.evidence.into_iter().map(|e| e.sentence()).collect(),
        })
        .collect())
}

fn suggestion(s: RelationshipSuggestionDto) -> Result<Suggestion> {
    Ok(Suggestion {
        parent: s.parent_id,
        child: s.child_id,
        columns: s
            .columns
            .into_iter()
            .map(|p| hds_modeler::ColumnPair {
                parent: p.parent,
                child: p.child,
            })
            .collect(),
        cardinality: match s.cardinality.as_str() {
            "one_to_one" => Cardinality::OneToOne,
            "one_to_many" => Cardinality::OneToMany,
            other => bail!("{other:?} is not the cardinality of a suggestion"),
        },
        child_optional: s.child_optional,
        confidence: match s.confidence.as_str() {
            "high" => Confidence::High,
            "medium" => Confidence::Medium,
            _ => Confidence::Low,
        },
        // Only for the person; the check does not use it.
        evidence: Vec::new(),
    })
}

/// How long the database may take for a check.
const CHECK_SECS: u32 = 15;

/// Look up the first `sample` values of a suggested foreign key in the
/// parent table of an open connection. Reads only, and only when the person
/// asks for it.
pub fn check_model_relationship(
    connection_id: String,
    database: String,
    model_json: String,
    suggestion: RelationshipSuggestionDto,
    sample: u32,
) -> Result<DataCheckDto> {
    let model = parse(&model_json)?;
    let s = self::suggestion(suggestion)?;
    let sample = usize::try_from(sample)?;
    let check = with_conn(&connection_id, |c, _| {
        hds_modeler::check_relationship_data(c, &database, &model, &s, sample, CHECK_SECS)
    })?;
    let signed = |n: u64| i64::try_from(n).unwrap_or(i64::MAX);
    Ok(DataCheckDto {
        sampled: signed(check.sampled),
        matched: signed(check.matched),
        distinct: signed(check.distinct),
        confidence: confidence_token(check.confidence(s.confidence)),
    })
}

/// Ids of the tables that look like they only connect two others.
pub fn model_bridge_candidates(model_json: String) -> Result<Vec<String>> {
    Ok(hds_modeler::bridge_candidates(&parse(&model_json)?))
}

fn dialect_of(token: &str) -> Result<Dialect> {
    Dialect::from_token(token)
        .with_context(|| format!("{token:?} is not an SQL dialect this version knows"))
}

pub fn list_model_dialects() -> Vec<ModelDialectDto> {
    let actions = |list: &[hds_modeler::RefAction]| list.iter().map(|a| a.token().into()).collect();
    Dialect::ALL
        .iter()
        .map(|d| {
            let p = d.profile();
            ModelDialectDto {
                token: d.token().into(),
                label: p.label.into(),
                schemas: p.schemas,
                foreign_keys: p.foreign_keys.token().into(),
                on_delete: actions(p.on_delete),
                on_update: actions(p.on_update),
                native_types: p.native_types.iter().map(|t| (*t).into()).collect(),
                ddl_tested: d.ddl_tested(),
            }
        })
        .collect()
}

/// How the DDL of `dialect` writes the type of a column. `native` is the
/// dialect the type is spelled in; none for a portable one. None when the
/// text is not a type, which validation reports.
#[flutter_rust_bridge::frb(sync)]
pub fn column_type_ddl(
    data_type: String,
    native: Option<String>,
    dialect: String,
) -> Option<ColumnTypeDdlDto> {
    let native = match native {
        Some(token) => Some(Dialect::from_token(&token)?),
        None => None,
    };
    let r = hds_modeler::types::spelling(&data_type, native, Dialect::from_token(&dialect)?)?;
    Some(ColumnTypeDdlDto {
        sql: r.sql,
        loss: r.loss,
        unavailable: r.unavailable,
    })
}

/// The model for another dialect, with what that changes. Nothing is saved.
pub fn convert_model_types(model_json: String, dialect: String) -> Result<ConvertResultDto> {
    let done = hds_modeler::convert(&parse(&model_json)?, dialect_of(&dialect)?);
    Ok(ConvertResultDto {
        model_json: to_json(&done.model)?,
        changes: done
            .changes
            .into_iter()
            .map(|c| TypeChangeDto {
                entity_id: c.entity,
                column_id: c.column,
                from: c.from,
                to: c.to,
                loss: c.loss,
            })
            .collect(),
        notes: done.notes,
    })
}

fn export_format(token: &str) -> Result<ExportFormat> {
    serde_json::from_value(token.into())
        .map_err(|_| anyhow!("{token:?} is not a format models can be written in"))
}

/// The model, or only the tables `entity_ids`, as text: `sql`, `dbml`,
/// `mermaid`, `markdown_dictionary` or `csv_dictionary`.
pub fn export_model_text(
    model_json: String,
    format: String,
    entity_ids: Option<Vec<String>>,
) -> Result<ModelExportDto> {
    let only: Option<HashSet<String>> = entity_ids.map(|ids| ids.into_iter().collect());
    let model = parse(&model_json)?;
    Ok(
        match hds_modeler::export_text(&model, export_format(&format)?, only.as_ref()) {
            Ok(out) => ModelExportDto {
                text: Some(out.text),
                warnings: out.warnings,
                issues: Vec::new(),
            },
            Err(issues) => ModelExportDto {
                text: None,
                warnings: Vec::new(),
                issues: issues.into_iter().map(issue).collect(),
            },
        },
    )
}

/// Like [`export_model_text`], into the file `path`. An existing one is
/// refused unless `overwrite` says that the person agreed to replace it.
/// Returns the warnings.
pub fn export_model_text_file(
    model_json: String,
    format: String,
    entity_ids: Option<Vec<String>>,
    path: String,
    overwrite: bool,
) -> Result<Vec<String>> {
    let only: Option<HashSet<String>> = entity_ids.map(|ids| ids.into_iter().collect());
    let (model, format) = (parse(&model_json)?, export_format(&format)?);
    let written =
        hds_modeler::export_file(&model, format, only.as_ref(), Path::new(&path), overwrite);
    written.map_err(|e| match e {
        ExportError::Invalid(issues) => {
            let why: Vec<_> = issues.into_iter().map(|i| i.message).collect();
            anyhow!("the model has errors: {}", why.join("; "))
        }
        e => e.into(),
    })
}

pub fn auto_layout_model(model_json: String) -> Result<String> {
    let mut model = parse(&model_json)?;
    hds_modeler::auto_layout(&mut model);
    to_json(&model)
}

pub fn resolve_model_many_to_many(model_json: String, relationship_id: String) -> Result<String> {
    let mut model = parse(&model_json)?;
    hds_modeler::resolve_many_to_many(&mut model, &relationship_id)?;
    to_json(&model)
}

fn import_result(r: ImportReport) -> Result<ModelImportResultDto> {
    Ok(ModelImportResultDto {
        model_json: to_json(&r.model)?,
        skipped: r
            .skipped
            .into_iter()
            .map(|(table, reason)| SkippedTableDto {
                table: table.to_string(),
                reason,
            })
            .collect(),
        unresolved_foreign_keys: r.unresolved_foreign_keys,
        warnings: r.warnings,
        added: Vec::new(),
        changed: Vec::new(),
        missing: Vec::new(),
        removed_columns: Vec::new(),
    })
}

/// `import` merged into `existing`. Says which columns that costs.
fn merged_result(existing: &DataModel, import: ImportReport) -> Result<ModelImportResultDto> {
    let merged = hds_modeler::merge_import(existing, &import.model)?;
    let mut removed = Vec::new();
    for e in &existing.entities {
        let now: HashSet<&str> = merged
            .model
            .entity(&e.id)
            .map(|m| m.columns.iter().map(|c| c.id.as_str()).collect())
            .unwrap_or_default();
        let gone = e.columns.iter().filter(|c| !now.contains(c.id.as_str()));
        removed.extend(gone.map(|c| format!("{}.{}", e.qualified_name(), c.name)));
    }
    Ok(ModelImportResultDto {
        added: merged.added,
        changed: merged.changed,
        missing: merged.missing,
        removed_columns: removed,
        ..import_result(ImportReport {
            model: merged.model,
            ..import
        })?
    })
}

fn name_or(name: &str, database: &str) -> String {
    let name = name.trim();
    if name.is_empty() { database } else { name }.to_string()
}

/// Import every table of a schema, with keys and foreign keys, into a new
/// model (saved in the project). The connection is busy meanwhile;
/// [`import_model_from_connection`] leaves it usable.
pub fn reverse_engineer_model(
    connection_id: String,
    database: String,
    schema: Option<String>,
    name: String,
) -> Result<ModelImportResultDto> {
    let dir = models_dir()?;
    let (id, name) = (new_model_id(), name_or(&name, &database));
    let result = with_conn(&connection_id, |c, _| {
        hds_modeler::reverse_engineer(c, &database, schema.as_deref(), None, &id, &name)
    })?;
    hds_modeler::save_model(&dir, &result.model)?;
    import_result(result)
}

static IMPORTS: Ops = Ops::new();

/// End an import. It ends with `cancelled` before its next batch of tables.
pub fn cancel_model_import(job: i64) {
    IMPORTS.cancel(job);
}

/// Import the chosen tables of an open connection. A new model is saved in
/// the project. With `into_model_json` nothing is saved: the result is that
/// model with the tables as they are now, which the app applies as an edit
/// once the person has seen what it changes. `job` is a number the caller
/// chose, for [`cancel_model_import`].
pub fn import_model_from_connection(
    job: i64,
    connection_id: String,
    database: String,
    tables: Vec<TableRefDto>,
    name: String,
    into_model_json: Option<String>,
    sink: StreamSink<ModelImportEventDto>,
) {
    let result = import_model_from_connection_with(
        job,
        connection_id,
        database,
        tables,
        name,
        into_model_json,
        &mut |e| {
            let _ = sink.add(e);
        },
    );
    // An error returned beside a stream reaches no caller in Dart.
    if let Err(e) = result {
        let _ = sink.add_error(e);
    }
}

/// `import_model_from_connection` with events passed to `emit` (used by
/// tests).
#[flutter_rust_bridge::frb(ignore)]
pub fn import_model_from_connection_with(
    job: i64,
    connection_id: String,
    database: String,
    tables: Vec<TableRefDto>,
    name: String,
    into_model_json: Option<String>,
    emit: &mut dyn FnMut(ModelImportEventDto),
) -> Result<()> {
    let (cancel, _running) = IMPORTS.begin(job)?;
    anyhow::ensure!(!tables.is_empty(), "choose the tables to import");
    let into = into_model_json.as_deref().map(parse).transpose()?;
    let dir = models_dir()?;
    let dialect = with_conn(&connection_id, |c, _| {
        Dialect::from_driver(c.driver()).ok_or_else(|| {
            ConnectorError::Unsupported(format!(
                "models cannot be imported from {} yet",
                c.driver().label()
            ))
        })
    })?;
    let opts = ImportOptions {
        dialect,
        tables: tables
            .into_iter()
            .map(|t| TableRef {
                schema: t.schema,
                name: t.name,
            })
            .collect(),
        model_id: new_model_id(),
        model_name: name_or(&name, &database),
        database: database.clone(),
    };
    let count = |n: usize| u32::try_from(n).unwrap_or(u32::MAX);
    let (mut done, mut total) = (0, count(opts.tables.len()));
    // The connection is taken for one batch at a time, so that the app can
    // use it in between. What went wrong is kept as it was said.
    let mut failure = None;
    let report = hds_modeler::import_tables(
        &mut |schema, names| {
            let read = with_conn(&connection_id, |c, _| {
                c.describe_many(&database, schema, names)
            });
            read.map_err(|e| {
                let text = e.to_string();
                failure = Some(e);
                ConnectorError::Disconnected(text)
            })
        },
        &opts,
        &mut |p| {
            (done, total) = (count(p.done), count(p.total));
            emit(ModelImportEventDto {
                done,
                total,
                result: None,
                cancelled: false,
            });
            !cancel.is_cancelled()
        },
    );
    if let Some(e) = failure {
        return Err(e);
    }
    let result = match report {
        Err(ConnectorError::Cancelled) => None,
        Err(e) => return Err(e.into()),
        // Cancelled while the last tables were read.
        Ok(_) if cancel.is_cancelled() => None,
        Ok(report) => Some(match &into {
            Some(existing) => merged_result(existing, report)?,
            None => {
                hds_modeler::save_model(&dir, &report.model)?;
                import_result(report)?
            }
        }),
    };
    emit(ModelImportEventDto {
        done,
        total,
        cancelled: result.is_none(),
        result,
    });
    Ok(())
}

/// Compare the model with the tables of an open connection and return the
/// statements that would make the database match it. Nothing is run here:
/// the app shows the plan and runs it only after the user confirms.
pub fn diff_model_with_connection(
    model_json: String,
    connection_id: String,
    database: String,
    schema: Option<String>,
    drop_missing_tables: bool,
) -> Result<MigrationPlanDto> {
    let model = parse(&model_json)?;
    let opts = hds_modeler::DiffOptions {
        drop_missing_tables,
    };
    let live = with_conn(&connection_id, |c, _| {
        let dialect = Dialect::from_driver(c.driver());
        let Some(dialect) = dialect else {
            return Ok(Err(anyhow!(
                "models cannot be compared with {} yet",
                c.driver().label()
            )));
        };
        if dialect != model.dialect {
            return Ok(Err(anyhow!(
                "this model is for {} but the connection is {}; change the model's dialect first",
                model.dialect.token(),
                dialect.token()
            )));
        }
        hds_modeler::read_live(c, &database, schema.as_deref(), &model, opts, &mut |_| true).map(Ok)
    })??;
    Ok(plan_dto(hds_modeler::diff_live(&model, &live, opts)))
}

fn plan_dto(
    result: Result<hds_modeler::MigrationPlan, Vec<hds_modeler::Issue>>,
) -> MigrationPlanDto {
    match result {
        Ok(plan) => MigrationPlanDto {
            script: plan.script(),
            steps: plan
                .steps
                .into_iter()
                .map(|s| MigrationStepDto {
                    sql: s.sql,
                    summary: s.summary,
                    destructive: s.destructive,
                })
                .collect(),
            manual: plan.manual,
            issues: Vec::new(),
            untested: plan.untested,
        },
        Err(issues) => MigrationPlanDto {
            steps: Vec::new(),
            manual: Vec::new(),
            script: String::new(),
            issues: issues.into_iter().map(issue).collect(),
            untested: false,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ids_are_safe_file_names() {
        for _ in 0..5 {
            let id = new_model_id();
            assert!(hds_modeler::is_safe_id(&id), "{id}");
            assert_eq!(id.len(), 13);
        }
    }

    #[test]
    fn a_type_is_spelled_as_the_ddl_writes_it() {
        let spelled = |ty: &str, native: Option<&str>, dialect: &str| {
            column_type_ddl(ty.into(), native.map(Into::into), dialect.into())
                .map(|d| (d.sql, d.loss.is_some(), d.unavailable))
        };
        let is = |sql: &str, loss, unavailable| Some((sql.to_string(), loss, unavailable));
        assert_eq!(
            spelled("decimal(10,2)", None, "postgres"),
            is("NUMERIC(10,2)", false, false)
        );
        assert_eq!(
            spelled("int unsigned", Some("mysql"), "mysql"),
            is("int unsigned", false, false),
            "its own type stays as it was read"
        );
        assert_eq!(
            spelled("int unsigned", Some("mysql"), "postgres"),
            is("BIGINT", false, false)
        );
        assert_eq!(
            spelled("enum('a','bb')", Some("mysql"), "postgres"),
            is("VARCHAR(2)", true, false)
        );
        assert_eq!(
            spelled("interval", Some("postgres"), "sqlite"),
            is("interval", false, true)
        );
        for bad in [("int; drop", None, "sqlite"), ("int", None, "nope")] {
            assert_eq!(spelled(bad.0, bad.1, bad.2), None, "{bad:?}");
        }
        assert_eq!(spelled("int", Some("nope"), "sqlite"), None);

        // The same as in the script.
        let mut m = DataModel::new("m1", "x", Dialect::Postgres);
        m.entities.push(hds_modeler::Entity {
            columns: vec![hds_modeler::Column::new("c1", "a", "decimal(10,2)")],
            ..hds_modeler::Entity::new("e1", "t")
        });
        let ddl = generate_model_ddl(to_json(&m).expect("json")).expect("result");
        assert!(ddl.ddl.expect("ddl").contains("\"a\" NUMERIC(10,2)"));
    }

    #[test]
    fn ddl_reports_errors_instead_of_failing() {
        let mut m = DataModel::new("m1", "x", Dialect::Postgres);
        m.entities.push(hds_modeler::Entity {
            columns: vec![hds_modeler::Column::new("c1", "a", "int; drop")],
            ..hds_modeler::Entity::new("e1", "t")
        });
        let out = generate_model_ddl(to_json(&m).expect("json")).expect("result");
        assert!(out.ddl.is_none());
        assert!(out.issues.iter().any(|i| i.code == "invalid_type"));
        m.entities[0].columns[0].data_type = "integer".into();
        let out = generate_model_ddl(to_json(&m).expect("json")).expect("result");
        assert!(out.ddl.is_some_and(|d| d.contains("CREATE TABLE \"t\"")));
        assert_eq!(
            out.issues[0].code, "no_primary_key",
            "warnings are passed along"
        );
    }

    #[test]
    fn plans_carry_steps_or_blocking_issues() {
        let mut m = DataModel::new("m1", "x", Dialect::Sqlite);
        m.entities.push(hds_modeler::Entity {
            columns: vec![hds_modeler::Column {
                primary_key: true,
                nullable: false,
                ..hds_modeler::Column::new("c1", "id", "integer")
            }],
            ..hds_modeler::Entity::new("e1", "t")
        });
        let mut live = m.clone();
        live.entities[0].name = "old".into();
        let plan = |m: &DataModel, drop_missing_tables| {
            let opts = hds_modeler::DiffOptions {
                drop_missing_tables,
            };
            plan_dto(hds_modeler::diff(m, &live, opts))
        };
        let both = plan(&m, true);
        for sql in ["CREATE TABLE \"t\"", "DROP TABLE \"old\""] {
            assert!(both.script.contains(sql), "{sql}: {}", both.script);
        }
        assert!(both.steps.iter().any(|s| s.destructive));
        let kept = plan(&m, false);
        assert!(!kept.script.contains("DROP TABLE"), "{}", kept.script);

        m.entities[0].columns[0].data_type = "int; drop".into();
        let refused = plan(&m, false);
        assert!(refused.steps.is_empty());
        assert!(refused.issues.iter().any(|i| i.code == "invalid_type"));
    }
}
