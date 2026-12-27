//! Column types: what is accepted, what a database reports and gets back
//! unchanged, and that no accepted type can carry anything but a type.

mod common;

use common::{Target, unique};
use hds_file_engine::sql_text::{self, TokenKind};
use hds_modeler::*;

/// HDS-158: these were refused, so an imported table with one of them had no
/// DDL.
#[test]
fn types_of_every_database_are_accepted() {
    use Dialect::*;
    for (dialect, types) in [
        (
            Postgres,
            &[
                "character varying(5)",
                "timestamp(3) without time zone",
                "time(0) with time zone",
                "interval day to second(3)",
                "numeric(5,-2)",
                "bit varying(4)",
                "\"char\"",
                "\"Mood x\"",
                "crm.\"Mood \"\"x\"\"\"",
                "integer[]",
                "double precision",
                "geometry(Point,4326)",
                "tsvector",
            ][..],
        ),
        (
            Mysql,
            &[
                "enum('a','b''c')",
                "set('x','y')",
                "enum('a;b')",
                "int(10) unsigned",
                "int(5) unsigned zerofill",
                "tinyint(1)",
                "double(8,2)",
                "varchar(20)",
                "geometry",
            ],
        ),
        (
            Duckdb,
            &[
                "ENUM('a', 'b')",
                "STRUCT(a INTEGER, \"key\" VARCHAR, \"x y\" DECIMAL(5,1))",
                "STRUCT(a STRUCT(b MAP(VARCHAR, INTEGER[]))[])",
                "MAP(VARCHAR, INTEGER[])",
                "UNION(num INTEGER, str VARCHAR)",
                "INTEGER[3]",
                "TIMESTAMP WITH TIME ZONE",
                "TIMESTAMP_NS",
            ],
        ),
        (
            Sqlite,
            &[
                "UNSIGNED BIG INT",
                "VARCHAR(20)",
                "NATIVE CHARACTER(70)",
                "my_type",
            ],
        ),
    ] {
        for t in types {
            let accepted = types::parse_type(t, Some(dialect));
            // A `;` ends a statement for tools that split scripts.
            assert_eq!(
                accepted.is_ok(),
                !t.contains(';'),
                "{dialect:?} {t}: {accepted:?}"
            );
        }
    }
    assert!(types::is_valid_type("varchar(max)"));
}

#[test]
fn everything_else_is_refused() {
    let nested = format!("{}INTEGER{}", "STRUCT(a ".repeat(9), ")".repeat(9));
    let long = format!("enum('{}')", "x".repeat(4_000));
    for bad in [
        "int, x int",
        "int) , (x int",
        "int DEFAULT 1",
        "int check (1)",
        "int references t",
        "enum('a') default 'a'",
        "enum('a\\', 'b')",
        "enum(a)",
        "enum()",
        "enum('a'",
        "enum('a' 'b')",
        "varchar('5')",
        "varchar(5) (6)",
        "varchar(min)",
        "decimal(10,)",
        "decimal(10,2",
        "int[a]",
        "int[-1]",
        "int[",
        "a..b",
        "a.",
        ".a",
        "\"\"",
        "\"open",
        "int /* c */",
        "int -- c",
        "int # c",
        "int\nx",
        "$$int$$",
        "E'x'",
        "STRUCT(a INTEGER DEFAULT 1)",
        "STRUCT(INTEGER)",
        "MAP(VARCHAR, INTEGER",
        "geometry(Point 4326)",
        "INTEGER; DROP TABLE t",
        nested.as_str(),
        long.as_str(),
    ] {
        for d in [None].into_iter().chain(Dialect::ALL.into_iter().map(Some)) {
            assert!(types::parse_type(bad, d).is_err(), "{d:?} accepted {bad}");
        }
    }
    // Each only where it means something.
    assert!(types::parse_type("int unsigned", Some(Dialect::Postgres)).is_err());
    assert!(types::parse_type("STRUCT(a INTEGER)", Some(Dialect::Mysql)).is_err());
    assert!(types::parse_type("enum('a')", Some(Dialect::Postgres)).is_err());
}

