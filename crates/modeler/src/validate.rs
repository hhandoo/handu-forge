//! Model validation. Errors block DDL generation; warnings are advice.

use std::collections::{HashMap, HashSet};

use hds_file_engine::sql_text;
use serde::{Deserialize, Serialize};

use crate::dialect::{CommentStyle, GeneratedStyle, IdentityStyle, NameLimit, Profile};
use crate::model::{Cardinality, Column, DataModel, Dialect, Entity, ModelKind, RefAction};
use crate::types;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Severity {
    Error,
    Warning,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Issue {
    pub severity: Severity,
    /// Stable machine-readable code, e.g. `duplicate_column`.
    pub code: String,
    pub message: String,
    pub entity: Option<String>,
    pub column: Option<String>,
    pub relationship: Option<String>,
}

impl Issue {
    fn new(severity: Severity, code: &str, message: String) -> Self {
        Self {
            severity,
            code: code.into(),
            message,
            entity: None,
            column: None,
            relationship: None,
        }
    }
    fn entity(mut self, id: &str) -> Self {
        self.entity = Some(id.into());
        self
    }
    fn column(mut self, id: &str) -> Self {
        self.column = Some(id.into());
        self
    }
    fn relationship(mut self, id: &str) -> Self {
        self.relationship = Some(id.into());
        self
    }
}

pub fn has_errors(issues: &[Issue]) -> bool {
    issues.iter().any(|i| i.severity == Severity::Error)
}

/// Names that are safe and fit the dialect: not empty, no control
/// characters. Anything else is quoted in DDL.
fn name_problem(name: &str, limit: Option<NameLimit>) -> Option<String> {
    if name.trim().is_empty() {
        Some("is empty".into())
    } else if name != name.trim() {
        Some("has leading or trailing spaces".into())
    } else if name.chars().any(char::is_control) {
        Some("contains control characters".into())
    } else {
        limit
            .filter(|l| !l.fits(name))
            .map(|l| format!("is longer than {l}"))
    }
}

/// SQL fragments (defaults, generated-column expressions) are inserted into
/// DDL as written. They must be a single expression, so statement
/// separators, comments and a comma outside brackets (which would start
/// another clause of an `ALTER TABLE`) are refused. So is anything whose end
/// the engines read differently: backslashes (MySQL escapes), `#` (MySQL
/// comments), `$` (dollar quoting) and `E'…'` strings, unbalanced `[…]`, and
/// any quote or name that one of the engines would leave open (SQLite reads
/// `[x` as the start of a name, PostgreSQL reads a quote inside `` `…` `` as
/// a string): the fragment must end, for every engine, outside any quote,
/// or a model's default could swallow the DDL that follows it (security
/// scan F9).
pub fn fragment_problem(sql: &str) -> Option<&'static str> {
    if sql.trim().is_empty() {
        return Some("is empty");
    } else if sql.contains(';') {
        return Some("contains ';'");
    } else if sql.contains("--") || sql.contains("/*") || sql.contains('#') {
        return Some("contains a comment");
    } else if sql.contains('\\') {
        return Some("contains a backslash");
    } else if sql.contains('$') {
        return Some("contains '$'");
    }
    for dialect in sql_text::Dialect::COMMON {
        if sql_text::tokenize(sql, dialect).iter().any(|t| !t.closed) {
            return Some("has a quote or name that is not closed for every database");
        }
    }
    let mut depth = 0i32;
    let mut brackets = 0i32;
    let mut quote: Option<char> = None;
    let mut prev: Option<char> = None;
    let mut before_prev: Option<char> = None;
    for c in sql.chars() {
        match (quote, c) {
            (Some(q), c) if c == q => quote = None,
            (Some(_), _) => {}
            (None, '\'')
                if matches!(prev, Some('e' | 'E'))
                    && !before_prev.is_some_and(|b| b.is_alphabetic() || b == '_') =>
            {
                return Some("uses an E'…' string; use '…'");
            }
            (None, '\'' | '"' | '`') => quote = Some(c),
            (None, '(') => depth += 1,
            (None, ')') => {
                depth -= 1;
                if depth < 0 {
                    return Some("has unbalanced parentheses");
                }
            }
            (None, '[') => brackets += 1,
            (None, ']') => {
                brackets -= 1;
                if brackets < 0 {
                    return Some("has unbalanced square brackets");
                }
            }
            (None, ',') if depth == 0 => return Some("contains ',' outside brackets"),
            _ => {}
        }
        before_prev = prev;
        prev = Some(c);
    }
    if quote.is_some() {
        Some("has an unterminated quote")
    } else if depth != 0 {
        Some("has unbalanced parentheses")
    } else if brackets != 0 {
        Some("has unbalanced square brackets")
    } else {
        None
    }
}

