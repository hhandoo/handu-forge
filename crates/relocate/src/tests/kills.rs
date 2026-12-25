//! A process that is killed at any point, and the next one.

use super::{Host, World, killed_at, result, same, snapshot};
use crate::state::UnitResult;
use hds_service::UnitState;

/// Killed at `place`, taken up again: the same as if nothing had happened.
/// `after_switch`: the new folder is already the one in use.
fn killed(place: &str, after_switch: bool, prepare: impl Fn(&World)) {
    let w = World::new();
    prepare(&w);
    let to = w.to();
    let before = snapshot(&w.old());
    let out = killed_at(&w, "move", place);
    let said = String::from_utf8_lossy(&out.stdout);
    assert!(
        !out.status.success() && !said.contains("moved"),
        "{place}: it was not killed: {said}{}",
        String::from_utf8_lossy(&out.stderr)
    );
    same(&before, &snapshot(&w.old()));
    assert_eq!(w.resolved().pending.is_none(), after_switch, "{place}");

    // The runtime was stopped by the first attempt.
    let stopped = UnitState::Ours {
        enabled: true,
        active: false,
    };
    let host = Host::with(Vec::new(), stopped);
    let receipt = if after_switch {
        crate::finish(&to, &host).expect("finish").expect("left")
    } else {
        let failures = crate::status(&to).failures;
        assert_eq!(failures, 1, "{place}: it counts");
        w.run_with(&host, &super::limits()).expect("move")
    };
    assert_eq!(receipt.unit, UnitResult::Done);
    let runtime = host.calls();
    let rewritten: &[&str] = match place {
        // It was done already.
        "unit" => &[],
        _ => &["rewrite Ours { enabled: true, active: true }"],
    };
    assert_eq!(
        runtime, rewritten,
        "{place}: it runs again, as before the first attempt"
    );
    assert_eq!(crate::status(&to), crate::Status::default(), "{place}");
    assert!(w.staging().is_empty(), "{place}: {:?}", w.staging());
    assert!(receipt.earlier_copies.is_empty(), "{place}");
    assert!(crate::finish(&to, &host).expect("finish").is_none());
    same(&before, &snapshot(&w.old()));

    // The same old folder again, without an interruption.
    let resumed = result(&w.home);
    let aside = w.dir.path().join("aside");
    std::fs::create_dir(&aside).expect("aside");
    std::fs::rename(&to.data_dir, aside.join("data")).expect("aside");
    std::fs::rename(&to.projects_dir, aside.join("projects")).expect("aside");
    prepare(&w);
    let host = Host::with(vec![0], stopped);
    let whole = w.run_with(&host, &super::limits()).expect("move");
    let uninterrupted = result(&w.home);
    for (path, line) in &uninterrupted {
        assert_eq!(resumed.get(path), Some(line), "{place}: {path}");
    }
    assert_eq!(resumed.len(), uninterrupted.len(), "{place}");
    assert_eq!(receipt.still_pointing, whole.still_pointing, "{place}");
    assert_eq!(receipt.paused_schedules, whole.paused_schedules, "{place}");
    assert_eq!(receipt.projects, whole.projects, "{place}");
}

#[test]
fn before_and_while_copying() {
    for place in ["drained", "staging", "copied:1", "copied:20", "copy-done"] {
        killed(place, false, |_| {});
    }
}

#[test]
fn after_copying() {
    for place in ["verified", "updated", "switch"] {
        killed(place, false, |_| {});
    }
}

#[test]
fn while_projects_are_put_in_place() {
    for place in ["placing:1", "placed:1", "placed:2", "before-switch"] {
        killed(place, false, |_| {});
    }
}

#[test]
fn with_something_in_the_way() {
    killed("set-aside", false, |w| {
        super::fixture::file(&w.to().data_dir.join("mine"), "mine");
    });
}

#[test]
fn after_the_switch() {
    for place in ["switched", "unit"] {
        killed(place, true, |_| {});
    }
}

/// The copy of a project that is a link is a link. Taking the copy up again,
/// or giving it up, never goes through it to the user's files.
#[test]
fn a_staged_link_is_not_followed() {
    let w = World::new();
    let (real, link) = (
        w.home.join("disk.hdw"),
        w.old().join("projects/Zweites Büro.hdw"),
    );
    std::fs::rename(&link, &real).expect("away");
    std::os::unix::fs::symlink(&real, &link).expect("link");
    let before = snapshot(&real);
    for place in ["copy-done", "before-switch"] {
        assert!(!killed_at(&w, "move", place).status.success());
        same(&before, &snapshot(&real));
    }
    let left = crate::start_over(&w.resolved()).expect("start over");
    assert_eq!(left.len(), 3, "{left:?}");
    same(&before, &snapshot(&real));
    assert!(!killed_at(&w, "move", "copy-done").status.success());
    std::fs::remove_file(&link).expect("the project is gone");
    w.run().expect("move");
    same(&before, &snapshot(&real));
}

/// Killed on the way again and again.
#[test]
fn killed_again() {
    let w = World::new();
    let before = snapshot(&w.old());
    for place in ["copied:5", "placed:1", "placed:1", "before-switch"] {
        let out = killed_at(&w, "move", place);
        assert!(!out.status.success(), "{place}");
        same(&before, &snapshot(&w.old()));
    }
    assert!(!crate::status(&w.to()).starts_by_itself());
    crate::try_again_at_next_start(&w.to()).expect("again");
    assert!(crate::status(&w.to()).starts_by_itself());
    let receipt = w.run().expect("move");
    assert!(receipt.earlier_copies.is_empty());
    let names: Vec<_> = std::fs::read_dir(w.to().projects_dir)
        .expect("projects")
        .count()
        .to_string()
        .chars()
        .collect();
    assert_eq!(names, ['3'], "each once");
}

/// A project put in place by a killed attempt, and then changed in the old
/// folder: both are kept, and the newer one is used.
#[test]
fn changed_after_it_was_put_in_place() {
    let w = World::new();
    assert!(!killed_at(&w, "move", "before-switch").status.success());
    let first = w.to().projects_dir.join("Sales.hdw");
    assert!(first.is_dir());
    super::fixture::file(&w.old().join("projects/Sales.hdw/later.txt"), "later");
    let receipt = w.run().expect("move");
    assert_eq!(receipt.earlier_copies, [first]);
    let sales = &receipt.projects[0];
    assert_eq!(sales.to, w.to().projects_dir.join("Sales (2).hdw"));
    assert!(sales.to.join("later.txt").is_file());
}

/// A torn last line of the journal, and a copy that was damaged on the
/// disk, are both noticed.
#[test]
fn a_damaged_staging_folder() {
    let w = World::new();
    assert!(!killed_at(&w, "move", "copy-done").status.success());
    let staging = w
        .staging()
        .into_iter()
        .find(|d| d.join(crate::copy::JOURNAL).is_file())
        .expect("staging");
    let journal = staging.join(crate::copy::JOURNAL);
    let mut text = std::fs::read(&journal).expect("journal");
    text.truncate(text.len() - 7);
    std::fs::write(&journal, text).expect("torn");
    std::fs::write(staging.join("files/local.duckdb"), "b file").expect("damage");
    std::fs::write(staging.join("files/unknown"), "x").expect("more");
    w.run().expect("move");
    let files = w.to().data_dir.join("files");
    assert_eq!(
        std::fs::read_to_string(files.join("local.duckdb")).expect("read"),
        "a file"
    );
    assert!(!files.join("unknown").exists());
}
