//! Forward engineering: `CREATE TABLE` scripts per dialect.
//!
//! Tables are ordered so that parents come before children. A foreign key that
//! still points "forward" (a cycle) is added afterwards with `ALTER TABLE` on
//! PostgreSQL and MySQL; SQLite checks foreign keys only when rows change, so
//! it keeps them inline; DuckDB cannot add them later, so validation refuses
//! cycles there. A table's indexes and comments follow it at once: a foreign
//! key of a later table may refer to a unique index.

use std::collections::{BTreeMap, HashMap, HashSet};

use crate::dialect::{CommentStyle, ForeignKeys, GeneratedStyle, IdentityStyle};
use crate::model::{Cardinality, Column, DataModel, Dialect, Entity, Identity, Relationship};
use crate::names::Names;
use crate::types;
use crate::validate::{Issue, has_errors, validate};

pub fn quote(dialect: Dialect, ident: &str) -> String {
    dialect.profile().sql.ident(ident)
}

pub(crate) fn table_name(dialect: Dialect, e: &Entity) -> String {
    match &e.schema {
        Some(s) if dialect.profile().schemas && !s.is_empty() => {
            format!("{}.{}", quote(dialect, s), quote(dialect, &e.name))
        }
        _ => quote(dialect, &e.name),
    }
}

pub(crate) fn fk_relationships(model: &DataModel) -> impl Iterator<Item = &Relationship> {
    model
        .relationships
        .iter()
        .filter(|r| r.cardinality != Cardinality::ManyToMany)
}

/// Creation order: parents before children where possible (Kahn's
/// algorithm, ties broken by model order). Tables in a cycle come last.
pub(crate) fn creation_order(model: &DataModel) -> Vec<&Entity> {
    let index: HashMap<&str, usize> = model
        .entities
        .iter()
        .enumerate()
        .map(|(i, e)| (e.id.as_str(), i))
        .collect();
    let mut indegree = vec![0usize; model.entities.len()];
    let mut children: Vec<Vec<usize>> = vec![Vec::new(); model.entities.len()];
    let mut seen = HashSet::new();
    for r in fk_relationships(model) {
        if let (Some(&p), Some(&c)) = (index.get(r.parent.as_str()), index.get(r.child.as_str()))
            && p != c
            && seen.insert((p, c))
        {
            indegree[c] += 1;
            children[p].push(c);
        }
    }
    let mut ready: std::collections::BTreeSet<usize> =
        (0..indegree.len()).filter(|&i| indegree[i] == 0).collect();
    let mut order = Vec::new();
    let mut done = vec![false; model.entities.len()];
    while let Some(&i) = ready.iter().next() {
        ready.remove(&i);
        done[i] = true;
        order.push(i);
        for &c in &children[i] {
            indegree[c] -= 1;
            if indegree[c] == 0 {
                ready.insert(c);
            }
        }
    }
    order.extend((0..done.len()).filter(|&i| !done[i]));
    order.into_iter().map(|i| &model.entities[i]).collect()
}

/// Names of the tables in one foreign-key cycle, if any (self-references are
/// not cycles: every dialect accepts them inline).
pub fn fk_cycle(model: &DataModel) -> Option<Vec<String>> {
    let order = creation_order(model);
    let position: HashMap<&str, usize> = order
        .iter()
        .enumerate()
        .map(|(i, e)| (e.id.as_str(), i))
        .collect();
    let mut stuck: Vec<String> = Vec::new();
    for r in fk_relationships(model) {
        if let (Some(&p), Some(&c)) = (
            position.get(r.parent.as_str()),
            position.get(r.child.as_str()),
        ) && p > c
        {
            for id in [&r.child, &r.parent] {
                if let Some(e) = model.entity(id)
                    && !stuck.contains(&e.name)
                {
                    stuck.push(e.name.clone());
                }
            }
        }
    }
    (!stuck.is_empty()).then_some(stuck)
}