/// `CURRENT_TIMESTAMP` with optional digits, the one thing MySQL's
/// `ON UPDATE` can set.
fn is_current_timestamp(sql: &str) -> bool {
    let lower = sql.trim().to_ascii_lowercase();
    lower.strip_prefix("current_timestamp").is_some_and(|rest| {
        let digits = rest
            .trim()
            .strip_prefix('(')
            .and_then(|r| r.strip_suffix(')'));
        rest.is_empty() || digits.is_some_and(|d| d.chars().all(|c| c.is_ascii_digit()))
    })
}

pub fn validate(model: &DataModel) -> Vec<Issue> {
    use Severity::*;
    let mut out = Vec::new();
    let profile = model.dialect.profile();
    let physical = model.kind == ModelKind::Physical;
    let limit = profile.max_name.filter(|_| physical);
    let by_id: HashMap<&str, &Entity> = model.entities.iter().map(|e| (e.id.as_str(), e)).collect();
    let mut ids = HashSet::new();
    let mut names = HashSet::new();
    // The model's name heads generated DDL as a comment.
    if model.name.chars().any(char::is_control) {
        out.push(Issue::new(
            Error,
            "invalid_name",
            "The model name contains control characters (such as a line break)".into(),
        ));
    }
    for e in &model.entities {
        if !ids.insert(e.id.as_str()) {
            out.push(
                Issue::new(
                    Error,
                    "duplicate_id",
                    format!("Id {} is used more than once", e.id),
                )
                .entity(&e.id),
            );
        }
        if let Some(p) = name_problem(&e.name, limit) {
            out.push(Issue::new(Error, "invalid_name", format!("Table name {p}")).entity(&e.id));
        }
        // Without a schema, a table is in the default one.
        let schema = e.schema.as_deref().filter(|s| !s.is_empty());
        let schema = match schema {
            _ if !profile.schemas && physical => "",
            Some(s) => s,
            None => profile.sql.default_schema,
        };
        let key = (schema.to_lowercase(), e.name.to_lowercase());
        if !names.insert(key) {
            out.push(
                Issue::new(
                    Error,
                    "duplicate_table",
                    format!("Two tables are named {}", e.name),
                )
                .entity(&e.id),
            );
        }
        if e.columns.is_empty() {
            out.push(
                Issue::new(Error, "no_columns", format!("{} has no columns", e.name)).entity(&e.id),
            );
        }
        if model.kind == ModelKind::Physical && !e.columns.is_empty() && e.primary_key().is_empty()
        {
            out.push(
                Issue::new(
                    Warning,
                    "no_primary_key",
                    format!("{} has no primary key", e.name),
                )
                .entity(&e.id),
            );
        }
        let mut cols = HashSet::new();
        for c in &e.columns {
            if !ids.insert(c.id.as_str()) {
                out.push(
                    Issue::new(
                        Error,
                        "duplicate_id",
                        format!("Id {} is used more than once", c.id),
                    )
                    .column(&c.id),
                );
            }
            let at = |code: &str, sev, msg: String| {
                Issue::new(sev, code, msg).entity(&e.id).column(&c.id)
            };
            if let Some(p) = name_problem(&c.name, limit) {
                out.push(at(
                    "invalid_name",
                    Error,
                    format!("A column name in {} {p}", e.name),
                ));
            }
            if !cols.insert(c.name.to_lowercase()) {
                out.push(at(
                    "duplicate_column",
                    Error,
                    format!("{} has two columns named {}", e.name, c.name),
                ));
            }
            if let Err(problem) = types::parse_type(&c.data_type, c.native) {
                out.push(at(
                    "invalid_type",
                    Error,
                    format!(
                        "{}.{}: \"{}\" is not a valid type: it {problem}",
                        e.name, c.name, c.data_type
                    ),
                ));
            } else if physical {
                check_column(profile, e, c, &mut |code, severity, message| {
                    out.push(at(code, severity, message));
                });
            }
            if let Some(name) = &c.collation
                && !types::is_sql_name(name)
            {
                out.push(at(
                    "invalid_collation",
                    Error,
                    format!("Collation of {}.{} is not a name", e.name, c.name),
                ));
            }
            if let Some(x) = &c.on_update
                && !is_current_timestamp(x)
            {
                out.push(at(
                    "invalid_on_update",
                    Error,
                    format!(
                        "{}.{}: ON UPDATE can only set CURRENT_TIMESTAMP",
                        e.name, c.name
                    ),
                ));
            }
            if c.primary_key && c.nullable {
                out.push(at(
                    "nullable_key",
                    Warning,
                    format!(
                        "{}.{} is in the primary key but allows NULL",
                        e.name, c.name
                    ),
                ));
            }
            if let Some(d) = &c.default_value
                && let Some(p) = fragment_problem(d)
            {
                out.push(at(
                    "invalid_default",
                    Error,
                    format!("Default of {}.{} {p}", e.name, c.name),
                ));
            }
            if let Some(x) = &c.expression {
                if let Some(p) = fragment_problem(x) {
                    out.push(at(
                        "invalid_expression",
                        Error,
                        format!("Expression of {}.{} {p}", e.name, c.name),
                    ));
                }
                if c.primary_key {
                    out.push(at(
                        "calculated_key",
                        Error,
                        format!(
                            "{}.{} is calculated and cannot be in the primary key",
                            e.name, c.name
                        ),
                    ));
                }
                if c.identity.is_some() {
                    out.push(at(
                        "calculated_identity",
                        Error,
                        format!(
                            "{}.{} is calculated and cannot be numbered automatically",
                            e.name, c.name
                        ),
                    ));
                }
                if c.default_value.is_some() {
                    out.push(at(
                        "calculated_default",
                        Error,
                        format!(
                            "{}.{} is calculated and cannot have a default",
                            e.name, c.name
                        ),
                    ));
                }
            }
        }
        check_keys(e, limit, &mut out);
        if physical {
            check_comments(profile, e, &mut out);
            check_identities(profile, e, &mut out);
        }
    }

    for r in &model.relationships {
        let at = |code: &str, sev, msg: String| Issue::new(sev, code, msg).relationship(&r.id);
        if !ids.insert(r.id.as_str()) {
            out.push(at(
                "duplicate_id",
                Error,
                format!("Id {} is used more than once", r.id),
            ));
        }
        let ends = (by_id.get(r.parent.as_str()), by_id.get(r.child.as_str()));
        let (Some(&parent), Some(&child)) = ends else {
            out.push(at(
                "dangling_relationship",
                Error,
                "A relationship refers to a table that no longer exists".into(),
            ));
            continue;
        };
        let label = format!("{} → {}", parent.name, child.name);
        if r.cardinality == Cardinality::ManyToMany {
            if model.kind == ModelKind::Physical {
                out.push(at(
                    "unresolved_many_to_many",
                    Error,
                    format!(
                        "{label} is many-to-many; resolve it into a bridge table to generate DDL"
                    ),
                ));
            }
            continue;
        }
        if r.columns.is_empty() {
            out.push(at(
                "no_join_columns",
                Error,
                format!("{label} has no join columns"),
            ));
            continue;
        }
        let mut parent_cols = Vec::new();
        for pair in &r.columns {
            match (parent.column(&pair.parent), child.column(&pair.child)) {
                (Some(p), Some(c)) => {
                    parent_cols.push(p);
                    if c.expression.is_some() {
                        out.push(at(
                            "calculated_foreign_key",
                            Error,
                            format!("{label}: {}.{} is calculated", child.name, c.name),
                        ));
                    }
                    if !types::compatible_columns(c, p) {
                        out.push(at(
                            "type_mismatch",
                            Warning,
                            format!(
                                "{label}: {}.{} ({}) and {}.{} ({}) have different types",
                                child.name, c.name, c.data_type, parent.name, p.name, p.data_type
                            ),
                        ));
                    }
                }
                _ => out.push(at(
                    "dangling_relationship",
                    Error,
                    format!("{label} refers to a column that no longer exists"),
                )),
            }
        }
        if parent_cols.len() == r.columns.len() {
            let mut used: Vec<&str> = parent_cols.iter().map(|c| c.id.as_str()).collect();
            used.sort_unstable();
            let index = physical
                && model.dialect == Dialect::Duckdb
                && !Entity {
                    indexes: Vec::new(),
                    ..parent.clone()
                }
                .key_sets()
                .contains(&used);
            if parent.key_sets().contains(&used) && index {
                out.push(at(
                    "parent_not_key",
                    Error,
                    format!("{label}: DuckDB needs a primary key or a unique key of {}, not a unique index", parent.name),
                ));
            } else if !parent.key_sets().contains(&used) {
                out.push(at(
                    "parent_not_key",
                    Error,
                    format!("{label}: the referenced columns of {} must be its primary key or a unique key", parent.name),
                ));
            }
        }
    }

    if physical {
        for r in &model.relationships {
            let name = if r.name.is_empty() { &r.id } else { &r.name };
            for (clause, action, offered) in [
                ("DELETE", r.on_delete, profile.on_delete),
                ("UPDATE", r.on_update, profile.on_update),
            ] {
                if r.cardinality == Cardinality::ManyToMany || offered.contains(&action) {
                    continue;
                }
                let code = match (model.dialect, clause) {
                    (Dialect::Duckdb, "DELETE") => "duckdb_on_delete",
                    (_, "DELETE") => "on_delete_not_available",
                    _ => "on_update_not_available",
                };
                let choices: Vec<&str> = offered
                    .iter()
                    .map(|a| a.sql().unwrap_or(RefAction::NO_ACTION))
                    .collect();
                out.push(
                    Issue::new(
                        Error,
                        code,
                        format!(
                            "{} foreign keys cannot use ON {clause} {} ({name}); choose {}",
                            profile.label,
                            action.sql().unwrap_or(RefAction::NO_ACTION),
                            choices.join(", ")
                        ),
                    )
                    .relationship(&r.id),
                );
            }
        }
        if !profile.deferred_cycles
            && let Some(cycle) = crate::ddl::fk_cycle(model)
        {
            out.push(Issue::new(
                Error,
                "foreign_key_cycle",
                format!(
                    "{} cannot create circular foreign keys ({})",
                    profile.label,
                    cycle.join(" → ")
                ),
            ));
        }
    }
    out
}