/// Whatever is accepted stays one type in the middle of a statement, for
/// every engine's reading of it (security scan C103, F9).
#[test]
fn accepted_types_never_leave_their_place() {
    const PARTS: &[&str] = &[
        "int", "varchar", "enum", "set", "struct", "map", "a", "b", "(", ")", "(", ")", "[", "]",
        ",", " ", " ", "'", "'", "\"", "\"", "`", "''", "\"\"", "5", "-", "--", "/*", "*/", "#",
        ";", "\\", "$", "$$", "E'", ".", "unsigned", "varying", "default", "using", "check", "\n",
        "ä", "'a'", "'b'", "\"c d\"",
    ];
    // A fixed sequence, so that a failure repeats.
    let mut seed = 0x2545_f491_4f6c_dd1d_u64;
    let mut next = |n: usize| {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        (seed % n as u64) as usize
    };
    let mut accepted = 0;
    for _ in 0..200_000 {
        let text: String = (0..1 + next(9)).map(|_| PARTS[next(PARTS.len())]).collect();
        for d in [None].into_iter().chain(Dialect::ALL.into_iter().map(Some)) {
            if types::parse_type(&text, d).is_err() {
                continue;
            }
            accepted += 1;
            // `x` must follow at the depth where the type began.
            let sql = format!("{text}, x");
            for reading in sql_text::Dialect::COMMON {
                let mut depth = 0;
                let mut commas = Vec::new();
                for t in sql_text::tokenize(&sql, reading) {
                    assert!(t.closed, "{reading:?} {text:?}");
                    assert!(
                        !matches!(
                            t.kind,
                            TokenKind::Semicolon | TokenKind::LineComment | TokenKind::BlockComment
                        ),
                        "{reading:?} {text:?}"
                    );
                    match t.text(&sql) {
                        "(" => depth += 1,
                        ")" => depth -= 1,
                        "," if depth == 0 => commas.push(t.start),
                        _ => {}
                    }
                    assert!(depth >= 0, "{reading:?} {text:?}");
                }
                assert_eq!(commas, [text.len()], "{reading:?} {text:?}");
            }
        }
    }
    assert!(accepted > 5_000, "only {accepted} accepted");
}

/// Everything about the tables but the time of the import.
fn content(report: &ImportReport) -> DataModel {
    let mut m = report.model.clone();
    if let Some(s) = &mut m.source {
        s.imported_at.clear();
    }
    m
}

/// Import `tables`, drop them, create them from the model's DDL and import
/// them again: nothing may be different. `types` are the columns' types as
/// the database reports them.
fn round_trip(t: &mut Target, tables: &[&str], types: &[(&str, &str)]) -> DataModel {
    let first = t.import(tables);
    let e = first
        .model
        .entities
        .iter()
        .find(|e| e.name == tables[0])
        .expect("table");
    for (name, expected) in types {
        let c = e.column_by_name(name).expect(name);
        assert_eq!(c.data_type, *expected, "{name}");
        assert_eq!(c.native, Some(t.dialect()));
    }
    let issues = validate(&first.model);
    assert!(!has_errors(&issues), "{issues:?}");
    let ddl = generate_ddl(&first.model).expect("ddl");
    // Children first.
    for table in tables {
        let table = t.q(table);
        t.run(&format!("DROP TABLE {table}"));
    }
    t.run(&ddl);
    let second = t.import(tables);
    let (first_content, second_content) = (content(&first), content(&second));
    for (a, b) in first_content.entities.iter().zip(&second_content.entities) {
        for (a, b) in a.columns.iter().zip(&b.columns) {
            assert_eq!(b, a, "{ddl}");
        }
        assert_eq!(b.checks, a.checks, "{ddl}");
    }
    assert_eq!(second_content, first_content, "{ddl}");
    let plan = t.plan(&first.model);
    assert!(plan.is_empty(), "{}", plan.script());
    first.model
}

#[test]
fn sqlite_round_trip() {
    let mut t = common::sqlite();
    t.run(
        "CREATE TABLE parent (a INTEGER, b TEXT, UNIQUE (a, b)); \
         CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, \
           label VARCHAR(20) COLLATE NOCASE DEFAULT 'It''s', big UNSIGNED BIG INT, \
           d DOUBLE PRECISION DEFAULT (1+1), at DATETIME DEFAULT CURRENT_TIMESTAMP, \
           n NUMERIC(10,2) DEFAULT -1.5, u TEXT UNIQUE, a INTEGER, b TEXT, \
           CONSTRAINT x UNIQUE (label, d), \
           FOREIGN KEY (a, b) REFERENCES parent (a, b) ON DELETE SET NULL ON UPDATE CASCADE); \
         CREATE INDEX ix ON t (big, n); CREATE UNIQUE INDEX ux ON t (n, d); \
         CREATE INDEX lost ON t (lower(label))",
    );
    let m = round_trip_with_losses(
        &mut t,
        &["t", "parent"],
        &[
            ("id", "INTEGER"),
            ("label", "VARCHAR(20)"),
            ("big", "UNSIGNED BIG INT"),
            ("d", "DOUBLE PRECISION"),
        ],
        "lost uses an expression",
    );
    let e = &m.entities[1];
    assert!(e.columns[0].identity.is_some());
    assert_eq!(e.uniques.len(), 1);
    assert_eq!(e.indexes.len(), 2);
    assert_eq!(m.relationships[0].on_update, RefAction::Cascade);
}