/// `CONSTRAINT … FOREIGN KEY …` for `CREATE TABLE` and `ALTER TABLE … ADD`.
pub(crate) fn fk_clause(model: &DataModel, r: &Relationship, names: &Names) -> Option<String> {
    let dialect = model.dialect;
    let parent = model.entity(&r.parent)?;
    let child = model.entity(&r.child)?;
    let mut child_cols = Vec::new();
    let mut parent_cols = Vec::new();
    for pair in &r.columns {
        child_cols.push(quote(dialect, &child.column(&pair.child)?.name));
        parent_cols.push(quote(dialect, &parent.column(&pair.parent)?.name));
    }
    let mut s = format!(
        "CONSTRAINT {} FOREIGN KEY ({}) REFERENCES {} ({})",
        quote(dialect, names.foreign_key(&r.id)),
        child_cols.join(", "),
        table_name(dialect, parent),
        parent_cols.join(", ")
    );
    for (clause, action) in [("DELETE", r.on_delete), ("UPDATE", r.on_update)] {
        if let Some(action) = action.sql() {
            s.push_str(&format!(" ON {clause} {action}"));
        }
    }
    Some(s)
}

/// Whether `r` refers from a table to a key of the same table that only an
/// index makes: the index is created after the table, so the foreign key
/// must be added after both.
pub(crate) fn refers_to_own_index(model: &DataModel, r: &Relationship) -> bool {
    let Some(e) = model.entity(&r.parent).filter(|_| r.parent == r.child) else {
        return false;
    };
    let used: HashSet<&str> = r.columns.iter().map(|p| p.parent.as_str()).collect();
    let key: HashSet<&str> = e.primary_key().iter().map(|c| c.id.as_str()).collect();
    let indexes = e.indexes.iter().filter(|i| i.unique);
    key != used
        && indexes
            .map(|i| i.columns.iter().map(String::as_str).collect::<HashSet<_>>())
            .any(|columns| columns == used)
}

/// The collation to write for `c`. Every engine has its own, so that of a
/// column of another one is left out.
pub(crate) fn collation(c: &Column, dialect: Dialect) -> Option<&str> {
    c.collation
        .as_deref()
        .filter(|_| c.native.is_none_or(|own| own == dialect))
}

/// Whether one pair of parentheses holds all of `sql`.
pub(crate) fn in_parentheses(sql: &str) -> bool {
    let mut depth = 0;
    let mut quote = None;
    for (i, c) in sql.char_indices() {
        match (quote, c) {
            (Some(q), c) if c == q => quote = None,
            (Some(_), _) => {}
            (None, '\'' | '"' | '`') => quote = Some(c),
            (None, '(') => depth += 1,
            (None, ')') => {
                depth -= 1;
                if depth == 0 {
                    return i + 1 == sql.len();
                }
            }
            (None, _) if depth == 0 => return false,
            _ => {}
        }
    }
    false
}

/// A number, a text or a word such as `CURRENT_TIMESTAMP`: what SQLite and
/// MySQL accept as a default without parentheses.
pub(crate) fn is_simple_default(sql: &str) -> bool {
    let lower = sql.to_ascii_lowercase();
    let text = lower.strip_prefix(['x', 'b']).unwrap_or(&lower);
    if text.len() >= 2 && text.starts_with('\'') && text.ends_with('\'') {
        return !text[1..text.len() - 1].replace("\'\'", "").contains('\'');
    }
    let number = |s: &str| {
        s.starts_with(|c: char| c.is_ascii_digit() || c == '.') && s.parse::<f64>().is_ok()
    };
    // `now()`, `current_timestamp(3)`
    let (word, call) = lower.split_at(lower.find('(').unwrap_or(lower.len()));
    let moment = ["current_timestamp", "now", "localtime", "localtimestamp"];
    ["null", "true", "false", "current_date", "current_time"].contains(&lower.as_str())
        || (moment.contains(&word.trim_end()) && (call.is_empty() || in_parentheses(call)))
        || number(lower.trim_start_matches(['+', '-']))
        || lower
            .strip_prefix("0x")
            .is_some_and(|h| h.chars().all(|c| c.is_ascii_hexdigit()))
}

/// A default that is the same for every row: what SQLite can give a column
/// it adds.
pub(crate) fn is_constant(sql: &str) -> bool {
    let sql = sql.trim();
    is_simple_default(sql) && !sql.to_ascii_lowercase().starts_with("current_")
}

