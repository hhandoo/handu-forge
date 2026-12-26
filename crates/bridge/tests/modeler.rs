//! Models from and for an open connection, through the bridge: the import
//! with its progress and cancel, bringing a model up to date, checking a
//! suggestion against the data, other dialects and text formats. (A separate
//! test binary, so the app state is this test's alone.)

use std::path::Path;

use hds_bridge::api::connections::{
    self as conns, ConnectionSettingsDto, PasswordAction, SaveConnectionRequest, TlsModeDto,
};
use hds_bridge::api::modeler::{
    self as md, ModelImportEventDto, ModelImportResultDto, TableRefDto,
};
use hds_bridge::api::{app, projects};
use serde_json::Value;

fn connect(file: &Path) -> String {
    let id = conns::save_connection(SaveConnectionRequest {
        id: None,
        name: "Shop".into(),
        folder_id: None,
        settings: ConnectionSettingsDto {
            driver: "sqlite".into(),
            host: String::new(),
            port: 0,
            database: String::new(),
            username: String::new(),
            file_path: file.display().to_string(),
            tls_mode: TlsModeDto::Disable,
            ca_cert_path: String::new(),
            client_cert_path: String::new(),
            client_key_path: String::new(),
            read_only: false,
            connect_timeout_secs: 15,
            query_timeout_secs: 0,
            auth: String::new(),
            options: vec![],
        },
        color: None,
        favorite: false,
        tags: vec![],
        description: String::new(),
        password_action: PasswordAction::Keep,
        password: None,
        password_store: "os".into(),
    })
    .expect("save")
    .id;
    conns::connect(id.clone(), None, false, "os".into()).expect("connect");
    id
}

fn import(
    job: i64,
    connection: &str,
    tables: &[&str],
    into: Option<&str>,
    mut seen: impl FnMut(&ModelImportEventDto),
) -> anyhow::Result<Option<ModelImportResultDto>> {
    let mut last = None;
    let tables = tables.iter().map(|t| TableRefDto {
        schema: None,
        name: t.to_string(),
    });
    md::import_model_from_connection_with(
        job,
        connection.into(),
        "main".into(),
        tables.collect(),
        "Shop".into(),
        into.map(str::to_string),
        &mut |e| {
            seen(&e);
            last = Some(e);
        },
    )?;
    let last = last.expect("events");
    assert_eq!(last.cancelled, last.result.is_none());
    Ok(last.result)
}

fn parsed(model: &str) -> Value {
    serde_json::from_str(model).expect("json")
}

