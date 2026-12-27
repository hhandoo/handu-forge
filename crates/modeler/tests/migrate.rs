//! Diff-to-ALTER against real databases: create a schema, reverse-engineer
//! it, edit the model, apply the migration plan step by step, reverse-engineer
//! again and check that a second diff finds nothing left to do.
//!
//! SQLite and DuckDB always run, the servers when they are set (`common`).

mod common;

use common::{Target, unique};
use hds_modeler::*;

fn reverse(t: &mut Target, tables: &[String]) -> DataModel {
    let r = reverse_engineer(
        t.conn.as_mut(),
        &t.database,
        t.schema.as_deref(),
        Some(tables),
        "m",
        "Migration",
    )
    .expect("reverse");
    assert!(
        r.unresolved_foreign_keys.is_empty(),
        "{:?}",
        r.unresolved_foreign_keys
    );
    r.model
}

fn entity_mut<'a>(m: &'a mut DataModel, name: &str) -> &'a mut Entity {
    m.entities.iter_mut().find(|e| e.name == name).expect(name)
}

/// The scenario shared by every engine. `alter_types` is false for SQLite,
/// which cannot change a column type without a rebuild.
fn scenario(t: &mut Target, prefix: &str, alter_types: bool) {
    // DuckDB foreign keys support neither CASCADE nor SET NULL.
    let duckdb = t.dialect() == Dialect::Duckdb;
    let mysql = t.dialect() == Dialect::Mysql;
    let q = |n: &str| {
        if mysql {
            format!("`{prefix}{n}`")
        } else {
            format!("\"{prefix}{n}\"")
        }
    };
    let (customers, orders) = (q("customers"), q("orders"));
    for name in ["payments", "orders", "customers"] {
        t.run(&format!("DROP TABLE IF EXISTS {}", q(name)));
    }
    t.run(&format!(
            "CREATE TABLE {customers} (id INTEGER NOT NULL PRIMARY KEY, name VARCHAR(80), legacy VARCHAR(20))"
        ));
    t.run(&format!(
            "CREATE TABLE {orders} (id INTEGER NOT NULL PRIMARY KEY, customer_id INTEGER, total DECIMAL(10,2), \
             CONSTRAINT {prefix}fk_orders_customers FOREIGN KEY (customer_id) REFERENCES {customers} (id))"
        ));
    t.run(&format!(
        "INSERT INTO {customers} (id, name, legacy) VALUES (1, 'Ada', 'x')"
    ));
    t.run(&format!(
        "INSERT INTO {orders} (id, customer_id, total) VALUES (10, 1, 12.50)"
    ));

    let names: Vec<String> = ["customers", "orders", "payments"]
        .iter()
        .map(|n| format!("{prefix}{n}"))
        .collect();
    let live = reverse(t, &names);
    assert_eq!(live.entities.len(), 2);
    let first = diff(&live, &live, DiffOptions::default()).expect("valid");
    assert!(
        first.steps.is_empty(),
        "a fresh import needs no changes: {first:?}"
    );

    // Edit the model as a user would.
    let mut model = live.clone();
    let c = entity_mut(&mut model, &format!("{prefix}customers"));
    c.columns.retain(|col| col.name != "legacy");
    c.columns.push(Column::new("x1", "email", "varchar(200)"));
    let o = entity_mut(&mut model, &format!("{prefix}orders"));
    o.columns.push(Column {
        default_value: Some("'none'".into()),
        ..Column::new("x2", "note", "varchar(40)")
    });
    if alter_types {
        let total = o
            .columns
            .iter_mut()
            .find(|col| col.name == "total")
            .expect("total");
        total.data_type = "decimal(12,2)".into();
    }
    let order_id = o.id.clone();
    let order_pk = o
        .columns
        .iter()
        .find(|col| col.name == "id")
        .expect("id")
        .id
        .clone();
    let schema = o.schema.clone();
    model.entities.push(Entity {
        schema,
        role: EntityRole::Fact,
        columns: vec![
            Column {
                primary_key: true,
                nullable: false,
                ..Column::new("p1", "id", "integer")
            },
            Column::new("p2", "order_id", "integer"),
            Column {
                nullable: false,
                default_value: Some("0".into()),
                ..Column::new("p3", "amount", "decimal(10,2)")
            },
        ],
        ..Entity::new("pay", format!("{prefix}payments"))
    });
    model.relationships.push(Relationship {
        name: format!("{prefix}fk_payments_orders"),
        columns: vec![ColumnPair {
            parent: order_pk,
            child: "p2".into(),
        }],
        on_delete: if duckdb {
            RefAction::NoAction
        } else {
            RefAction::Cascade
        },
        ..Relationship::new("rp", order_id, "pay")
    });

    let plan = diff(&model, &live, DiffOptions::default()).expect("valid");
    // Only expected engine limits are left for the user; on DuckDB that is the
    // referenced customers table, which it cannot alter.
    let expected_manual = |m: &[String]| {
        if duckdb {
            m.len() == 2 && m.iter().all(|x| x.contains("DuckDB cannot alter"))
        } else {
            m.is_empty()
        }
    };
    assert!(expected_manual(&plan.manual), "{:?}", plan.manual);
    assert_eq!(
        plan.has_destructive(),
        !duckdb,
        "dropping `legacy` is flagged"
    );
    for step in &plan.steps {
        t.run(&step.sql);
    }

    let after = reverse(t, &names);
    let again = diff(&model, &after, DiffOptions::default()).expect("valid");
    assert!(
        again.steps.is_empty(),
        "{}: still differs after applying:\n{}",
        t.conn.driver().label(),
        again.script()
    );
    assert!(expected_manual(&again.manual), "{:?}", again.manual);

    // The existing rows survived and the new column got its default.
    let note = t.value(&format!("SELECT note FROM {orders} WHERE id = 10"));
    assert_eq!(note.as_deref(), Some("none"));

    for name in ["payments", "orders", "customers"] {
        t.run(&format!("DROP TABLE IF EXISTS {}", q(name)));
    }
}