/// A default as `dialect` accepts it. SQLite and MySQL take expressions only
/// in parentheses, and SQLite reports them without. `kind` is the type of the
/// column as `dialect` spells it.
pub(crate) fn default_sql(dialect: Dialect, sql: &str, kind: &str) -> String {
    let sql = sql.trim();
    let bare = match dialect {
        Dialect::Postgres | Dialect::Duckdb => true,
        Dialect::Sqlite => is_simple_default(sql) || in_parentheses(sql),
        Dialect::Mysql => {
            // There the date alone is an expression, and so is every value
            // of a TEXT, JSON or BLOB.
            let lower = sql.to_ascii_lowercase();
            let date = ["current_date", "current_time"].contains(&lower.as_str());
            let large = types::Kind::of(kind, Some(dialect)).is_large_object();
            in_parentheses(sql) || lower == "null" || (is_simple_default(sql) && !date && !large)
        }
    };
    if bare {
        sql.to_string()
    } else {
        format!("({sql})")
    }
}

/// `sql` with the precision of the type `kind` where it is the current time:
/// MySQL refuses `DATETIME(3) DEFAULT CURRENT_TIMESTAMP`.
fn with_precision(sql: &str, kind: &str, dialect: Dialect) -> String {
    let now = ["current_timestamp", "current_timestamp()", "now()"];
    let is_now = now.iter().any(|n| sql.trim().eq_ignore_ascii_case(n));
    match kind.find('(') {
        Some(i)
            if is_now
                && dialect == Dialect::Mysql
                && ["DATETIME", "TIMESTAMP"].contains(&kind[..i].to_uppercase().as_str()) =>
        {
            format!("CURRENT_TIMESTAMP{}", &kind[i..])
        }
        _ => sql.to_string(),
    }
}

/// The default `sql` of `c` for a dialect it was not written for: without
/// PostgreSQL's casts, with the standard word for the current time, and with
/// `TRUE` for the 1 of MySQL's `tinyint(1)`.
pub(crate) fn translated_default(c: &Column, sql: &str, dialect: Dialect) -> String {
    let mut sql = sql.trim();
    if c.native.is_none_or(|own| own == dialect) {
        return sql.to_string();
    }
    if !matches!(dialect, Dialect::Postgres | Dialect::Duckdb) {
        while let Some(i) = sql.rfind("::")
            && types::parse_type(&sql[i + 2..], Some(Dialect::Postgres)).is_ok()
        {
            sql = sql[..i].trim_end();
        }
    }
    let boolean = types::render_column(c, dialect).sql == "BOOLEAN";
    match sql.to_ascii_lowercase().as_str() {
        "now()" | "current_timestamp()" | "get_current_timestamp()" => "CURRENT_TIMESTAMP".into(),
        "curdate()" | "(curdate())" => "CURRENT_DATE".into(),
        "1" | "'1'" if boolean => "TRUE".into(),
        "0" | "'0'" if boolean => "FALSE".into(),
        _ => sql.to_string(),
    }
}

/// What `dialect` keeps of a comment: all but NUL, which no engine takes, and
/// at most as much as MySQL allows.
pub(crate) fn kept_comment(dialect: Dialect, text: &str, longest: usize) -> String {
    let kept = text.chars().filter(|&c| c != '\0');
    match dialect.profile().comments {
        CommentStyle::Inline => kept.take(longest).collect(),
        CommentStyle::Statement | CommentStyle::None => kept.collect(),
    }
}

fn comment_literal(dialect: Dialect, text: &str, longest: usize) -> String {
    let text = kept_comment(dialect, text, longest);
    dialect.profile().sql.literal(&text)
}

/// The description of `e` as MySQL writes a table's comment.
pub(crate) fn table_comment(e: &Entity) -> String {
    comment_literal(Dialect::Mysql, &e.description, MAX_TABLE_COMMENT)
}

/// The longest comments of MySQL.
pub(crate) const MAX_COLUMN_COMMENT: usize = 1_024;
pub(crate) const MAX_TABLE_COMMENT: usize = 2_048;

fn identity_clause(i: &Identity) -> String {
    let mut options = Vec::new();
    if let Some(n) = i.start.filter(|&n| n != 1) {
        options.push(format!("START WITH {n}"));
    }
    if let Some(n) = i.increment.filter(|&n| n != 1) {
        options.push(format!("INCREMENT BY {n}"));
    }
    let options = if options.is_empty() {
        String::new()
    } else {
        format!(" ({})", options.join(" "))
    };
    let when = if i.always { "ALWAYS" } else { "BY DEFAULT" };
    format!(" GENERATED {when} AS IDENTITY{options}")
}