/// [`round_trip`] for tables with one thing the model cannot hold.
fn round_trip_with_losses(
    t: &mut Target,
    tables: &[&str],
    types: &[(&str, &str)],
    lost: &str,
) -> DataModel {
    let report = t.import(tables);
    assert_eq!(report.warnings.len(), 1, "{:?}", report.warnings);
    assert!(report.warnings[0].contains(lost), "{:?}", report.warnings);
    let index = t.q("lost");
    let from = match t.dialect() {
        Dialect::Mysql => format!(" ON {}", t.q(tables[0])),
        _ => String::new(),
    };
    t.run(&format!("DROP INDEX {index}{from}"));
    round_trip(t, tables, types)
}

#[test]
fn duckdb_round_trip() {
    let mut t = common::duckdb();
    t.run(
        "CREATE SEQUENCE s1; CREATE TABLE parent (id INTEGER PRIMARY KEY); \
         CREATE TABLE t (id INTEGER PRIMARY KEY, \"My Col\" VARCHAR DEFAULT 'Abc', b BOOLEAN DEFAULT true, \
           ts TIMESTAMP DEFAULT current_timestamp, n INTEGER DEFAULT nextval('s1'), \
           g INTEGER GENERATED ALWAYS AS (id * 2) VIRTUAL, e ENUM('a', 'b''c'), \
           st STRUCT(a INTEGER, \"key\" VARCHAR, \"x y\" DECIMAL(5,1)), m MAP(VARCHAR, INTEGER[]), \
           arr INTEGER[3], u UNION(num INTEGER, str VARCHAR), t3 TIMESTAMP(3), t9 TIMESTAMP_NS, \
           tz TIMESTAMPTZ, h HUGEINT, ut UTINYINT, f FLOAT, bb BIT, j JSON, iv INTERVAL, dd DECIMAL, \
           x INTEGER, y INTEGER, p INTEGER REFERENCES parent (id), UNIQUE (x, y), CHECK (x > 0)); \
         CREATE INDEX ix ON t (x, \"My Col\"); CREATE INDEX lost ON t ((x + 1)); \
         COMMENT ON TABLE t IS 'It''s'; COMMENT ON COLUMN t.x IS 'col'",
    );
    let m = round_trip_with_losses(
        &mut t,
        &["t", "parent"],
        &[
            ("e", "ENUM('a', 'b''c')"),
            (
                "st",
                "STRUCT(a INTEGER, \"key\" VARCHAR, \"x y\" DECIMAL(5,1))",
            ),
            ("m", "MAP(VARCHAR, INTEGER[])"),
            ("arr", "INTEGER[3]"),
            ("u", "UNION(num INTEGER, str VARCHAR)"),
            ("t3", "TIMESTAMP_MS"),
            ("tz", "TIMESTAMP WITH TIME ZONE"),
            ("dd", "DECIMAL(18,3)"),
        ],
        "lost uses an expression",
    );
    let e = &m.entities[1];
    assert_eq!(e.description, "It's");
    assert!(e.column_by_name("g").expect("g").expression.is_some());
    assert_eq!(
        (e.uniques.len(), e.indexes.len(), e.checks.len()),
        (1, 1, 1)
    );
}