#[test]
fn sqlite_migration() {
    scenario(&mut common::sqlite(), "", false);
}

#[test]
fn duckdb_migration() {
    scenario(&mut common::duckdb(), "", true);
}

#[test]
fn postgres_migration() {
    if let Some(mut t) = common::postgres() {
        scenario(&mut t, &unique(""), true);
    }
}

#[test]
fn mysql_migration() {
    if let Some(mut t) = common::mysql() {
        scenario(&mut t, &unique(""), true);
    }
}

fn column<'a>(m: &'a mut DataModel, table: &str, name: &str) -> &'a mut Column {
    let e = entity_mut(m, table);
    e.columns.iter_mut().find(|c| c.name == name).expect(name)
}

/// HDS-156: a change of one property of a column keeps the others.
#[test]
fn mysql_changes_keep_the_other_properties() {
    let Some(mut t) = common::mysql() else {
        return;
    };
    let (parent, child) = (unique("keep"), unique("keep_child"));
    t.run(&format!("DROP TABLE IF EXISTS {child}, {parent}"));
    t.run(&format!(
        "CREATE TABLE {parent} (id INT NOT NULL AUTO_INCREMENT PRIMARY KEY COMMENT 'Num''ber', \
         label VARCHAR(20) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin DEFAULT 'Q' COMMENT 'Text', \
         seen TIMESTAMP NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT 'Time', \
         hidden INT INVISIBLE, amount DECIMAL(8,2)) COMMENT = 'Table'"
    ));
    t.run(&format!(
        "CREATE TABLE {child} (id INT NOT NULL PRIMARY KEY, parent_id INT NOT NULL, \
         CONSTRAINT {child}_fk FOREIGN KEY (parent_id) REFERENCES {parent} (id) ON DELETE CASCADE)"
    ));
    t.run(&format!("INSERT INTO {parent} (label) VALUES ('Ab')"));
    t.run(&format!("INSERT INTO {child} VALUES (1, 1)"));
    let live = t.import(&[&parent, &child]).model;
    assert!(t.plan(&live).is_empty(), "{:?}", t.plan(&live));

    let mut model = live.clone();
    column(&mut model, &parent, "id").data_type = "bigint".into();
    column(&mut model, &child, "parent_id").data_type = "bigint".into();
    column(&mut model, &parent, "label").data_type = "varchar(30)".into();
    column(&mut model, &parent, "seen").data_type = "timestamp(3)".into();
    column(&mut model, &parent, "seen").default_value = Some("CURRENT_TIMESTAMP(3)".into());
    column(&mut model, &parent, "seen").on_update = Some("CURRENT_TIMESTAMP(3)".into());
    // What the model does not say stays, too.
    for c in &mut entity_mut(&mut model, &parent).columns {
        c.description.clear();
    }
    column(&mut model, &parent, "id").identity = None;
    column(&mut model, &parent, "label").collation = None;
    let plan = t.plan(&model);
    assert!(!plan.has_destructive(), "{plan:?}");
    for step in &plan.steps {
        t.run(&step.sql);
    }
    let again = t.plan(&model);
    assert!(again.steps.is_empty(), "{}", again.script());

    let mut after = t.import(&[&parent, &child]).model;
    let id = column(&mut after, &parent, "id").clone();
    assert!(id.data_type.starts_with("bigint"), "{}", id.data_type);
    assert!(id.identity.is_some(), "AUTO_INCREMENT survives");
    assert_eq!(id.description, "Num'ber");
    let label = column(&mut after, &parent, "label").clone();
    assert_eq!(label.data_type, "varchar(30)");
    assert_eq!(label.collation.as_deref(), Some("utf8mb4_bin"));
    assert_eq!(
        (label.default_value.as_deref(), label.description.as_str()),
        (Some("'Q'"), "Text")
    );
    let seen = column(&mut after, &parent, "seen").clone();
    assert_eq!(seen.data_type, "timestamp(3)");
    assert!(seen.on_update.is_some() && seen.nullable, "{seen:?}");
    assert_eq!(seen.description, "Time");
    assert_eq!(after.entities[0].description, "Table");
    assert_eq!(after.relationships.len(), 1, "the foreign key came back");
    assert_eq!(after.relationships[0].on_delete, RefAction::Cascade);
    t.run(&format!("INSERT INTO {parent} (label) VALUES ('c')"));
    let next = t.value(&format!("SELECT max(id) FROM {parent}"));
    assert_eq!(next.as_deref(), Some("2"));

    // The model cannot hold INVISIBLE, and a change would undo it.
    column(&mut model, &parent, "hidden").data_type = "bigint".into();
    let plan = t.plan(&model);
    assert!(plan.steps.is_empty(), "{plan:?}");
    assert!(
        plan.manual.iter().any(|m| m.contains("INVISIBLE")),
        "{plan:?}"
    );
    t.run(&format!("DROP TABLE {child}, {parent}"));
}