/// The definition of a column, for `CREATE TABLE`, `ADD COLUMN` and
/// `MODIFY COLUMN`. Everything the dialect can say about it is in there,
/// except its keys.
pub(crate) fn column_line(c: &Column, dialect: Dialect) -> String {
    let profile = dialect.profile();
    let kind = types::render_column(c, dialect).sql;
    let mut s = format!("{} {}", quote(dialect, &c.name), kind);
    if let Some(name) = collation(c, dialect) {
        s.push_str(&format!(" COLLATE {name}"));
    }
    if let Some(x) = &c.expression {
        // PostgreSQL knows VIRTUAL since version 18: only a column that came
        // from there keeps it.
        let foreign = dialect == Dialect::Postgres && c.native != Some(dialect);
        let stored = profile.generated == GeneratedStyle::StoredOrVirtual
            && (c.stored != Some(false) || foreign);
        let kind = if stored { "STORED" } else { "VIRTUAL" };
        s.push_str(&format!(" GENERATED ALWAYS AS ({x}) {kind}"));
    }
    if let (Some(i), IdentityStyle::Standard) = (&c.identity, profile.identity) {
        s.push_str(&identity_clause(i));
    }
    if !c.nullable {
        s.push_str(" NOT NULL");
    } else if dialect == Dialect::Mysql && !c.primary_key && types::is_moment(c, dialect) {
        // Without the word, older servers make a TIMESTAMP NOT NULL and
        // give it a default.
        s.push_str(" NULL");
    }
    if let Some(d) = &c.default_value {
        let d = translated_default(c, d, dialect);
        let d = with_precision(&d, &kind, dialect);
        s.push_str(&format!(" DEFAULT {}", default_sql(dialect, &d, &kind)));
    }
    if let (Some(x), Dialect::Mysql) = (&c.on_update, dialect) {
        s.push_str(&format!(" ON UPDATE {}", with_precision(x, &kind, dialect)));
    }
    if c.identity.is_some() && profile.identity == IdentityStyle::AutoIncrement {
        s.push_str(" AUTO_INCREMENT");
    }
    if !c.description.is_empty() && profile.comments == CommentStyle::Inline {
        s.push_str(&format!(
            " COMMENT {}",
            comment_literal(dialect, &c.description, MAX_COLUMN_COMMENT)
        ));
    }
    s
}