#[test]
fn models_are_imported_brought_up_to_date_checked_and_written_as_text() {
    let dir = tempfile::tempdir().expect("tmp");
    app::init_engine(Some(dir.path().join("app").display().to_string())).expect("engine");
    let file = dir.path().join("shop.sqlite");
    let db = rusqlite::Connection::open(&file).expect("db");
    db.execute_batch(
        "CREATE TABLE customers(id INTEGER PRIMARY KEY, name TEXT);
         CREATE TABLE orders(id INTEGER PRIMARY KEY, customer_id INTEGER, note TEXT);
         INSERT INTO customers VALUES (1, 'a'), (2, 'b');
         INSERT INTO orders VALUES (1, 1, NULL), (2, 2, NULL), (3, 9, NULL), (4, NULL, NULL);",
    )
    .expect("tables");
    let id = connect(&file);
    let both = ["customers", "orders"];
    assert!(import(1, &id, &both, None, |_| {}).is_err(), "no project");
    projects::create_project(dir.path().display().to_string(), "P".into()).expect("project");
    assert!(import(1, &id, &[], None, |_| {}).is_err(), "no tables");
    assert!(import(1, "nope", &both, None, |_| {}).is_err());

    // Cancelled: nothing is saved.
    let cancelled = import(2, &id, &both, None, |_| md::cancel_model_import(2));
    assert!(cancelled.expect("import").is_none());
    assert!(md::list_models().expect("list").is_empty());

    let mut counts = Vec::new();
    let done = import(3, &id, &["customers", "orders", "gone"], None, |e| {
        counts.push((e.done, e.total));
    })
    .expect("import")
    .expect("result");
    assert_eq!(counts.first(), Some(&(0, 3)));
    assert_eq!(counts.last(), Some(&(3, 3)));
    assert_eq!(done.skipped.len(), 1);
    assert_eq!(done.skipped[0].table, "gone");
    assert!(!done.skipped[0].reason.is_empty());
    assert_eq!(md::list_models().expect("list").len(), 1);

    // The person adds a column to the model; the database gets a table and
    // a column. A refresh says what it costs and saves nothing.
    let mut model = parsed(&done.model_json);
    let saved = md::load_model(model["id"].as_str().expect("id").into()).expect("load");
    let columns = model["entities"][0]["columns"]
        .as_array_mut()
        .expect("columns");
    columns.push(serde_json::json!({"id": "mine", "name": "mine", "data_type": "text"}));
    db.execute_batch(
        "ALTER TABLE customers ADD COLUMN city TEXT;
         CREATE TABLE items(id INTEGER PRIMARY KEY);",
    )
    .expect("change");
    let tables = ["customers", "items"];
    let fresh = import(4, &id, &tables, Some(&model.to_string()), |_| {})
        .expect("import")
        .expect("result");
    assert_eq!(fresh.added, ["items"]);
    assert_eq!(fresh.changed, ["customers"]);
    assert_eq!(fresh.missing, ["orders"]);
    assert_eq!(fresh.removed_columns, ["customers.mine"]);
    let merged = parsed(&fresh.model_json);
    assert_eq!(merged["entities"].as_array().expect("tables").len(), 3);
    assert_eq!(merged["id"], model["id"]);
    assert_eq!(
        md::load_model(model["id"].as_str().expect("id").into()).expect("load"),
        saved
    );

    // A suggestion, and what the data says of it.
    let found = md::suggest_model_relationships(fresh.model_json.clone()).expect("suggest");
    assert_eq!(found.len(), 1);
    let s = found.into_iter().next().expect("one");
    assert_eq!(s.columns.len(), 1);
    assert_eq!(
        (s.cardinality.as_str(), s.child_optional),
        ("one_to_many", true)
    );
    assert!(["high", "medium"].contains(&s.confidence.as_str()));
    assert!(!s.evidence.is_empty());
    let check = |s| {
        md::check_model_relationship(id.clone(), "main".into(), fresh.model_json.clone(), s, 100)
    };
    let c = check(s).expect("check");
    assert_eq!((c.sampled, c.matched, c.distinct), (3, 2, 3));
    assert_eq!(c.confidence, "low", "an order without its customer");

    // Other dialects.
    let dialects = md::list_model_dialects();
    let sqlite = dialects
        .iter()
        .find(|d| d.token == "sqlite")
        .expect("SQLite");
    assert!(sqlite.ddl_tested && sqlite.on_delete.contains(&"cascade".to_string()));
    let converted =
        md::convert_model_types(fresh.model_json.clone(), "postgres".into()).expect("convert");
    assert_eq!(parsed(&converted.model_json)["dialect"], "postgres");
    assert!(md::convert_model_types(fresh.model_json.clone(), "nope".into()).is_err());

    // As text, whole or a part of it; a file is replaced only when agreed.
    let text = |format: &str, only: Option<Vec<String>>| {
        md::export_model_text(fresh.model_json.clone(), format.into(), only)
    };
    for format in [
        "sql",
        "dbml",
        "mermaid",
        "markdown_dictionary",
        "csv_dictionary",
    ] {
        let out = text(format, None).expect(format);
        assert!(out.text.expect(format).contains("orders"), "{format}");
    }
    let items = merged["entities"][2]["id"]
        .as_str()
        .expect("id")
        .to_string();
    let part = text("dbml", Some(vec![items]))
        .expect("part")
        .text
        .expect("text");
    assert!(part.contains("items") && !part.contains("orders"));
    assert!(text("docx", None).is_err());
    let out = dir.path().join("shop.dbml").display().to_string();
    let write = |format: &str, overwrite| {
        let model = fresh.model_json.clone();
        md::export_model_text_file(model, format.into(), None, out.clone(), overwrite)
    };
    let written = || std::fs::read_to_string(&out).expect("read");
    write("dbml", false).expect("write");
    let dbml = written();
    assert!(write("mermaid", false).is_err());
    assert_eq!(written(), dbml);
    write("mermaid", true).expect("agreed to");
    assert_ne!(written(), dbml);
    let model = |overwrite| md::export_model_file(fresh.model_json.clone(), out.clone(), overwrite);
    assert!(model(false).is_err());
    model(true).expect("agreed to");
    assert_eq!(parsed(&written())["id"], parsed(&fresh.model_json)["id"]);

    // The older call, for a whole schema.
    let all = md::reverse_engineer_model(id.clone(), "main".into(), None, String::new());
    assert!(all.expect("import").skipped.is_empty());
    assert!(md::model_bridge_candidates(fresh.model_json.clone())
        .expect("candidates")
        .is_empty());

    format_2_is_written_as_the_app_expects_it(dir.path());
}

/// `data/format2.hdm.json` is what the engine writes for a model with all
/// that format 2 holds. The app's tests read the same file, to show that an
/// edit there loses nothing of it.
fn format_2_is_written_as_the_app_expects_it(dir: &Path) {
    let file = dir.join("full.sqlite");
    let db = rusqlite::Connection::open(&file).expect("db");
    db.execute_batch(
        "CREATE TABLE customers(
             id INTEGER PRIMARY KEY AUTOINCREMENT,
             code TEXT COLLATE NOCASE NOT NULL, region VARCHAR(20) DEFAULT 'EU',
             label TEXT GENERATED ALWAYS AS (code || region) STORED,
             CONSTRAINT code_region UNIQUE (code, region), CHECK (length(code) > 1));
         CREATE INDEX by_region ON customers(region, code);
         CREATE INDEX by_label ON customers(lower(label));
         CREATE TABLE orders(
             id INTEGER PRIMARY KEY, customer_id INTEGER DEFAULT 1
             REFERENCES customers(id) ON DELETE SET DEFAULT ON UPDATE CASCADE,
             changed DATETIME);",
    )
    .expect("tables");
    let done = import(9, &connect(&file), &["customers", "orders"], None, |_| {})
        .expect("import")
        .expect("result");
    assert!(done.skipped.is_empty());
    let mut model = parsed(&done.model_json);
    model["id"] = "format2".into();
    model["name"] = "Everything".into();
    model["source"]["imported_at"] = "2026-12-26T00:00:00Z".into();
    // SQLite does not report these two, and only MySQL has the third.
    let customers = &mut model["entities"][0];
    customers["checks"] = serde_json::json!([{"name": "long", "expression": "length(code) > 1"}]);
    customers["columns"][3]["expression"] = "code || region".into();
    customers["columns"][3]["stored"] = true.into();
    model["entities"][1]["columns"][2]["on_update"] = "CURRENT_TIMESTAMP".into();
    md::save_model(model.to_string()).expect("save");
    let written = md::load_model("format2".into()).expect("load");

    let data = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/data/format2.hdm.json");
    let expected = std::fs::read_to_string(&data).unwrap_or_default();
    assert!(
        parsed(&written) == serde_json::from_str::<Value>(&expected).unwrap_or_default(),
        "the engine now writes: {written}"
    );
}