/// A key whose types become another kind on both sides, and a default in the
/// way of its column's new type.
#[test]
fn postgres_changes_types_under_a_foreign_key() {
    let Some(mut t) = common::postgres() else {
        return;
    };
    let (parent, child) = (unique("tp"), unique("tc"));
    t.run(&format!("DROP TABLE IF EXISTS {child}, {parent}"));
    t.run(&format!(
        "CREATE TABLE {parent} (id INTEGER PRIMARY KEY, label VARCHAR(5) COLLATE \"C\")"
    ));
    t.run(&format!(
        "CREATE TABLE {child} (id INTEGER PRIMARY KEY, p INTEGER DEFAULT 7 REFERENCES {parent} (id) ON UPDATE CASCADE)"
    ));
    t.run(&format!("INSERT INTO {parent} VALUES (7, 'a')"));
    t.run(&format!("INSERT INTO {child} (id) VALUES (1)"));
    let mut model = t.import(&[&parent, &child]).model;
    column(&mut model, &parent, "id").data_type = "text".into();
    column(&mut model, &child, "p").data_type = "text".into();
    column(&mut model, &child, "p").default_value = Some("'8'".into());
    column(&mut model, &parent, "label").data_type = "character varying(9)".into();
    let plan = t.apply(&model);
    assert!(plan.manual.is_empty(), "{plan:?}");
    assert_eq!(
        t.value(&format!("SELECT p FROM {child}")).as_deref(),
        Some("7")
    );
    let after = t.import(&[&parent, &child]).model;
    assert_eq!(after.relationships[0].on_update, RefAction::Cascade);
    let mut after = after;
    let label = column(&mut after, &parent, "label");
    assert_eq!(label.collation.as_deref(), Some("\"C\""));
    t.run(&format!("DROP TABLE {child}, {parent}"));
}