/// `CREATE TABLE` for one entity: columns, primary key, unique sets (one-to-one
/// foreign keys included), checks and the given foreign-key clauses.
pub(crate) fn create_table(
    model: &DataModel,
    e: &Entity,
    names: &Names,
    fks: Vec<String>,
) -> String {
    let d = model.dialect;
    // There the key belongs into the column's definition.
    let inline_key = d.profile().identity == IdentityStyle::PrimaryKey
        && e.primary_key()
            .first()
            .is_some_and(|c| c.identity.is_some());
    let mut lines: Vec<String> = e
        .columns
        .iter()
        .map(|c| {
            let mut line = column_line(c, d);
            if inline_key && c.primary_key {
                line.push_str(" PRIMARY KEY AUTOINCREMENT");
            }
            line
        })
        .collect();
    let columns = |ids: &[&str]| {
        let columns = ids.iter().filter_map(|id| e.column(id));
        let columns: Vec<String> = columns.map(|c| quote(d, &c.name)).collect();
        columns.join(", ")
    };
    let pk: Vec<&str> = e.primary_key().iter().map(|c| c.id.as_str()).collect();
    if !pk.is_empty() && !inline_key {
        lines.push(format!("PRIMARY KEY ({})", columns(&pk)));
    }
    let sorted = |ids: &[&str]| {
        let mut ids: Vec<String> = ids.iter().map(|s| s.to_string()).collect();
        ids.sort_unstable();
        ids
    };
    // Every set of columns once, whatever makes it unique.
    let mut unique: HashSet<Vec<String>> = HashSet::from([sorted(&pk)]);
    for i in e.indexes.iter().filter(|i| i.unique) {
        let ids: Vec<&str> = i.columns.iter().map(String::as_str).collect();
        unique.insert(sorted(&ids));
    }
    let named = |name: &str| match name {
        "" => String::new(),
        name => format!("CONSTRAINT {} ", quote(d, name)),
    };
    for (n, key) in e.uniques.iter().enumerate() {
        let ids: Vec<&str> = key.columns.iter().map(String::as_str).collect();
        if unique.insert(sorted(&ids)) {
            let name = named(names.unique(&e.id, n));
            lines.push(format!("{name}UNIQUE ({})", columns(&ids)));
        }
    }
    let single = e.columns.iter().filter(|c| c.unique);
    let single = single.map(|c| vec![c.id.as_str()]);
    // One-to-one: the child's foreign key must be unique.
    let one_to_one = fk_relationships(model)
        .filter(|r| r.cardinality == Cardinality::OneToOne && r.child == e.id)
        .map(|r| r.columns.iter().map(|p| p.child.as_str()).collect());
    for ids in single.chain(one_to_one) {
        if unique.insert(sorted(&ids)) {
            lines.push(format!("UNIQUE ({})", columns(&ids)));
        }
    }
    for (n, check) in e.checks.iter().enumerate() {
        let name = named(names.check(&e.id, n));
        lines.push(format!("{name}CHECK ({})", check.expression));
    }
    lines.extend(fks);
    let comment = match d.profile().comments {
        CommentStyle::Inline if !e.description.is_empty() => format!(
            " COMMENT={}",
            comment_literal(d, &e.description, MAX_TABLE_COMMENT)
        ),
        _ => String::new(),
    };
    format!(
        "\nCREATE TABLE {} (\n    {}\n){comment};\n",
        table_name(d, e),
        lines.join(",\n    ")
    )
}

/// `CREATE INDEX` for index `n` of `e`.
pub(crate) fn create_index(d: Dialect, e: &Entity, names: &Names, n: usize) -> Option<String> {
    let index = e.indexes.get(n)?;
    let columns = index.columns.iter().filter_map(|id| e.column(id));
    let columns: Vec<String> = columns.map(|c| quote(d, &c.name)).collect();
    Some(format!(
        "CREATE {}INDEX {} ON {} ({});",
        if index.unique { "UNIQUE " } else { "" },
        quote(d, names.index(&e.id, n)),
        table_name(d, e),
        columns.join(", ")
    ))
}

/// `COMMENT ON` for a table, or for its column `c`. `None` where comments
/// are not statements, or without a description.
pub(crate) fn comment_on(d: Dialect, e: &Entity, c: Option<&Column>) -> Option<String> {
    if d.profile().comments != CommentStyle::Statement {
        return None;
    }
    let table = table_name(d, e);
    let (what, text) = match c {
        Some(c) => (
            format!("COLUMN {table}.{}", quote(d, &c.name)),
            &c.description,
        ),
        None => (format!("TABLE {table}"), &e.description),
    };
    (!text.is_empty()).then(|| {
        let text = comment_literal(d, text, MAX_TABLE_COMMENT);
        format!("COMMENT ON {what} IS {text};")
    })
}

/// The comments of a new table.
pub(crate) fn comments(d: Dialect, e: &Entity) -> impl Iterator<Item = String> {
    std::iter::once(None)
        .chain(e.columns.iter().map(Some))
        .filter_map(move |c| comment_on(d, e, c))
}

