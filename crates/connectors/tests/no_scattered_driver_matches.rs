//! What differs between databases is said once, in their descriptors
//! (`src/engines`). This test reads the sources and fails when code elsewhere
//! names a database engine, which is how a new one gets forgotten.
//!
//! The places that may are listed with the reason and how many lines they
//! have. When this test fails on new code, ask the driver instead (`sql()`,
//! `capabilities()`, `modeling`, …), and add a fact to the descriptor when
//! none fits. A lower number than listed is fine; lower the list with it.

use std::path::{Path, PathBuf};

/// (file, lines that may name an engine, why)
const ALLOWED: &[(&str, usize, &str)] = &[
    (
        "crates/connectors/src/adapters/mysql.rs",
        4,
        "tells apart the two servers that speak this protocol; the system database `mysql`",
    ),
    (
        "crates/connectors/src/adapters/sqlite.rs",
        3,
        "the adapter of this engine alone",
    ),
    (
        "crates/connectors/src/adapters/duckdb.rs",
        3,
        "the adapter of this engine alone",
    ),
    (
        "crates/service/src/review.rs",
        5,
        "REVIEW_BASE, fixed on purpose",
    ),
    (
        "crates/file_engine/src/sql_text.rs",
        8,
        "tokens of the lexers, not of engines",
    ),
    (
        "crates/file_engine/src/analytics.rs",
        4,
        "DuckDB extension names",
    ),
    ("crates/file_engine/src/format.rs", 4, "file extensions"),
    ("crates/warehouse/src/backup.rs", 1, "file extension"),
    ("crates/core/src/logging.rs", 3, "names of crates that log"),
    (
        "crates/modeler/src/model.rs",
        8,
        "tokens of the modeler's dialects",
    ),
    (
        "crates/bridge/src/api/app.rs",
        3,
        "versions of the linked libraries",
    ),
    (
        "crates/bridge/src/api/lineage.rs",
        6,
        "until the bridge uses ConnInfo::driver and Driver::default_database",
    ),
    (
        "packages/sql_editor/lib/src/tokenizer.dart",
        1,
        "`forDriver`, until SQL Studio gets the lexer from the engine",
    ),
    (
        "apps/desktop/lib/src/modeler/model_doc.dart",
        7,
        "tokens of the modeler's dialects",
    ),
    (
        "apps/desktop/lib/src/modeler/modeler_dialogs.dart",
        1,
        "the modeler's default dialect",
    ),
    (
        "apps/desktop/lib/src/shell/actions.dart",
        2,
        "file extensions",
    ),
    (
        "apps/desktop/lib/src/connections/connection_dialogs.dart",
        2,
        "until the form is built from the descriptor",
    ),
    (
        "apps/desktop/lib/src/sql_studio/sql_studio_controller.dart",
        5,
        "Local DuckDB as a target; the rest until SqlInfo reaches SQL Studio",
    ),
];

const CONSTANTS: [&str; 5] = ["Postgres", "MySql", "MariaDb", "Sqlite", "DuckDb"];

fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .canonicalize()
        .expect("repository")
}

fn collect(dir: &Path, extension: &str, out: &mut Vec<PathBuf>) {
    for entry in std::fs::read_dir(dir).expect("folder") {
        let path = entry.expect("entry").path();
        if path.is_dir() {
            collect(&path, extension, out);
        } else if path.extension().is_some_and(|e| e == extension) {
            out.push(path);
        }
    }
}

/// The lines of `text` that name one of the engines: a `Driver::X` constant,
/// or a string that is one of `names`. Comments, and the test module at the
/// end of a Rust file, do not count.
fn naming_lines(text: &str, names: &[String]) -> Vec<usize> {
    let code = text
        .find("#[cfg(test)]\nmod ")
        .map_or(text, |end| &text[..end]);
    code.lines()
        .enumerate()
        .filter(|(_, line)| !line.trim_start().starts_with("//"))
        .filter(|(_, line)| {
            CONSTANTS.iter().any(|c| {
                line.match_indices(&format!("Driver::{c}")).any(|(i, m)| {
                    !line[i + m.len()..].starts_with(|c: char| c.is_alphanumeric() || c == '_')
                })
            }) || names.iter().any(|n| line.contains(n.as_str()))
        })
        .map(|(i, _)| i + 1)
        .collect()
}

fn quoted_names() -> Vec<String> {
    hds_connectors::Driver::all()
        .flat_map(|d| [d.token, d.config_name])
        .flat_map(|n| [format!("\"{n}\""), format!("'{n}'")])
        .collect()
}

#[test]
fn no_scattered_driver_matches() {
    let root = root();
    let mut files = Vec::new();
    for (group, sources, extension) in [("crates", "src", "rs"), ("packages", "lib", "dart")] {
        for entry in std::fs::read_dir(root.join(group)).expect("folder") {
            let dir = entry.expect("entry").path().join(sources);
            if dir.is_dir() {
                collect(&dir, extension, &mut files);
            }
        }
    }
    collect(&root.join("apps/desktop/lib"), "dart", &mut files);
    assert!(files.len() > 100, "only {} source files found", files.len());

    let names = quoted_names();
    let mut found = Vec::new();
    for file in files {
        let path = file
            .strip_prefix(&root)
            .expect("below the repository")
            .to_string_lossy()
            .replace('\\', "/");
        if path.starts_with("crates/connectors/src/engines/")
            || path == "crates/connectors/src/registry.rs"
            || path.contains("frb_generated")
        {
            continue;
        }
        let text = std::fs::read_to_string(&file)
            .expect("source")
            .replace("\r\n", "\n");
        let lines = naming_lines(&text, &names);
        let allowed = ALLOWED
            .iter()
            .find(|(p, ..)| *p == path)
            .map_or(0, |(_, n, _)| *n);
        if lines.len() > allowed {
            found.push(format!(
                "{path}: {} lines name a database engine ({allowed} allowed): {lines:?}",
                lines.len()
            ));
        }
    }
    assert!(found.is_empty(), "\n{}", found.join("\n"));
}

/// The search itself finds what it should.
#[test]
fn engine_names_are_recognised() {
    let names = quoted_names();
    let text = "match d {\n    Driver::MySql | Driver::MariaDb => 1,\n    // Driver::Sqlite\n    \
                x == \"duckdb\"\n    Driver::MySqlish\n    d == 'my_sql'\n}\n\
                #[cfg(test)]\nmod tests {\n    Driver::Sqlite\n}\n";
    assert_eq!(naming_lines(text, &names), [2, 4, 6]);
}