/// `ON DELETE` was read, and a difference was not noticed.
#[test]
fn foreign_key_actions_are_changed() {
    for t in [common::postgres(), common::mysql()] {
        let Some(mut t) = t else { continue };
        let (parent, child) = (unique("ap"), unique("ac"));
        t.run(&format!("DROP TABLE IF EXISTS {child}, {parent}"));
        t.run(&format!("CREATE TABLE {parent} (id INTEGER PRIMARY KEY)"));
        t.run(&format!(
            "CREATE TABLE {child} (id INTEGER PRIMARY KEY, p INTEGER, \
             CONSTRAINT {child}_fk FOREIGN KEY (p) REFERENCES {parent} (id) ON UPDATE CASCADE)"
        ));
        let mut model = t.import(&[&parent, &child]).model;
        assert!(t.plan(&model).is_empty());
        model.relationships[0].on_delete = RefAction::SetNull;
        assert_eq!(t.apply(&model).steps.len(), 2);
        let after = t.import(&[&parent, &child]).model;
        let r = &after.relationships[0];
        assert_eq!(
            (r.on_delete, r.on_update),
            (RefAction::SetNull, RefAction::Cascade)
        );
        t.run(&format!("DROP TABLE {child}, {parent}"));
    }
}

/// HDS-157: only the model's tables are read, in every schema it uses, and
/// what could not be read is neither created nor dropped.
#[test]
fn postgres_compares_every_schema_of_the_model() {
    let Some(mut t) = common::postgres() else {
        return;
    };
    let (a, b) = (unique("a"), unique("b"));
    for s in [&a, &b] {
        t.run(&format!(
            "DROP SCHEMA IF EXISTS {s} CASCADE; CREATE SCHEMA {s}"
        ));
    }
    t.run(&format!(
        "CREATE TABLE {a}.customers (id INTEGER PRIMARY KEY); \
         CREATE TABLE {b}.customers (id INTEGER PRIMARY KEY, note TEXT); \
         CREATE TABLE {b}.orders (id INTEGER PRIMARY KEY, c INTEGER, FOREIGN KEY (c) REFERENCES {a}.customers (id)); \
         CREATE TABLE {b}.extra (id INTEGER PRIMARY KEY); \
         CREATE TABLE {b}.extra_child (id INTEGER PRIMARY KEY, e INTEGER REFERENCES {b}.extra (id)); \
         CREATE VIEW {b}.seen AS SELECT 1 AS id"
    ));
    let at = |schema: &str, name: &str| TableRef {
        schema: Some(schema.into()),
        name: name.into(),
    };
    let database = t.database.clone();
    let mut import = |tables: Vec<TableRef>| {
        let opts = ImportOptions {
            dialect: Dialect::Postgres,
            database: database.clone(),
            tables,
            model_id: "m".into(),
            model_name: "Two schemas".into(),
        };
        let conn = &mut t.conn;
        import_tables(
            &mut |schema, names| conn.describe_many(&database, schema, names),
            &opts,
            &mut |_| true,
        )
        .expect("import")
    };
    let report = import(vec![
        at(&b, "orders"),
        at(&b, "customers"),
        at(&a, "customers"),
        at(&b, "gone"),
    ]);
    assert_eq!(report.skipped.len(), 1, "{:?}", report.skipped);
    let mut model = report.model;
    let parent = &model.relationships[0].parent;
    let parent = model.entity(parent).expect("parent");
    assert_eq!(parent.qualified_name(), format!("{a}.customers"));

    let table = |id: &str, schema: &str, name: &str| Entity {
        schema: Some(schema.into()),
        columns: vec![Column {
            primary_key: true,
            nullable: false,
            ..Column::new(format!("{id}c"), "id", "integer")
        }],
        ..Entity::new(id, name)
    };
    model.entities.push(table("n1", &a, "fresh"));
    model.entities.push(table("n2", &b, "seen"));
    model.entities.push(table("n3", &unique("nowhere"), "lost"));
    let live = t.read(&model, DiffOptions::default());
    let names: Vec<&str> = live
        .model
        .entities
        .iter()
        .map(|e| e.name.as_str())
        .collect();
    assert_eq!(names, ["customers", "customers", "orders"]);
    assert_eq!(live.extra_tables.len(), 2, "{:?}", live.extra_tables);
    let plan = diff_live(&model, &live, DiffOptions::default()).expect("valid");
    assert_eq!(plan.steps.len(), 1, "{plan:?}");
    assert!(
        plan.steps[0]
            .sql
            .starts_with(&format!("CREATE TABLE \"{a}\".\"fresh\""))
    );
    let says = |text: &str| plan.manual.iter().any(|m| m.contains(text));
    assert!(says("seen was not read (a view has this name)"), "{plan:?}");
    assert!(
        says("lost was not read") && says("does not exist"),
        "{plan:?}"
    );
    assert!(says("2 tables are not in the model"), "{plan:?}");

    let drop = DiffOptions {
        drop_missing_tables: true,
    };
    let live = t.read(&model, drop);
    let plan = diff_live(&model, &live, drop).expect("valid");
    let drops: Vec<&str> = plan
        .steps
        .iter()
        .filter(|s| s.destructive)
        .map(|s| s.sql.as_str())
        .collect();
    assert_eq!(
        drops,
        [
            format!("DROP TABLE \"{b}\".\"extra_child\";"),
            format!("DROP TABLE \"{b}\".\"extra\";")
        ]
    );
    for step in &plan.steps {
        t.run(&step.sql);
    }
    for s in [&a, &b] {
        t.run(&format!("DROP SCHEMA {s} CASCADE"));
    }
}