/// DDL for the whole model. Refused (with the blocking issues) when the
/// model has validation errors.
pub fn generate(model: &DataModel) -> Result<String, Vec<Issue>> {
    let issues = validate(model);
    if has_errors(&issues) {
        return Err(issues
            .into_iter()
            .filter(|i| i.severity == crate::validate::Severity::Error)
            .collect());
    }
    let d = model.dialect;
    let names = Names::new(model, None);
    let order = creation_order(model);
    let position: HashMap<&str, usize> = order
        .iter()
        .enumerate()
        .map(|(i, e)| (e.id.as_str(), i))
        .collect();

    // Foreign keys grouped by child table; forward references deferred.
    let mut inline: BTreeMap<usize, Vec<String>> = BTreeMap::new();
    let mut deferred: Vec<String> = Vec::new();
    for r in fk_relationships(model) {
        let (Some(&p), Some(&c)) = (
            position.get(r.parent.as_str()),
            position.get(r.child.as_str()),
        ) else {
            continue;
        };
        let Some(clause) = fk_clause(model, r, &names) else {
            continue;
        };
        let later = p > c || refers_to_own_index(model, r);
        if later && d.profile().foreign_keys == ForeignKeys::Alterable {
            deferred.push(format!(
                "ALTER TABLE {} ADD {clause};",
                table_name(d, order[c])
            ));
        } else {
            inline.entry(c).or_default().push(clause);
        }
    }

    let mut out = format!(
        "-- {} ({})\n-- Generated by handuFORGE.\n",
        comment_text(&model.name),
        d.token()
    );
    for (i, e) in order.iter().enumerate() {
        out.push_str(&create_table(
            model,
            e,
            &names,
            inline.remove(&i).unwrap_or_default(),
        ));
        let indexes = (0..e.indexes.len()).filter_map(|n| create_index(d, e, &names, n));
        for s in indexes.chain(comments(d, e)) {
            out.push_str(&s);
            out.push('\n');
        }
    }
    if !deferred.is_empty() {
        out.push('\n');
        for s in deferred {
            out.push_str(&s);
            out.push('\n');
        }
    }
    Ok(out)
}