type Report<'a> = dyn FnMut(&str, Severity, String) + 'a;

/// What the model says about a column and its dialect cannot: a native type
/// of another one, a collation, automatic numbers.
fn check_column(profile: &Profile, e: &Entity, c: &Column, report: &mut Report<'_>) {
    use Severity::*;
    let name = format!("{}.{}", e.name, c.name);
    if let Some(own) = c.native.filter(|&d| d != profile.dialect) {
        let rendered = types::render_column(c, profile.dialect);
        let own = own.profile().label;
        if rendered.unavailable {
            report(
                "type_not_available",
                Error,
                format!(
                    "{name}: {} has nothing like {own}'s type {}; choose another type",
                    profile.label, c.data_type
                ),
            );
        } else if let Some(loss) = rendered.loss {
            report(
                "type_conversion",
                Warning,
                format!(
                    "{name}: {} ({own}) becomes {} ({}): {loss}",
                    c.data_type, rendered.sql, profile.label
                ),
            );
        }
    }
    let mut missing = |what: String| {
        report(
            "not_in_dialect",
            Warning,
            format!("{name}: {} has no {what}; it is left out", profile.label),
        );
    };
    if let Some(collation) = &c.collation
        && crate::ddl::collation(c, profile.dialect).is_none()
    {
        missing(format!("collation {collation} for this column"));
    }
    if c.on_update.is_some() && profile.dialect != Dialect::Mysql {
        missing("ON UPDATE for columns".into());
    }
    if c.expression.is_some()
        && c.stored == Some(true)
        && profile.generated == GeneratedStyle::VirtualOnly
    {
        missing("calculated columns that are kept in the table".into());
    }
    if let Some(identity) = &c.identity {
        let start = identity.start.is_some_and(|n| n != 1);
        let step = identity.increment.is_some_and(|n| n != 1);
        match profile.identity {
            IdentityStyle::Standard => {}
            IdentityStyle::AutoIncrement if step => missing("step for automatic numbers".into()),
            IdentityStyle::PrimaryKey if start || step => {
                missing("start or step for automatic numbers".into());
            }
            IdentityStyle::AutoIncrement | IdentityStyle::PrimaryKey => {}
            IdentityStyle::None => {
                missing("automatic numbers (use a sequence and a default)".into());
            }
        }
    }
    if c.default_value
        .as_deref()
        .is_some_and(|d| d.to_ascii_lowercase().contains("nextval("))
    {
        report(
            "sequence_missing",
            Warning,
            format!("{name}: the default reads a sequence, which the script does not create"),
        );
    }
}