/// What DuckDB cannot do is not planned; what is planned runs.
#[test]
fn duckdb_steps_all_run() {
    let mut t = common::duckdb();
    t.run(
        "CREATE TABLE t (id INTEGER PRIMARY KEY, a INTEGER, b INTEGER, c INTEGER CHECK (c > 0)); \
         CREATE TABLE i (id INTEGER, a INTEGER, b INTEGER); CREATE INDEX ix ON i ((a + 1)); \
         INSERT INTO t VALUES (1, 1, 1, 1); INSERT INTO i VALUES (1, 1, 1)",
    );
    let mut model = t.import(&["i", "t"]).model;
    for table in ["i", "t"] {
        let e = entity_mut(&mut model, table);
        e.columns.retain(|c| c.name != "b");
        e.columns.push(Column {
            description: "It's new".into(),
            ..Column::new(format!("{table}n"), "note", "text")
        });
        e.columns.push(Column {
            nullable: false,
            default_value: Some("5".into()),
            ..Column::new(format!("{table}r"), "required", "integer")
        });
        column(&mut model, table, "a").data_type = "BIGINT".into();
        column(&mut model, table, "a").default_value = Some("3".into());
    }
    column(&mut model, "t", "c").data_type = "BIGINT".into();
    let plan = t.apply(&model);
    assert!(plan.has_destructive(), "t.b is dropped: {plan:?}");
    let says = |text: &str| plan.manual.iter().any(|m| m.contains(text));
    assert!(says("i.a: type"), "{plan:?}");
    assert!(says("i.b cannot be dropped"), "{plan:?}");
    assert!(says("i.required is NOT NULL"), "{plan:?}");
    assert!(says("t.c: type"), "{plan:?}");
    assert_eq!(plan.manual.len(), 4, "{plan:?}");
    assert_eq!(t.value("SELECT required FROM t").as_deref(), Some("5"));
}

