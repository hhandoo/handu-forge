//! `hds-runtime raise-event` records a custom event for the leader to
//! start the triggers waiting for it (ADR-0044).

mod common;

use chrono::{Duration, Utc};
use common::hds_runtime;
use hds_core::AppPaths;
use hds_scheduler::Ledger;

#[test]
fn the_command_line_raises_events_into_the_shared_ledger() {
    let root = tempfile::tempdir().expect("tmp");
    let paths = AppPaths::rooted_at(root.path());
    let before = Utc::now() - Duration::seconds(1);

    let out = hds_runtime(root.path())
        .args(["raise-event", "orders_ready", "--data-dir"])
        .arg(&paths.data_dir)
        .output()
        .expect("raise-event");
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let said = String::from_utf8_lossy(&out.stdout);
    assert!(said.starts_with("event orders_ready raised"), "{said}");
    assert!(
        said.contains("the background runtime is not running"),
        "{said}"
    );

    let ledger = Ledger::open(&paths.runtime_database(), &paths.backups_dir()).expect("ledger");
    let raised = ledger
        .raised_events("orders_ready", before, 10)
        .expect("events");
    assert_eq!(raised.len(), 1);
    assert_eq!(raised[0].source, "from the command line");

    // Only the data folder is used, so nothing else appears in it.
    assert!(!paths.data_dir.join("logs").exists() && !paths.data_dir.join("cache").exists());

    // A bad name is refused and nothing is recorded.
    let out = hds_runtime(root.path())
        .args(["raise-event", "two words", "--data-dir"])
        .arg(&paths.data_dir)
        .output()
        .expect("raise-event");
    assert!(!out.status.success());
    assert!(String::from_utf8_lossy(&out.stderr).contains("name the event"));
    let out = hds_runtime(root.path())
        .args(["raise-event"])
        .output()
        .expect("raise-event");
    assert_eq!(out.status.code(), Some(2), "the name is required");
    assert_eq!(
        ledger
            .raised_events("two words", before, 10)
            .expect("events")
            .len(),
        0
    );
}