#[test]
fn postgres_round_trip() {
    let Some(mut t) = common::postgres() else {
        return;
    };
    let (table, parent) = (unique("types"), unique("types_parent"));
    let mood = unique("Mood x");
    t.run(&format!("DROP TABLE IF EXISTS {table}, {parent}"));
    t.run(&format!(
        "DROP TYPE IF EXISTS \"{mood}\"; CREATE TYPE \"{mood}\" AS ENUM ('a', 'b')"
    ));
    t.run(&format!(
        "CREATE TABLE {parent} (id INTEGER PRIMARY KEY, a INTEGER, b TEXT, CONSTRAINT {parent}_ab UNIQUE (a, b))"
    ));
    t.run(&format!(
        "CREATE TABLE {table} (id BIGINT GENERATED ALWAYS AS IDENTITY (START WITH 10 INCREMENT BY 5) PRIMARY KEY, \
           a VARCHAR(5) DEFAULT 'Ab', m \"{mood}\" DEFAULT 'a', t3 TIMESTAMP(3), tz TIMESTAMPTZ(2) DEFAULT now(), \
           iv INTERVAL DAY TO SECOND(3), ar INT[][], c1 \"char\", ch CHAR, bv BIT VARYING(4), n NUMERIC(5,-2), \
           g INT GENERATED ALWAYS AS (length(a) * 2) STORED, b BOOLEAN NOT NULL DEFAULT TRUE, co TEXT COLLATE \"C\", \
           f FLOAT, r REAL, j JSON, jb JSONB, \"My Col\" INT, x INT, y TEXT, u UUID UNIQUE, by BYTEA, \
           CONSTRAINT ck CHECK (x > 0 AND y <> 'p'), CONSTRAINT {table}_uq UNIQUE (x, y), \
           CONSTRAINT fk FOREIGN KEY (x, y) REFERENCES {parent} (a, b) ON DELETE RESTRICT ON UPDATE SET NULL)"
    ));
    t.run(&format!(
        "CREATE INDEX {table}_ix ON {table} (\"My Col\", y); CREATE UNIQUE INDEX {table}_ux ON {table} (x, n); \
         COMMENT ON TABLE {table} IS E'It''s\\na \\\\'; COMMENT ON COLUMN {table}.x IS 'col'"
    ));
    let native = format!("\"{mood}\"");
    let m = round_trip(
        &mut t,
        &[&table, &parent],
        &[
            ("a", "character varying(5)"),
            ("m", &native),
            ("t3", "timestamp(3) without time zone"),
            ("tz", "timestamp(2) with time zone"),
            ("iv", "interval day to second(3)"),
            ("ar", "integer[]"),
            ("c1", "\"char\""),
            ("bv", "bit varying(4)"),
            ("n", "numeric(5,-2)"),
            ("j", "json"),
            ("jb", "jsonb"),
        ],
    );
    let e = m.entities.iter().find(|e| e.name == table).expect("table");
    let id = e.columns[0].identity.as_ref().expect("identity");
    assert_eq!(
        (id.always, id.start, id.increment),
        (true, Some(10), Some(5))
    );
    assert_eq!(e.description, "It's\na \\");
    assert_eq!(
        (e.uniques.len(), e.indexes.len(), e.checks.len()),
        (1, 2, 1)
    );
    let r = &m.relationships[0];
    assert_eq!(
        (r.on_delete, r.on_update, r.cardinality),
        (
            RefAction::Restrict,
            RefAction::SetNull,
            Cardinality::OneToOne
        )
    );
    assert_eq!(r.origin, Origin::Declared);

    // A serial column becomes an identity column, and it is said.
    t.run(&format!("DROP TABLE {table}, {parent}"));
    t.run(&format!("CREATE TABLE {table} (id SERIAL PRIMARY KEY)"));
    let serial = t.import(&[&table]).model;
    let e = &serial.entities[0];
    assert!(e.columns[0].identity.is_some() && e.columns[0].default_value.is_none());
    assert_eq!(e.notes.len(), 1, "{:?}", e.notes);
    assert!(t.plan(&serial).is_empty());
    t.run(&format!("DROP TABLE {table}; DROP TYPE \"{mood}\""));
}