/// Descriptions longer than the comments of the dialect.
fn check_comments(profile: &Profile, e: &Entity, out: &mut Vec<Issue>) {
    if profile.comments != CommentStyle::Inline {
        return;
    }
    let columns = e
        .columns
        .iter()
        .map(|c| (Some(c), &c.description, crate::ddl::MAX_COLUMN_COMMENT));
    let table = (None, &e.description, crate::ddl::MAX_TABLE_COMMENT);
    for (column, text, longest) in std::iter::once(table).chain(columns) {
        if text.chars().count() <= longest {
            continue;
        }
        let name = column.map_or(e.name.clone(), |c| format!("{}.{}", e.name, c.name));
        let issue = Issue::new(
            Severity::Warning,
            "comment_cut",
            format!(
                "{name}: {} keeps the first {longest} characters of the description",
                profile.label
            ),
        )
        .entity(&e.id);
        out.push(match column {
            Some(c) => issue.column(&c.id),
            None => issue,
        });
    }
}

/// Unique keys, indexes and checks of a table.
fn check_keys(e: &Entity, limit: Option<NameLimit>, out: &mut Vec<Issue>) {
    use Severity::Error;
    let mut report = |code: &str, message: String| {
        out.push(Issue::new(Error, code, message).entity(&e.id));
    };
    let ids: HashSet<&str> = e.columns.iter().map(|c| c.id.as_str()).collect();
    let keys = e
        .uniques
        .iter()
        .map(|u| ("unique key", &u.name, &u.columns));
    let indexes = e.indexes.iter().map(|i| ("index", &i.name, &i.columns));
    for (what, name, columns) in keys.chain(indexes) {
        if !name.is_empty()
            && let Some(p) = name_problem(name, limit)
        {
            report(
                "invalid_name",
                format!("The name of a {what} of {} {p}", e.name),
            );
        }
        let distinct: HashSet<&str> = columns.iter().map(String::as_str).collect();
        if columns.is_empty() || distinct.len() != columns.len() || !distinct.is_subset(&ids) {
            report(
                "invalid_key_columns",
                format!(
                    "The {what} {name} of {} needs columns of the table, each of them once",
                    e.name
                ),
            );
        }
    }
    for c in &e.checks {
        if !c.name.is_empty()
            && let Some(p) = name_problem(&c.name, limit)
        {
            report(
                "invalid_name",
                format!("The name of a check of {} {p}", e.name),
            );
        }
        if let Some(p) = fragment_problem(&c.expression) {
            report(
                "invalid_check",
                format!("The check {} of {} {p}", c.name, e.name),
            );
        }
    }
}