/// The count of matching rows, on every engine.
#[test]
fn suggestions_are_checked_against_the_data() {
    let targets = [
        Some(common::sqlite()),
        Some(common::duckdb()),
        common::postgres(),
        common::mysql(),
    ];
    for mut t in targets.into_iter().flatten() {
        let (parent, child) = (unique("chk_customers"), unique("chk_orders"));
        for table in [&child, &parent] {
            t.run(&format!("DROP TABLE IF EXISTS {table}"));
        }
        let key = format!("{}_id", singular(&parent));
        t.run(&format!("CREATE TABLE {parent} (id INTEGER PRIMARY KEY)"));
        t.run(&format!(
            "CREATE TABLE {child} (id INTEGER PRIMARY KEY, {key} INTEGER)"
        ));
        t.run(&format!("INSERT INTO {parent} VALUES (1), (2)"));
        t.run(&format!(
            "INSERT INTO {child} VALUES (1, 1), (2, 1), (3, 2), (4, 9), (5, NULL)"
        ));
        let model = t.import(&[&parent, &child]).model;
        let suggestions = suggest_relationships(&model);
        assert_eq!(suggestions.len(), 1, "{suggestions:?}");
        let mut check = |sample| {
            let database = t.database.clone();
            check_relationship_data(
                t.conn.as_mut(),
                &database,
                &model,
                &suggestions[0],
                sample,
                0,
            )
            .expect("check")
        };
        let all = check(1_000);
        assert_eq!((all.sampled, all.matched, all.distinct), (4, 3, 3));
        assert_eq!(all.confidence(Confidence::High), Confidence::Low);
        assert_eq!(check(2).sampled, 2);
        for table in [&child, &parent] {
            t.run(&format!("DROP TABLE {table}"));
        }
    }
}

/// A table `name` with a key `id` and more columns.
fn table_with(t: &Target, id: &str, name: &str, columns: Vec<Column>) -> Entity {
    let key = Column {
        primary_key: true,
        nullable: false,
        ..Column::new(format!("{id}k"), "id", "integer")
    };
    Entity {
        schema: t.schema.clone(),
        columns: std::iter::once(key).chain(columns).collect(),
        ..Entity::new(id, name)
    }
}

/// MySQL takes a default for a text, and the current date, only as an
/// expression in parentheses; and a key column is never `NULL`.
#[test]
fn defaults_of_every_kind_of_type_are_accepted() {
    let targets = [
        Some(common::sqlite()),
        Some(common::duckdb()),
        common::postgres(),
        common::mysql(),
    ];
    for mut t in targets.into_iter().flatten() {
        let name = unique("defaults");
        let mut columns = Vec::new();
        for (id, ty, default) in [
            ("tx", "text", "'It''s'"),
            ("js", "json", "'[]'"),
            ("da", "date", "CURRENT_DATE"),
            ("ts", "timestamp", "CURRENT_TIMESTAMP"),
        ] {
            // The DuckDB built into the app has no ICU, which knows the date.
            if id == "da" && t.dialect() == Dialect::Duckdb {
                continue;
            }
            columns.push(Column {
                default_value: Some(default.into()),
                ..Column::new(id, id, ty)
            });
        }
        columns.push(Column {
            primary_key: true,
            ..Column::new("at", "at", "timestamptz")
        });
        let mut m = DataModel::new("m", "Defaults", t.dialect());
        m.entities.push(table_with(&t, "e", &name, columns));
        let table = t.q(&name);
        t.run(&format!("DROP TABLE IF EXISTS {table}"));
        t.run(&generate_ddl(&m).expect("ddl"));
        let plan = t.plan(&m);
        assert!(plan.steps.is_empty(), "{}", plan.script());
        t.run(&format!("DROP TABLE {table}"));
    }
}

/// A foreign key of a table to its own unique index: the index comes after
/// the table, so the key comes after both.
#[test]
fn a_table_refers_to_its_own_unique_index() {
    let targets = [Some(common::sqlite()), common::postgres(), common::mysql()];
    for mut t in targets.into_iter().flatten() {
        let name = unique("own_index");
        let columns = ["a", "b", "pa", "pb"].map(|c| Column::new(c, c, "integer"));
        let mut m = DataModel::new("m", "Own", t.dialect());
        let mut e = table_with(&t, "e", &name, columns.to_vec());
        e.indexes.push(ModelIndex {
            name: format!("{name}_ux"),
            columns: vec!["a".into(), "b".into()],
            unique: true,
        });
        m.entities.push(e);
        let pair = |parent: &str, child: &str| ColumnPair {
            parent: parent.into(),
            child: child.into(),
        };
        m.relationships.push(Relationship {
            columns: vec![pair("a", "pa"), pair("b", "pb")],
            ..Relationship::new("r", "e", "e")
        });
        let table = t.q(&name);
        t.run(&format!("DROP TABLE IF EXISTS {table}"));
        t.run(&generate_ddl(&m).expect("ddl"));
        t.run(&format!("DROP TABLE {table}"));
        // The same as a migration.
        t.apply(&m);
        t.run(&format!("DROP TABLE {table}"));
    }
}