#[test]
fn mysql_round_trip() {
    let Some(mut t) = common::mysql() else {
        return;
    };
    let (table, parent) = (unique("types"), unique("types_parent"));
    t.run(&format!("DROP TABLE IF EXISTS {table}, {parent}"));
    t.run(&format!(
        "CREATE TABLE {parent} (id INT UNSIGNED NOT NULL PRIMARY KEY)"
    ));
    t.run(&format!(
        "CREATE TABLE {table} (id INT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY COMMENT 'It''s \\\\ a', \
           e ENUM('a','b''c') DEFAULT 'a', s SET('x','y'), tb BOOLEAN DEFAULT TRUE, z INT(5) UNSIGNED ZEROFILL, \
           dt DATETIME(3) DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3), ts TIMESTAMP NULL, j JSON, \
           g INT GENERATED ALWAYS AS (z * 2) STORED, gv INT GENERATED ALWAYS AS (z * 3) VIRTUAL, \
           v VARCHAR(9) COLLATE utf8mb4_bin DEFAULT 'Q', x INT, y INT NOT NULL, d DECIMAL(5) DEFAULT 1, \
           de DATE DEFAULT (CURRENT_DATE), mi MEDIUMINT, mt MEDIUMTEXT, by8 BINARY(8), yr YEAR, p INT UNSIGNED, \
           UNIQUE KEY uq (x, y), KEY ik (y, x), FULLTEXT KEY lost (mt), CONSTRAINT {table}_nn CHECK (y <> 3), \
           CONSTRAINT {table}_fk FOREIGN KEY (p) REFERENCES {parent} (id) ON DELETE SET NULL) COMMENT = 'Tab\\nle'"
    ));
    let m = round_trip_with_losses(
        &mut t,
        &[&table, &parent],
        &[
            ("e", "enum('a','b''c')"),
            ("s", "set('x','y')"),
            ("tb", "tinyint(1)"),
            ("z", "int(5) unsigned zerofill"),
            ("dt", "datetime(3)"),
            ("j", "json"),
            ("d", "decimal(5,0)"),
        ],
        "lost covers part of a text",
    );
    let e = m.entities.iter().find(|e| e.name == table).expect("table");
    assert_eq!(e.columns[0].description, "It's \\ a");
    assert_eq!(e.description, "Tab\nle");
    assert_eq!(
        (e.uniques.len(), e.indexes.len(), e.checks.len()),
        (1, 1, 1)
    );
    assert_eq!(e.column_by_name("gv").expect("gv").stored, Some(false));
    t.run(&format!("DROP TABLE {table}, {parent}"));
}

/// What one database reports runs on the others after the conversion.
#[test]
fn converted_models_run_on_the_other_databases() {
    let mut source = common::duckdb();
    source.run(
        "CREATE TABLE t (id INTEGER PRIMARY KEY, b BOOLEAN DEFAULT true, ts TIMESTAMP DEFAULT now(), \
           e ENUM('a', 'bcd'), st STRUCT(a INTEGER), arr INTEGER[], h HUGEINT, ut UTINYINT, f FLOAT, \
           d DOUBLE, j JSON, dd DECIMAL(38,10), v VARCHAR, bl BLOB, u UUID, da DATE, ti TIME, \
           tz TIMESTAMPTZ, ns TIMESTAMP_NS)",
    );
    let model = source.import(&["t"]).model;
    let targets = [Some(common::sqlite()), common::postgres(), common::mysql()];
    for mut t in targets.into_iter().flatten() {
        let mut converted = convert(&model, t.dialect());
        assert_eq!(converted.changes.len(), 19);
        let e = &mut converted.model.entities[0];
        e.name = unique("converted");
        e.schema.clone_from(&t.schema);
        let name = t.q(&e.name);
        t.run(&format!("DROP TABLE IF EXISTS {name}"));
        let ddl = generate_ddl(&converted.model).expect("ddl");
        t.run(&ddl);
        let plan = t.plan(&converted.model);
        assert!(plan.is_empty(), "{}\n{ddl}", plan.script());
        t.run(&format!("DROP TABLE {name}"));
    }
}

/// What the model cannot hold is left out and said, not taken for something
/// else: a unique index over some rows made its column unique.
#[test]
fn sqlite_import_says_what_it_leaves_out() {
    let mut t = common::sqlite();
    t.run(
        "CREATE TABLE a (id INTEGER PRIMARY KEY, e TEXT, g INT GENERATED ALWAYS AS (id * 2) STORED); \
         CREATE UNIQUE INDEX some ON a (e) WHERE id > 5; \
         CREATE TABLE b (id INTEGER PRIMARY KEY, a INTEGER REFERENCES a)",
    );
    let report = t.import(&["a", "b"]);
    assert_eq!(report.warnings.len(), 2, "{:?}", report.warnings);
    assert!(report.warnings[0].contains("g is calculated"));
    assert!(report.warnings[1].contains("some covers only some rows"));
    let a = &report.model.entities[0];
    assert!(!a.column_by_name("e").expect("e").unique);
    assert_eq!(a.notes.len(), 2);
    // A foreign key without columns refers to the primary key.
    let r = &report.model.relationships[0];
    assert_eq!(r.columns[0].parent, a.columns[0].id);
}
