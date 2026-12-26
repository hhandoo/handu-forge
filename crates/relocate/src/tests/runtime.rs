//! The background runtime and its start-up entry.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use hds_core::AppPaths;
use hds_service::UnitState;

use super::{Host, World, limits};
use crate::fail;
use crate::state::UnitResult;
use crate::{Blocked, Phase, RelocateError, RuntimeControl, SystemRuntime};

pub(super) const ON: UnitState = UnitState::Ours {
    enabled: true,
    active: true,
};

/// Runs in progress are waited for, never cut short.
#[test]
fn background_runs_end_first() {
    let w = World::new();
    let host = Host::with(vec![0, 2, 2, 1, 0], ON);
    let plan = w.plan(&host);
    let mut waited = Vec::new();
    let receipt = crate::mover::run(
        plan,
        &host,
        &AtomicBool::new(false),
        &mut |p| {
            if p.phase == Phase::Waiting && !p.item.is_empty() {
                waited.push(p.item);
            }
        },
        &limits(),
    )
    .expect("move");
    assert_eq!(
        waited,
        ["2 background runs", "2 background runs", "1 background run"]
    );
    assert_eq!(receipt.unit, UnitResult::Done);
    assert_eq!(
        host.calls(),
        ["drain", "rewrite Ours { enabled: true, active: true }"]
    );

    let w = World::new();
    let host = Host::with(vec![3], ON);
    let plan = w.plan(&host);
    assert_eq!(plan.blocked, Some(Blocked::RunsInProgress { count: 3 }));
    let cancel = Arc::new(AtomicBool::new(false));
    let set = Arc::clone(&cancel);
    let result = crate::mover::run(
        plan,
        &host,
        &cancel,
        &mut |p| {
            if p.phase == Phase::Waiting {
                set.store(true, Ordering::Relaxed);
            }
        },
        &limits(),
    );
    assert!(matches!(result, Err(RelocateError::Cancelled)));
    assert!(host.calls().is_empty(), "it was not touched");
}

/// After a move that did not work the schedules go on in the old folder.
#[test]
fn the_runtime_starts_again_after_a_failure() {
    let w = World::new();
    let host = Host::with(vec![0], ON);
    let hook = fail::on(|p| {
        if p == "verified" {
            return Err(RelocateError::Refused("a test".into()));
        }
        Ok(())
    });
    w.run_with(&host, &limits()).expect_err("fails");
    drop(hook);
    assert_eq!(host.calls(), ["drain", "start"]);

    // One the app did not survive: whoever uses the old folder next starts
    // it, once.
    let w = World::new();
    assert!(!super::killed_at(&w, "move", "copied").status.success());
    let host = Host::with(Vec::new(), ON);
    let held = crate::use_old_folder(&w.resolved(), &host).expect("use");
    assert_eq!(host.calls(), ["start"]);
    drop(held);
    let _held = crate::use_old_folder(&w.resolved(), &host).expect("use");
    assert_eq!(host.calls(), ["start"]);
}

/// The entry is written at a later start when systemd does not answer.
#[test]
fn an_entry_that_cannot_be_written_yet() {
    let w = World::new();
    let host = Host::with(vec![0], ON);
    host.refuse_rewrite.store(true, Ordering::Relaxed);
    let receipt = w.run_with(&host, &limits()).expect("move");
    assert_eq!(receipt.unit, UnitResult::Pending);
    assert_eq!(
        receipt.unit_problem.as_deref(),
        Some("systemd does not answer")
    );
    assert!(receipt.old_folder_needed());
    let again = crate::finish(&w.to(), &host)
        .expect("finish")
        .expect("left");
    assert_eq!(again.unit, UnitResult::Pending);
    host.refuse_rewrite.store(false, Ordering::Relaxed);
    let done = crate::finish(&w.to(), &host)
        .expect("finish")
        .expect("left");
    assert_eq!((done.unit, done.unit_problem), (UnitResult::Done, None));
    assert!(crate::finish(&w.to(), &host).expect("finish").is_none());
}

/// An entry the app did not write is left alone and named.
#[test]
fn a_foreign_entry() {
    let w = World::new();
    let host = Host::with(Vec::new(), UnitState::Foreign);
    let receipt = w.run_with(&host, &limits()).expect("move");
    assert_eq!(receipt.unit, UnitResult::None);
    assert!(host.calls().is_empty());
    assert!(
        receipt
            .still_pointing
            .iter()
            .any(|s| s.path == "hds-runtime.service")
    );
}

/// Where the app has no start-up entry (Windows, macOS), and no runtime
/// answers.
#[test]
fn a_system_without_a_start_up_entry() {
    let w = World::new();
    let (old, to) = w.paths();
    let none = SystemRuntime {
        systemd: None,
        program: |_: &AppPaths| Err("unused".to_string()),
    };
    assert_eq!(none.running(&old), Ok(None));
    assert_eq!(none.entry(), Ok(UnitState::Absent));
    assert_eq!(none.rewrite_entry(&to, ON), Ok(()));
    assert_eq!(none.start_entry(), Ok(()));
    let receipt = w.run_with(&none, &limits()).expect("move");
    assert_eq!(receipt.unit, UnitResult::None);
}