/// MySQL refuses to change the type or collation of a column that a foreign
/// key uses, also when the key is of a table the model does not have. A plan
/// with such a step would stop halfway.
#[test]
fn mysql_leaves_columns_that_foreign_keys_hold() {
    let Some(mut t) = common::mysql() else {
        return;
    };
    let (parent, child, other) = (unique("hp"), unique("hc"), unique("ho"));
    t.run(&format!("DROP TABLE IF EXISTS {other}, {child}, {parent}"));
    let code = "VARCHAR(10) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin";
    t.run(&format!(
        "CREATE TABLE {parent} (id INT PRIMARY KEY, code {code} NOT NULL UNIQUE)"
    ));
    t.run(&format!(
        "CREATE TABLE {child} (id INT PRIMARY KEY, code {code}, \
         CONSTRAINT {child}_fk FOREIGN KEY (code) REFERENCES {parent} (code))"
    ));
    t.run(&format!(
        "CREATE TABLE {other} (id INT PRIMARY KEY, p INT, \
         CONSTRAINT {other}_fk FOREIGN KEY (p) REFERENCES {parent} (id))"
    ));
    let mut model = t.import(&[&parent, &child]).model;
    column(&mut model, &parent, "code").collation = Some("utf8mb4_general_ci".into());
    column(&mut model, &child, "code").collation = Some("utf8mb4_general_ci".into());
    column(&mut model, &parent, "id").data_type = "bigint".into();
    let plan = t.plan(&model);
    for step in &plan.steps {
        t.run(&step.sql);
    }
    assert!(plan.steps.is_empty(), "{plan:?}");
    let says = |text: &str| plan.manual.iter().any(|m| m.contains(text));
    assert!(says(&format!("{parent}.code: collation")), "{plan:?}");
    assert!(says(&format!("{child}.code: collation")), "{plan:?}");
    assert!(says(&other), "{plan:?}");
    t.run(&format!("DROP TABLE {other}, {child}, {parent}"));
}

/// A column that a calculated one reads can be neither dropped nor, on
/// PostgreSQL, get another type.
#[test]
fn columns_of_calculated_columns_stay() {
    for t in [common::postgres(), common::mysql()] {
        let Some(mut t) = t else { continue };
        let name = unique("calc");
        t.run(&format!("DROP TABLE IF EXISTS {name}"));
        t.run(&format!(
            "CREATE TABLE {name} (id INTEGER PRIMARY KEY, a INTEGER, b INTEGER, \
             ga INTEGER GENERATED ALWAYS AS (a * 2) STORED, gb INTEGER GENERATED ALWAYS AS (b * 2) STORED, \
             x INTEGER, gx INTEGER GENERATED ALWAYS AS (x * 2) STORED, k INTEGER, \
             CONSTRAINT {name}_k CHECK (k > 0))"
        ));
        let mut model = t.import(&[&name]).model;
        // `x` can go: what reads it goes, too.
        let e = entity_mut(&mut model, &name);
        e.columns
            .retain(|c| !["a", "x", "gx", "k"].contains(&c.name.as_str()));
        e.checks.clear();
        // The model's own `ga` must not read a column it lacks.
        column(&mut model, &name, "ga").expression = Some("b * 2".into());
        column(&mut model, &name, "b").data_type = "bigint".into();
        let plan = t.plan(&model);
        for step in &plan.steps {
            t.run(&step.sql);
        }
        let says = |text: &str| plan.manual.iter().any(|m| m.contains(text));
        assert!(says(&format!("{name}.a ")), "{plan:?}");
        if t.dialect() == Dialect::Postgres {
            assert!(says(&format!("{name}.b: type")), "{plan:?}");
        } else {
            assert!(says(&format!("{name}.k cannot be dropped")), "{plan:?}");
        }
        let left = t.import(&[&name]).model;
        assert!(left.entities[0].column_by_name("x").is_none());
        t.run(&format!("DROP TABLE {name}"));
    }
}

