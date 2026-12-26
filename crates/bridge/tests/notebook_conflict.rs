//! A notebook file that something else changed while the app had it open
//! (HDS-153): a save never replaces it unasked, and replaces it only after a
//! copy went to the history. Also what else needs no Python: the edited mark
//! and stopping a SQL cell. (A separate test binary,
//! so the app state is this test's alone.)

use std::path::{Path, PathBuf};

use hds_bridge::api::notebooks::{self as nb, NotebookCellDto, NotebookDocDto};
use hds_bridge::api::{app, projects, warehouse};

/// The editor's copy, with `text` as its only cell.
fn holding(d: &NotebookDocDto, text: &str) -> NotebookDocDto {
    NotebookDocDto {
        path: d.path.clone(),
        cells: vec![NotebookCellDto {
            id: "c1".into(),
            cell_type: "code".into(),
            source: text.into(),
            execution_count: None,
            outputs_json: "[]".into(),
            metadata_json: "{}".into(),
            edited_since_run: None,
        }],
        metadata_json: d.metadata_json.clone(),
        trusted: d.trusted,
        warehouse: None,
        environment: None,
        fingerprint: d.fingerprint.clone(),
    }
}

fn history(root: &Path) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(root.join("notebooks/.history")) else {
        return vec![];
    };
    let mut files: Vec<PathBuf> = entries.map(|e| e.expect("entry").path()).collect();
    files.sort();
    files
}