/// Text for a `--` comment: line breaks and other control characters
/// become spaces, so a name (which can come from a shared project file)
/// can never end the comment and start a statement.
pub fn comment_text(text: &str) -> String {
    text.chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::*;

    use crate::tests_support::shop;

    #[test]
    fn sqlite_ddl_orders_parents_first() {
        let mut m = shop();
        m.entities.reverse();
        let ddl = generate(&m).expect("valid");
        let c = ddl.find("CREATE TABLE \"customers\"").expect("customers");
        let o = ddl.find("CREATE TABLE \"orders\"").expect("orders");
        assert!(c < o, "{ddl}");
        assert!(ddl.contains("CONSTRAINT \"fk_orders_customers\" FOREIGN KEY (\"customer_id\") REFERENCES \"customers\" (\"id\")"), "{ddl}");
        assert!(ddl.contains("\"total\" NUMERIC(10,2)"), "{ddl}");
    }

    #[test]
    fn mysql_uses_backticks_and_its_types() {
        let mut m = shop();
        m.dialect = Dialect::Mysql;
        m.entities[0].schema = Some("shop".into());
        let ddl = generate(&m).expect("valid");
        assert!(ddl.contains("CREATE TABLE `shop`.`customers`"), "{ddl}");
        assert!(ddl.contains("`id` INT NOT NULL"), "{ddl}");
        assert!(
            ddl.contains("REFERENCES `shop`.`customers` (`id`)"),
            "{ddl}"
        );
    }

    #[test]
    fn cycles_are_deferred_on_postgres_and_refused_on_duckdb() {
        let mut m = shop();
        m.dialect = Dialect::Postgres;
        let mut fav = Column::new("c9", "favourite_order", "integer");
        fav.unique = false;
        m.entities[0].columns.push(fav);
        m.relationships.push(Relationship {
            name: "fk_fav".into(),
            cardinality: Cardinality::OneToOne,
            columns: vec![ColumnPair {
                parent: "c3".into(),
                child: "c9".into(),
            }],
            on_delete: RefAction::SetNull,
            ..Relationship::new("r2", "e2", "e1")
        });
        let ddl = generate(&m).expect("valid");
        assert!(ddl.contains("ALTER TABLE"), "{ddl}");
        assert!(ddl.contains("ON DELETE SET NULL"), "{ddl}");
        assert!(
            ddl.contains("UNIQUE (\"favourite_order\")"),
            "one-to-one makes the key unique: {ddl}"
        );

        m.dialect = Dialect::Duckdb;
        let errors = generate(&m).expect_err("cycle");
        assert!(
            errors.iter().any(|e| e.code == "foreign_key_cycle"),
            "{errors:?}"
        );
    }

    #[test]
    fn calculated_columns_and_defaults() {
        let mut m = shop();
        m.entities[1].columns.push(Column {
            expression: Some("total * 1.2".into()),
            ..Column::new("c8", "gross", "decimal(10,2)")
        });
        m.entities[1].columns[2].default_value = Some("0".into());
        let ddl = generate(&m).expect("valid");
        assert!(
            ddl.contains("\"gross\" NUMERIC(10,2) GENERATED ALWAYS AS (total * 1.2) STORED"),
            "{ddl}"
        );
        assert!(ddl.contains("\"total\" NUMERIC(10,2) DEFAULT 0"), "{ddl}");
    }

    #[test]
    fn invalid_models_are_refused() {
        let mut m = shop();
        m.relationships[0].cardinality = Cardinality::ManyToMany;
        assert!(generate(&m).is_err());
    }

    /// Security scan F9: SQLite reads `[` up to the next `]` as a name, so
    /// a default of `[x` used to swallow the next column's quotes and let a
    /// column name end the statement and start another.
    #[test]
    fn sqlite_bracket_default_cannot_open_a_name() {
        let mut m = shop();
        m.entities[1].columns[2].default_value = Some("[x".into());
        m.entities[1]
            .columns
            .push(Column::new("c9", "]);DROP TABLE users;--", "integer"));
        match generate(&m) {
            Err(issues) => assert!(
                issues.iter().any(|i| i.code == "invalid_default"),
                "{issues:?}"
            ),
            Ok(ddl) => {
                let db = rusqlite::Connection::open_in_memory().expect("db");
                db.execute_batch("CREATE TABLE users (id INTEGER)")
                    .expect("users");
                let ran = db.execute_batch(&ddl);
                let left: i64 = db
                    .query_row(
                        "SELECT count(*) FROM sqlite_master WHERE name = 'users'",
                        [],
                        |r| r.get(0),
                    )
                    .expect("count");
                panic!("DDL generated ({ran:?}; users tables left: {left}):\n{ddl}");
            }
        }
    }

    #[test]
    fn identifiers_are_quoted() {
        let mut m = shop();
        m.entities[0].name = "we\"ird".into();
        let ddl = generate(&m).expect("valid");
        assert!(ddl.contains("CREATE TABLE \"we\"\"ird\""), "{ddl}");
    }

    fn table(id: &str, name: &str, columns: Vec<Column>) -> Entity {
        Entity {
            columns,
            ..Entity::new(id, name)
        }
    }

    fn key(id: &str) -> Column {
        Column {
            primary_key: true,
            nullable: false,
            ..Column::new(id, "id", "integer")
        }
    }

    fn relation(id: &str, parent: (&str, &str), child: (&str, &str)) -> Relationship {
        Relationship {
            columns: vec![ColumnPair {
                parent: parent.1.into(),
                child: child.1.into(),
            }],
            ..Relationship::new(id, parent.0, child.0)
        }
    }

    /// Two keys to one table had the same name, which PostgreSQL and MySQL
    /// refuse (HDS-159); a long name was cut inside a character.
    #[test]
    fn unnamed_foreign_keys_get_names_the_database_accepts() {
        for d in [Dialect::Postgres, Dialect::Mysql] {
            let mut m = DataModel::new("m", "m", d);
            let long = format!("a{}", "ä".repeat(30));
            m.entities = vec![
                table("a", "addresses", vec![key("a1")]),
                table(
                    "o",
                    &long,
                    vec![
                        key("o1"),
                        Column::new("o2", "ship", "integer"),
                        Column::new("o3", "bill", "integer"),
                    ],
                ),
            ];
            m.relationships = vec![
                relation("r1", ("a", "a1"), ("o", "o2")),
                relation("r2", ("a", "a1"), ("o", "o3")),
            ];
            let ddl = generate(&m).expect("valid");
            let names: Vec<&str> = ddl
                .lines()
                .filter_map(|l| l.trim().strip_prefix("CONSTRAINT "))
                .filter_map(|l| l.split(" FOREIGN").next())
                .collect();
            assert_eq!(names.len(), 2, "{ddl}");
            assert_ne!(names[0], names[1]);
            for n in names {
                let limit = d.profile().max_name.expect("limited");
                assert!(limit.fits(&n[1..n.len() - 1]), "{n}");
            }
        }
    }

    /// The new properties, as each dialect writes them.
    #[test]
    fn identities_keys_indexes_checks_and_comments() {
        let mut m = shop();
        m.entities[0].description = "It's a customer".into();
        m.entities[0].columns[0].identity = Some(Identity {
            start: Some(100),
            ..Identity::default()
        });
        let orders = &mut m.entities[1];
        orders.columns[1].description = "Who".into();
        orders.uniques.push(UniqueKey {
            name: "uq_orders".into(),
            columns: vec!["c4".into(), "c5".into()],
        });
        orders.indexes.push(ModelIndex {
            name: String::new(),
            columns: vec!["c5".into()],
            unique: false,
        });
        orders.checks.push(ModelCheck {
            name: "positive".into(),
            expression: "total > 0".into(),
        });
        m.relationships[0].on_update = RefAction::Cascade;
        let ddl = |d: Dialect| {
            let mut m = m.clone();
            m.dialect = d;
            if d == Dialect::Duckdb {
                m.relationships[0].on_update = RefAction::NoAction;
            }
            generate(&m).unwrap_or_else(|e| panic!("{d:?} {e:?}"))
        };
        let pg = ddl(Dialect::Postgres);
        for part in [
            "\"id\" INTEGER GENERATED BY DEFAULT AS IDENTITY (START WITH 100) NOT NULL",
            "COMMENT ON TABLE \"customers\" IS 'It''s a customer';",
            "COMMENT ON COLUMN \"orders\".\"customer_id\" IS 'Who';",
            "CONSTRAINT \"uq_orders\" UNIQUE (\"customer_id\", \"total\")",
            "CONSTRAINT \"positive\" CHECK (total > 0)",
            "CREATE INDEX \"ix_orders_total\" ON \"orders\" (\"total\");",
            "REFERENCES \"customers\" (\"id\") ON UPDATE CASCADE",
        ] {
            assert!(pg.contains(part), "{part}\n{pg}");
        }
        let my = ddl(Dialect::Mysql);
        for part in [
            "`id` INT NOT NULL AUTO_INCREMENT",
            ") COMMENT='It''s a customer';",
            "`customer_id` INT COMMENT 'Who'",
        ] {
            assert!(my.contains(part), "{part}\n{my}");
        }
        let lite = ddl(Dialect::Sqlite);
        assert!(
            lite.contains("\"id\" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT"),
            "{lite}"
        );
        assert_eq!(lite.matches("PRIMARY KEY").count(), 2, "{lite}");
        let db = rusqlite::Connection::open_in_memory().expect("db");
        db.execute_batch(&lite).expect("SQLite runs it");
        let duck = ddl(Dialect::Duckdb);
        assert!(!duck.contains("IDENTITY"), "{duck}");
        let db = duckdb::Connection::open_in_memory().expect("db");
        db.execute_batch(&duck).expect("DuckDB runs it");
    }

    /// A set of columns is made unique once.
    #[test]
    fn unique_sets_are_not_repeated() {
        let mut m = shop();
        m.relationships[0].cardinality = Cardinality::OneToOne;
        m.entities[1].columns[1].unique = true;
        m.entities[1].uniques.push(UniqueKey {
            name: String::new(),
            columns: vec!["c4".into()],
        });
        let ddl = generate(&m).expect("valid");
        assert_eq!(ddl.matches("UNIQUE").count(), 1, "{ddl}");
    }

    #[test]
    fn expression_defaults_are_in_parentheses_where_needed() {
        for (d, sql, written) in [
            (Dialect::Sqlite, "1+1", "(1+1)"),
            (Dialect::Sqlite, "(1) + (2)", "((1) + (2))"),
            (Dialect::Sqlite, "-1.5", "-1.5"),
            (Dialect::Sqlite, "'it''s'", "'it''s'"),
            (Dialect::Sqlite, "'a' || 'b'", "('a' || 'b')"),
            (Dialect::Sqlite, "CURRENT_TIMESTAMP", "CURRENT_TIMESTAMP"),
            (Dialect::Mysql, "(curdate())", "(curdate())"),
            (Dialect::Mysql, "uuid()", "(uuid())"),
            (
                Dialect::Mysql,
                "current_timestamp(3)",
                "current_timestamp(3)",
            ),
            (Dialect::Mysql, "b'0'", "b'0'"),
            (Dialect::Postgres, "1+1", "1+1"),
        ] {
            assert_eq!(default_sql(d, sql, "INTEGER"), written);
        }
    }
}