/// PostgreSQL tells `Sales` and `sales` apart; DuckDB does not.
#[test]
fn schemas_are_found_as_their_database_spells_them() {
    if let Some(mut t) = common::postgres() {
        let schema = unique("low");
        t.run(&format!(
            "DROP SCHEMA IF EXISTS {schema} CASCADE; CREATE SCHEMA {schema}; \
             CREATE TABLE {schema}.t (id INTEGER PRIMARY KEY)"
        ));
        let mut m = DataModel::new("m", "Case", Dialect::Postgres);
        let mut e = table_with(&t, "e", "t", Vec::new());
        e.schema = Some(schema.to_uppercase());
        m.entities.push(e);
        let plan = t.plan(&m);
        assert!(plan.steps.is_empty(), "{plan:?}");
        assert!(plan.manual[0].contains("does not exist"), "{plan:?}");
        t.run(&format!("DROP SCHEMA {schema} CASCADE"));
    }
    let mut t = common::duckdb();
    t.run("CREATE TABLE t (id INTEGER PRIMARY KEY)");
    let mut m = DataModel::new("m", "Case", Dialect::Duckdb);
    let mut e = table_with(&t, "e", "t", Vec::new());
    e.schema = Some("MAIN".into());
    m.entities.push(e);
    let plan = t.plan(&m);
    assert!(plan.is_empty(), "{plan:?}");
}

/// DuckDB takes no foreign key to a unique index, so the model is refused
/// before a statement fails.
#[test]
fn duckdb_needs_a_key_and_not_an_index_behind_a_foreign_key() {
    let mut t = common::duckdb();
    t.run("CREATE TABLE p (a INTEGER, b INTEGER); CREATE UNIQUE INDEX ux ON p (a, b)");
    let refers = "CREATE TABLE c (a INTEGER, b INTEGER, FOREIGN KEY (a, b) REFERENCES p (a, b))";
    let database = t.database.clone();
    assert!(t.conn.execute_script(Some(&database), refers, 0).is_err());

    let mut m = t.import(&["p"]).model;
    let columns = ["a", "b"].map(|c| Column::new(format!("c{c}"), c, "integer"));
    let child = table_with(&t, "c", "c", columns.to_vec());
    m.entities.push(child);
    let p = m.entities[0].clone();
    m.relationships.push(Relationship {
        columns: p
            .columns
            .iter()
            .map(|c| ColumnPair {
                parent: c.id.clone(),
                child: format!("c{}", c.name),
            })
            .collect(),
        ..Relationship::new("r", &p.id, "c")
    });
    let issues = generate_ddl(&m).expect_err("refused");
    assert_eq!(issues[0].code, "parent_not_key");
    m.dialect = Dialect::Sqlite;
    assert!(generate_ddl(&m).is_ok());
}

/// A default or an expression that the import leaves out (here for its `#`)
/// is still in the database, and `MODIFY` would remove it.
#[test]
fn mysql_keeps_what_the_import_left_out() {
    let Some(mut t) = common::mysql() else {
        return;
    };
    let name = unique("left_out");
    t.run(&format!("DROP TABLE IF EXISTS {name}"));
    t.run(&format!(
        "CREATE TABLE {name} (id INT PRIMARY KEY, color VARCHAR(7) DEFAULT '#ffffff', \
         tag VARCHAR(20) GENERATED ALWAYS AS (concat(color, '#')) STORED)"
    ));
    let mut model = t.import(&[&name]).model;
    assert!(column(&mut model, &name, "color").default_value.is_none());
    column(&mut model, &name, "color").data_type = "varchar(9)".into();
    column(&mut model, &name, "tag").data_type = "varchar(30)".into();
    let plan = t.plan(&model);
    for step in &plan.steps {
        t.run(&step.sql);
    }
    t.run(&format!("INSERT INTO {name} (id) VALUES (1)"));
    let tag = t.value(&format!("SELECT tag FROM {name}"));
    assert_eq!(tag.as_deref(), Some("#ffffff#"), "{plan:?}");
    let says = |text: &str| plan.manual.iter().any(|m| m.contains(text));
    assert!(says("color: type") && says("tag: type"), "{plan:?}");
    t.run(&format!("DROP TABLE {name}"));
}