#[test]
fn a_file_changed_outside_is_not_replaced_without_a_copy() {
    let dir = tempfile::tempdir().expect("tmp");
    app::init_engine(Some(dir.path().join("data").display().to_string())).expect("engine");
    let project =
        projects::create_project(dir.path().display().to_string(), "Lab".into()).expect("project");
    let root = PathBuf::from(&project.path);
    let mut mine = nb::notebook_create("report".into()).expect("create");
    let file = root.join(&mine.path);
    let read = || std::fs::read_to_string(&file).expect("read");

    // The app's own saves are never in conflict, one after another.
    for text in ["x = 1", "x = 2"] {
        let saved = nb::notebook_save(holding(&mine, text), false).expect("save");
        assert!(!saved.conflict && saved.trusted);
        mine.fingerprint = saved.fingerprint;
    }
    assert!(history(&root).is_empty());

    // Other code arrives, as with a Git pull.
    let theirs = read().replace("x = 2", "x = 'theirs'");
    std::fs::write(&file, &theirs).expect("write");
    let r = nb::notebook_save(holding(&mine, "x = 3"), false).expect("save");
    assert!(r.conflict);
    assert_eq!(r.fingerprint, mine.fingerprint, "the editor's own");
    assert_eq!(read(), theirs, "nothing was written");
    assert!(history(&root).is_empty());

    // The person keeps theirs: the other version is in the history, whole.
    let r = nb::notebook_save(holding(&mine, "x = 3"), true).expect("save");
    assert!(!r.conflict);
    assert!(!r.trusted, "it replaced code that was not trusted");
    mine.fingerprint = r.fingerprint;
    assert!(read().contains("x = 3"));
    let kept = history(&root);
    assert_eq!(kept.len(), 1);
    assert_eq!(std::fs::read_to_string(&kept[0]).expect("copy"), theirs);

    // Outputs and text are not part of the code, and are not lost either.
    let mut v: serde_json::Value = serde_json::from_str(&read()).expect("json");
    v["cells"][0]["outputs"] =
        serde_json::json!([{"output_type": "stream", "name": "stdout", "text": "from Jupyter"}]);
    let jupyter = v.to_string();
    std::fs::write(&file, &jupyter).expect("write");
    let r = nb::notebook_save(holding(&mine, "x = 3"), false).expect("save");
    assert!(r.conflict, "only the outputs differ");
    assert_eq!(read(), jupyter);
    // Trusting the code does not make the other outputs seen.
    nb::notebook_trust(holding(&mine, "x = 3")).expect("the same code");
    let r = nb::notebook_save(holding(&mine, "x = 3"), false).expect("save");
    assert!(r.conflict, "still not the version the editor holds");
    assert_eq!(read(), jupyter);
    // Two copies in one second do not replace each other.
    nb::notebook_save(holding(&mine, "x = 3"), true).expect("save");
    std::fs::write(&file, "<<<<<<< ours").expect("write");
    let r = nb::notebook_save(holding(&mine, "x = 4"), false).expect("save");
    assert!(r.conflict, "a file with merge markers is not replaced");
    let r = nb::notebook_save(holding(&mine, "x = 4"), true).expect("save");
    mine.fingerprint = r.fingerprint;
    let kept: Vec<String> = history(&root)
        .iter()
        .map(|p| std::fs::read_to_string(p).expect("copy"))
        .collect();
    assert_eq!(kept.len(), 3);
    for text in [theirs.as_str(), jupyter.as_str(), "<<<<<<< ours"] {
        assert!(kept.iter().any(|k| k == text), "{text}");
    }

    // The list names the environment, and reading it is not the editor's
    // having seen the file.
    let theirs = {
        let mut v: serde_json::Value = serde_json::from_str(&theirs).expect("json");
        v["metadata"]["hds"]["environment"] = "etl".into();
        v.to_string()
    };
    std::fs::write(&file, &theirs).expect("write");
    let listed = nb::notebooks_list().expect("list");
    assert_eq!(listed[0].environment.as_deref(), Some("etl"));
    let r = nb::notebook_save(holding(&mine, "x = 5"), false).expect("save");
    assert!(r.conflict, "nobody has seen what is there");

    // Opened again, the editor holds what is on disk.
    std::fs::write(&file, &theirs).expect("write");
    let again = nb::notebook_open(mine.path.clone()).expect("open");
    let r = nb::notebook_save(holding(&again, "x = 5"), false).expect("save");
    assert!(!r.conflict);
    assert_eq!(history(&root).len(), 3, "nothing was in the way");
    mine.fingerprint = r.fingerprint;

    // Overwriting without a conflict makes no copy.
    nb::notebook_save(holding(&mine, "x = 6"), true).expect("save");
    assert_eq!(history(&root).len(), 3);

    // A file that is gone is written again.
    std::fs::remove_file(&file).expect("remove");
    let r = nb::notebook_save(holding(&mine, "x = 7"), false).expect("save");
    assert!(!r.conflict);
    assert!(read().contains("x = 7"));
    mine.fingerprint = r.fingerprint;

    // What ran last is kept with the cell, as a hash: opening the notebook
    // says whether the source is still that one.
    let sha256_of_print_1 = "d287bb7f9d15abdc5b6e98536263815744b6ef21c8f3c839fc434ca70d8efe99";
    let ran = serde_json::json!({"hds": {"run": {"source_sha256": sha256_of_print_1}}});
    for (source, edited) in [("print(1)", Some(false)), ("print(2)", Some(true))] {
        let mut d = holding(&mine, source);
        d.cells[0].metadata_json = ran.to_string();
        mine.fingerprint = nb::notebook_save(d, false).expect("save").fingerprint;
        let opened = nb::notebook_open(mine.path.clone()).expect("open");
        assert_eq!(opened.cells[0].edited_since_run, edited, "{source}");
    }
    let d = holding(&mine, "print(1)");
    nb::notebook_save(d, false).expect("save");
    let opened = nb::notebook_open(mine.path.clone()).expect("open");
    assert_eq!(opened.cells[0].edited_since_run, None, "no run is recorded");

    // A SQL cell that takes too long is stopped by its warehouse's name.
    warehouse::warehouse_create("sales".into()).expect("warehouse");
    let path = nb::notebook_create("sql".into()).expect("create").path;
    let slow = std::thread::spawn(move || {
        nb::notebook_run_sql(
            path,
            Some("sales".into()),
            "SELECT count(*) FROM range(1000000000) a, range(1000000000) b".into(),
        )
    });
    let until = std::time::Instant::now() + std::time::Duration::from_secs(60);
    while !slow.is_finished() {
        assert!(std::time::Instant::now() < until, "the cell did not stop");
        nb::notebook_cancel_sql("sales".into()).expect("cancel");
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    let r = slow.join().expect("join").expect("a cell result");
    assert!(!r.ok);
    assert!(r.outputs_json.contains("cancelled"), "{}", r.outputs_json);
}
