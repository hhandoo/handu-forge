//! The old folder in use, changing under the copy, and disks that fail.

use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};

use super::{Host, World, limits, same, snapshot};
use crate::fail;
use crate::{Blocked, RelocateError};

fn open(result: crate::Result<crate::Receipt>) -> Option<u32> {
    match result {
        Err(RelocateError::Blocked(Blocked::AppOpen { pid })) => pid,
        other => panic!("{other:?}"),
    }
}

/// An app that is just starting holds nothing but its database.
#[test]
fn an_app_that_only_opened_its_database() {
    let w = World::new();
    for role in ["app", "project"] {
        let holder = w.holder(role);
        let blocked = w.plan(&Host::none()).blocked;
        assert_eq!(
            blocked,
            Some(Blocked::AppOpen {
                pid: Some(holder.pid())
            }),
            "{role}"
        );
        assert_eq!(open(w.run()), Some(holder.pid()));
        assert!(w.staging().is_empty(), "nothing was begun");
    }
    // Both are gone; the files they left mean nothing.
    assert!(w.old().join("app.sqlite-shm").is_file());
    w.run().expect("move");
}

/// One that starts while the data is copied.
#[test]
fn an_app_that_starts_during_the_copy() {
    let w = Arc::new(World::new());
    for place in ["copy-done", "updated"] {
        let holder = Arc::new(super::Mutex::new(None));
        let (world, held) = (Arc::clone(&w), Arc::clone(&holder));
        let hook = fail::on(move |p| {
            if p == place && held.lock().is_none() {
                *held.lock() = Some(world.holder("app"));
            }
            Ok(())
        });
        let pid = open(w.run());
        assert_eq!(pid, holder.lock().as_ref().map(super::Holder::pid));
        drop(hook);
        assert!(w.resolved().pending.is_some() && !w.to().data_dir.exists());
        let status = crate::status(&w.to());
        assert_eq!(status.failures, 0);
        assert!(status.problem.is_some());
        holder.lock().take();
    }
    w.run().expect("move");
}

/// The locks of 0.2.1: a run host, and a runtime.
#[test]
fn held_locks() {
    let w = World::new();
    let hosts = w.old().join("hosts");
    let host = std::fs::File::create(hosts.join("process-4242-1-1.lock")).expect("lock");
    host.lock().expect("hold");
    assert_eq!(
        w.plan(&Host::none()).blocked,
        Some(Blocked::AppOpen { pid: Some(4242) })
    );
    assert_eq!(open(w.run()), Some(4242));
    drop(host);

    let runtime = w.old().join("runtime/runtime.lock");
    let lock = std::fs::File::create(&runtime).expect("lock");
    lock.lock().expect("hold");
    let result = w.run();
    assert!(
        matches!(
            result,
            Err(RelocateError::Blocked(Blocked::RuntimeWontStop {
                pid: None
            }))
        ),
        "{result:?}"
    );
    drop(lock);
    // From then on it is held here: a runtime that starts gives up.
    let hook = fail::on(move |place| {
        if place == "switched" {
            let lock = std::fs::File::open(&runtime).expect("lock");
            assert!(lock.try_lock().is_err());
        }
        Ok(())
    });
    w.run().expect("move");
    drop(hook);
}