/// Automatic numbers where the dialect ties them to a key.
fn check_identities(profile: &Profile, e: &Entity, out: &mut Vec<Issue>) {
    let numbered: Vec<&Column> = e.columns.iter().filter(|c| c.identity.is_some()).collect();
    let Some(first) = numbered.first() else {
        return;
    };
    let pk = e.primary_key();
    let problem = match profile.identity {
        IdentityStyle::Standard | IdentityStyle::None => None,
        IdentityStyle::AutoIncrement => {
            let begins = |ids: &[String]| ids.first() == Some(&first.id);
            let keyed = first.unique
                || pk.first().is_some_and(|c| c.id == first.id)
                || e.uniques.iter().any(|u| begins(&u.columns))
                || e.indexes.iter().any(|i| begins(&i.columns));
            (numbered.len() > 1 || !keyed)
                .then_some("allows one automatically numbered column, the first of a key")
        }
        IdentityStyle::PrimaryKey => {
            let alone = numbered.len() == 1 && pk.len() == 1 && pk[0].id == first.id;
            let integer = types::render_column(first, profile.dialect)
                .sql
                .eq_ignore_ascii_case("integer");
            (!alone || !integer)
                .then_some("numbers only an INTEGER column that is the whole primary key")
        }
    };
    if let Some(problem) = problem {
        out.push(
            Issue::new(
                Severity::Error,
                "identity_not_key",
                format!("{}.{}: {} {problem}", e.name, first.name, profile.label),
            )
            .entity(&e.id)
            .column(&first.id),
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::*;
    use crate::tests_support::shop;

    fn codes(m: &DataModel) -> Vec<String> {
        validate(m).into_iter().map(|i| i.code).collect()
    }

    #[test]
    fn a_sound_model_has_no_issues() {
        assert!(validate(&shop()).is_empty(), "{:?}", validate(&shop()));
    }

    #[test]
    fn detects_structural_errors() {
        let mut m = shop();
        m.entities[1].columns[2].name = "Customer_ID".into();
        m.entities[1].columns[1].data_type = "int; drop table x".into();
        assert!(codes(&m).contains(&"duplicate_column".into()));
        assert!(codes(&m).contains(&"invalid_type".into()));

        let mut m = shop();
        m.relationships[0].columns[0].parent = "c2".into();
        assert!(codes(&m).contains(&"parent_not_key".into()));

        let mut m = shop();
        m.entities.remove(0);
        assert!(codes(&m).contains(&"dangling_relationship".into()));

        let mut m = shop();
        m.relationships[0].cardinality = Cardinality::ManyToMany;
        assert!(codes(&m).contains(&"unresolved_many_to_many".into()));
        m.kind = ModelKind::Logical;
        assert!(!codes(&m).contains(&"unresolved_many_to_many".into()));
    }

    #[test]
    fn warns_without_blocking() {
        let mut m = shop();
        m.entities[1].columns[1].data_type = "text".into();
        m.entities[0].columns[0].nullable = true;
        let issues = validate(&m);
        assert!(!has_errors(&issues));
        let codes: Vec<_> = issues.iter().map(|i| i.code.as_str()).collect();
        assert_eq!(codes, ["nullable_key", "type_mismatch"]);
    }

    #[test]
    fn refuses_sql_fragments_that_could_carry_statements() {
        assert!(fragment_problem("price * quantity").is_none());
        assert!(
            fragment_problem("'a;b'").is_some(),
            "semicolons are refused even in literals"
        );
        assert!(fragment_problem("1); DROP TABLE t; --").is_some());
        assert!(fragment_problem("(a + b").is_some());
        assert!(fragment_problem("'open").is_some());
        assert!(fragment_problem("x /* c */").is_some());
        // Security audit: another ALTER TABLE clause after a default, and
        // text whose end MySQL and PostgreSQL read differently.
        for bad in [
            "0, DROP COLUMN \"salary\"",
            "'a\\', DROP COLUMN salary, ADD x INT DEFAULT '",
            "1 # comment",
            "E'\\''",
            "$$x$$",
            // Security scan F9: names SQLite (and MySQL) quote that other
            // engines read as code, left open or holding another quote.
            "[x",
            "x]",
            "[a'b]",
            "`x",
            "`'`",
            "\"a\" || [b",
        ] {
            assert!(fragment_problem(bad).is_some(), "accepted {bad:?}");
        }
        for good in [
            "coalesce(a, b)",
            "'it''s, fine'",
            "now()",
            "lower(name)",
            "date '2024-01-01'",
            "'[x'",
            "'a]'",
            "[1]",
            "\"x\"",
        ] {
            assert!(fragment_problem(good).is_none(), "refused {good:?}");
        }
        let mut named = shop();
        named.name = "Shop\nDROP TABLE orders;".into();
        assert!(codes(&named).contains(&"invalid_name".into()));
        assert!(!crate::ddl::comment_text("a\nDROP TABLE t;\r").contains('\n'));
        let mut m = shop();
        m.entities[1].columns[2].expression = Some("1); drop table orders".into());
        assert!(codes(&m).contains(&"invalid_expression".into()));
    }

    #[test]
    fn duckdb_refuses_cascading_foreign_keys() {
        let mut m = crate::tests_support::shop();
        m.dialect = Dialect::Duckdb;
        assert!(!validate(&m).iter().any(|i| i.code == "duckdb_on_delete"));
        m.relationships[0].on_delete = RefAction::Cascade;
        let issue = validate(&m)
            .into_iter()
            .find(|i| i.code == "duckdb_on_delete")
            .expect("refused");
        assert_eq!(issue.severity, Severity::Error);
        assert_eq!(issue.relationship.as_deref(), Some("r1"));
        m.dialect = Dialect::Postgres;
        assert!(!validate(&m).iter().any(|i| i.code == "duckdb_on_delete"));
    }

    /// The issues that a change of `shop` for `d` adds, and whether they stop
    /// the DDL.
    fn after(d: Dialect, edit: impl FnOnce(&mut DataModel)) -> Vec<(String, bool)> {
        let mut m = DataModel {
            dialect: d,
            ..shop()
        };
        edit(&mut m);
        validate(&m)
            .into_iter()
            .map(|i| (i.code, i.severity == Severity::Error))
            .collect()
    }

    fn total(m: &mut DataModel) -> &mut Column {
        &mut m.entities[1].columns[2]
    }

    #[test]
    fn says_what_a_column_cannot_be() {
        use Dialect::*;
        type Edit = fn(&mut DataModel);
        let cases: &[(Dialect, &str, bool, Edit)] = &[
            (Postgres, "invalid_collation", true, |m| {
                total(m).collation = Some("C\"; x".into());
            }),
            (Mysql, "invalid_on_update", true, |m| {
                total(m).on_update = Some("1, DROP COLUMN id".into());
            }),
            (Postgres, "calculated_identity", true, |m| {
                total(m).identity = Some(Identity::default());
                total(m).expression = Some("1".into());
            }),
            (Sqlite, "type_not_available", true, |m| {
                total(m).native = Some(Postgres);
                total(m).data_type = "tsvector".into();
            }),
            (Postgres, "type_conversion", false, |m| {
                total(m).native = Some(Mysql);
                total(m).data_type = "bigint unsigned".into();
            }),
            (Postgres, "not_in_dialect", false, |m| {
                total(m).on_update = Some("CURRENT_TIMESTAMP(3)".into());
            }),
            (Duckdb, "not_in_dialect", false, |m| {
                m.entities[1].columns[0].identity = Some(Identity::default());
            }),
            (Duckdb, "not_in_dialect", false, |m| {
                total(m).expression = Some("1".into());
                total(m).stored = Some(true);
            }),
            (Postgres, "sequence_missing", false, |m| {
                total(m).default_value = Some("nextval('s')".into());
            }),
            (Mysql, "comment_cut", false, |m| {
                total(m).description = "ä".repeat(1_025);
            }),
        ];
        for (d, code, stops, edit) in cases {
            assert_eq!(after(*d, edit), [(code.to_string(), *stops)], "{d:?}");
        }
        // The longest that fits, and what the dialect has.
        assert!(after(Mysql, |m| total(m).description = "ä".repeat(1_024)).is_empty());
        assert!(
            after(Mysql, |m| total(m).on_update =
                Some("CURRENT_TIMESTAMP".into()))
            .is_empty()
        );
    }

    #[test]
    fn says_what_a_table_cannot_have() {
        use Dialect::*;
        let key = |name: &str, columns: &[&str]| UniqueKey {
            name: name.into(),
            columns: columns.iter().map(|c| c.to_string()).collect(),
        };
        let codes = |found: Vec<(String, bool)>| -> Vec<String> {
            found.into_iter().map(|(code, _)| code).collect()
        };
        for columns in [&[][..], &["c4", "c4"], &["c1"]] {
            let found = after(Postgres, |m| m.entities[1].uniques.push(key("", columns)));
            assert_eq!(found, [("invalid_key_columns".to_string(), true)]);
        }
        let found = after(Postgres, |m| {
            m.entities[1].checks.push(ModelCheck {
                name: String::new(),
                expression: "1); DROP TABLE x; --".into(),
            });
        });
        assert_eq!(found, [("invalid_check".to_string(), true)]);
        // MySQL numbers only a key; SQLite only the primary key.
        for d in [Mysql, Sqlite] {
            let found = after(d, |m| {
                m.entities[1].columns[1].identity = Some(Identity::default());
            });
            assert_eq!(codes(found), ["identity_not_key"], "{d:?}");
        }
        // 63 bytes, not characters, on PostgreSQL; 64 characters on MySQL.
        let named = |d, name: String| codes(after(d, |m| m.entities[1].name = name));
        assert!(named(Postgres, "ä".repeat(31)).is_empty());
        assert_eq!(named(Postgres, "ä".repeat(32)), ["invalid_name"]);
        assert!(named(Mysql, "ä".repeat(64)).is_empty());
        assert_eq!(named(Mysql, "ä".repeat(65)), ["invalid_name"]);
        assert!(named(Sqlite, "ä".repeat(200)).is_empty());
        // A table without a schema is in the default one.
        let found = after(Postgres, |m| {
            m.entities[1].name = "Customers".into();
            m.entities[1].schema = Some("public".into());
        });
        assert_eq!(codes(found), ["duplicate_table"]);
        // A foreign key may refer to a unique key of several columns.
        let refer = |m: &mut DataModel| {
            m.relationships[0].columns = vec![
                ColumnPair {
                    parent: "c1".into(),
                    child: "c3".into(),
                },
                ColumnPair {
                    parent: "c2".into(),
                    child: "c4".into(),
                },
            ];
            m.entities[1].columns[1].data_type = m.entities[0].columns[1].data_type.clone();
        };
        assert_eq!(codes(after(Postgres, refer)), ["parent_not_key"]);
        let found = after(Postgres, |m| {
            refer(m);
            m.entities[0].uniques.push(key("", &["c2", "c1"]));
        });
        assert!(found.is_empty(), "{found:?}");
    }

    #[test]
    fn refuses_actions_the_dialect_does_not_have() {
        let codes = |d, delete, update| -> Vec<String> {
            let found = after(d, |m| {
                m.relationships[0].on_delete = delete;
                m.relationships[0].on_update = update;
            });
            assert!(found.iter().all(|(_, stops)| *stops));
            found.into_iter().map(|(code, _)| code).collect()
        };
        use RefAction::*;
        assert_eq!(
            codes(Dialect::Duckdb, Cascade, SetNull),
            ["duckdb_on_delete", "on_update_not_available"]
        );
        assert_eq!(
            codes(Dialect::Mysql, SetDefault, Cascade),
            ["on_delete_not_available"]
        );
        assert!(codes(Dialect::Postgres, SetDefault, SetDefault).is_empty());
    }
}