/// A file that changes once is copied again; one that never rests stops
/// the move.
#[test]
fn files_that_change_during_the_copy() {
    let w = World::new();
    let changing = w.old().join("projects/Sales.hdw/data/b.csv");
    let (file, times) = (changing.clone(), Arc::new(AtomicU32::new(0)));
    let seen = Arc::clone(&times);
    let hook = fail::on(move |place| {
        if place == "copy-done" {
            let n = times.fetch_add(1, Ordering::Relaxed);
            std::fs::write(&file, format!("change {n}")).expect("change");
        }
        Ok(())
    });
    let err = w.run().expect_err("it never rests");
    assert!(
        matches!(&err, RelocateError::Changed(p) if *p == changing),
        "{err:?}"
    );
    assert_eq!(seen.load(Ordering::Relaxed), 2);
    drop(hook);
    assert!(w.resolved().pending.is_some());

    for place in ["copy-done", "updated"] {
        let w = World::new();
        let old = w.old().join("projects/Sales.hdw/data/b.csv");
        let done = Arc::new(AtomicU32::new(0));
        let hook = fail::on(move |p| {
            if p == place && done.fetch_add(1, Ordering::Relaxed) == 0 {
                std::fs::write(&old, "changed once").expect("change");
            }
            Ok(())
        });
        let receipt = w.run().expect("move");
        drop(hook);
        assert_eq!(
            std::fs::read_to_string(receipt.projects[0].to.join("data/b.csv")).expect("read"),
            "changed once",
            "{place}"
        );
        assert_eq!(receipt.paused_schedules.len(), 1, "{place}: counted once");
    }
}

/// A step that fails, wherever: the old folder is as it was and in use,
/// nothing is left where people look, and the next attempt works.
#[test]
fn a_disk_that_fails() {
    for place in [
        "staging",
        "copied",
        "copy-done",
        "verified",
        "updated",
        "switch",
        "set-aside",
        "placing",
        "placed",
        "before-switch",
    ] {
        let w = World::new();
        super::fixture::file(&w.to().data_dir.join("mine"), "mine");
        let before = (snapshot(&w.old()), snapshot(&w.to().data_dir));
        let hook = fail::on(move |p| {
            if p == place {
                let full = std::io::Error::from(std::io::ErrorKind::StorageFull);
                return Err(RelocateError::io("/disk", full));
            }
            Ok(())
        });
        let err = w.run().expect_err(place);
        assert!(matches!(err, RelocateError::Io { .. }), "{place}: {err:?}");
        drop(hook);
        same(&before.0, &snapshot(&w.old()));
        same(&before.1, &snapshot(&w.to().data_dir));
        assert!(!w.to().projects_dir.join("Sales.hdw").exists(), "{place}");
        let status = crate::status(&w.to());
        assert_eq!(status.failures, 1, "{place}");
        assert!(status.problem.is_some_and(|p| p.contains("/disk")));
        let receipt = w.run().expect(place);
        assert_eq!(receipt.set_aside.len(), 1, "{place}");
        assert_eq!(crate::status(&w.to()).failures, 0);
    }
}

/// A copy that is not what was read.
#[test]
fn a_copy_that_is_damaged() {
    let w = Arc::new(World::new());
    let world = Arc::clone(&w);
    let hook = fail::on(move |place| {
        if place == "copy-done" {
            let dirs = world.staging();
            let dir = dirs.iter().find(|d| d.join("files").is_dir());
            let file = dir.expect("staging").join("files/local.duckdb");
            std::fs::write(file, "b file").expect("damage");
        }
        Ok(())
    });
    assert!(matches!(w.run(), Err(RelocateError::NotTheSame(_))));
    drop(hook);
    assert!(w.resolved().pending.is_some());
    w.run().expect("move");
}

#[test]
fn a_folder_that_cannot_be_written_to() {
    use std::os::unix::fs::PermissionsExt;
    let w = World::new();
    let to = w.to();
    std::fs::create_dir(&to.projects_dir).expect("projects");
    let set = |mode| {
        std::fs::set_permissions(&to.projects_dir, std::fs::Permissions::from_mode(mode))
            .expect("mode");
    };
    set(0o500);
    // Root may write anywhere.
    if std::fs::write(to.projects_dir.join("x"), "").is_ok() {
        return;
    }
    let result = w.run();
    set(0o700);
    match result {
        Err(RelocateError::Blocked(Blocked::NotWritable { folder, .. })) => {
            assert_eq!(folder, to.projects_dir);
        }
        other => panic!("{other:?}"),
    }
    w.run_with(&Host::none(), &limits()).expect("move");
}
