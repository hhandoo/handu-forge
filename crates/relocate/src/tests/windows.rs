//! What only Windows does: it refuses to rename or open what another program
//! has open, writes one path in many ways, and has junctions.

use std::fs::{File, OpenOptions};
use std::os::windows::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use hds_governance::quality::{QualityFiles, store};
use hds_metadata::AppStore;
use hds_project::Project;

use super::fixture::file;
use super::{
    Holder, Host, Mutex, World, at, can_test_links, limits, resolved, same, slashes, snapshot,
};
use crate::fail;
use crate::files::rename;
use crate::{Blocked, RelocateError};

const FILE: &str = "HDS_RELOCATE_FILE";
/// Others may read and write the file, not remove or rename it. So most
/// programs open files.
const READ_AND_WRITE: u32 = 3;

/// What the process of [`holding`] does.
pub(super) fn hold() -> File {
    let path = std::env::var_os(FILE).expect("file");
    let mut options = OpenOptions::new();
    let file = options.read(true).share_mode(READ_AND_WRITE).open(path);
    file.expect("open")
}

/// Another program that has `path` open until the result is dropped.
fn holding(w: &World, path: &Path) -> Holder {
    w.holder_with("file", |c| {
        c.env(FILE, path);
    })
}

/// Drop `held` after `time`.
fn soon<T: Send + 'static>(held: T, time: Duration) {
    std::thread::spawn(move || {
        std::thread::sleep(time);
        drop(held);
    });
}

/// The new folder cannot be put in place while another program has a file
/// of the copy open. The old one is as it was and stays in use.
#[test]
fn a_file_of_the_copy_that_stays_open() {
    let w = Arc::new(World::new());
    let before = snapshot(&w.old());
    let held = Arc::new(Mutex::new(None));
    let hook = fail::on({
        let (w, held) = (Arc::clone(&w), Arc::clone(&held));
        move |place| {
            if place == "before-switch" {
                *held.lock() = Some(holding(&w, &w.staged("files/local.duckdb")));
            }
            Ok(())
        }
    });
    let err = w.run().expect_err("a file is open");
    drop(hook);
    let code = match &err {
        RelocateError::Io { source, .. } => source.raw_os_error(),
        other => panic!("{other:?}"),
    };
    assert!(matches!(code, Some(5 | 32)), "{err:?}");
    assert!(!err.to_string().contains(r"\\?\"), "{err}");
    same(&before, &snapshot(&w.old()));
    assert!(w.resolved().pending.is_some());
    assert!(!w.to().data_dir.exists());
    assert!(!w.to().projects_dir.join("Sales.hdw").exists());
    assert_eq!(crate::status(&w.to()).failures, 1);

    held.lock().take();
    let receipt = w.run().expect("move");
    assert!(receipt.earlier_copies.is_empty());
    same(&before, &snapshot(&w.old()));
}

/// A virus scanner that looks at the copy just before it is renamed.
#[test]
fn a_file_of_the_copy_that_is_open_for_a_moment() {
    let w = Arc::new(World::new());
    let hook = fail::on({
        let w = Arc::clone(&w);
        move |place| {
            if place == "before-switch" {
                let held = holding(&w, &w.staged("files/local.duckdb"));
                soon(held, Duration::from_secs(1));
            }
            Ok(())
        }
    });
    w.run().expect("move");
    drop(hook);
    assert!(w.resolved().pending.is_none());
}

/// A file of the old folder that nobody else may read for a moment.
#[test]
fn an_old_file_that_is_locked_for_a_moment() {
    let w = World::new();
    let path = w.old().join("projects/Sales.hdw/data/b.csv");
    let hook = fail::on(move |place| {
        if place == "staging" {
            let alone = OpenOptions::new().read(true).share_mode(0).open(&path);
            soon(alone.expect("open"), Duration::from_secs(3));
        }
        Ok(())
    });
    let receipt = w.run().expect("move");
    drop(hook);
    let copy = receipt.projects[0].to.join("data/b.csv");
    assert_eq!(std::fs::read_to_string(copy).expect("read"), "a,b\n3,4\n");
}

/// A program that only reads a database for a moment is not an app that has
/// it open. One that keeps it open is.
#[test]
fn a_database_that_is_read_for_a_moment() {
    let w = World::new();
    for name in ["app.sqlite", "app.sqlite-shm"] {
        let path = w.old().join(name);
        let open = File::open(&path).expect("open");
        soon(open, Duration::from_millis(300));
        assert_eq!(w.plan(&Host::none()).blocked, None, "{name}");
        let _held = holding(&w, &path);
        assert_eq!(
            w.plan(&Host::none()).blocked,
            Some(Blocked::AppOpen { pid: None }),
            "{name}"
        );
    }
    w.run().expect("move");
}

/// One folder, written in small letters, with `/`, and with `\\?\`.
#[test]
fn paths_in_every_form() {
    let w = World::new();
    let old = w.old().join("projects").join("Sales.hdw");
    let new = w.to().projects_dir.join("Sales.hdw");
    let project = Project::open(&old).expect("project");
    let add = |name: &str, path: &str| {
        project.add_dataset(name, path, "csv").expect("dataset");
    };
    add("small", &at(&old, "data/b.csv").to_lowercase());
    add("slashes", &slashes(&at(&old, "data/x.csv")));
    add("long", &format!(r"\\?\{}", at(&old, "data/y.csv")));
    drop(project);
    w.run().expect("move");
    let project = Project::open(&new).expect("project");
    let sets = project.datasets().expect("datasets");
    let path = |name: &str| {
        let found = sets.iter().find(|d| d.name == name);
        found.expect("dataset").source_path.clone()
    };
    assert_eq!(path("small"), at(&new, "data/b.csv"));
    assert_eq!(path("slashes"), format!("{}/data/x.csv", new.display()));
    assert_eq!(path("long"), format!(r"\\?\{}", at(&new, "data/y.csv")));
}

/// The system names the user's folder in other letters than the disk.
#[test]
fn a_home_folder_in_capitals() {
    let w = World::new();
    let before = snapshot(&w.old());
    let home = PathBuf::from(w.home.display().to_string().to_uppercase());
    let r = resolved(&home);
    let (host, never) = (Host::none(), std::sync::atomic::AtomicBool::new(false));
    let plan = crate::mover::plan(r.pending.expect("data"), r.target, &host, &never, &limits());
    let receipt = crate::mover::run(plan.expect("plan"), &host, &never, &mut |_| {}, &limits());
    receipt.expect("move");
    same(&before, &snapshot(&w.old()));
    let to = w.to();
    let (app, _) = AppStore::open(&to.app_database(), &to.backups_dir()).expect("app");
    let connections = app.list_connections().expect("connections");
    assert_eq!(
        connections[1].config["file_path"],
        serde_json::json!(at(&w.old(), "logs/kept.duckdb")),
        "it was not copied, and is still used where it is"
    );
    let project = Project::open(&to.projects_dir.join("Sales.hdw")).expect("project");
    let rules = QualityFiles::new(project.root()).rules().expect("rules");
    let approved = store::approved_rules(project.database(), &rules).expect("approved");
    assert_eq!(approved.len(), 1);
}

/// A junction, which everybody may make, is a link to a folder.
#[test]
fn a_folder_behind_a_junction() {
    if !can_test_links("a junction") {
        return;
    }
    let w = World::new();
    let (house, disk) = (w.old().join("warehouses"), w.home.join("disk"));
    rename(&house, &disk).expect("away");
    let made = std::process::Command::new("cmd")
        .args(["/D", "/C", "mklink", "/J"])
        .arg(&house)
        .arg(&disk)
        .output()
        .expect("cmd");
    assert!(made.status.success(), "{made:?}");
    file(&disk.join("mine.txt"), "mine");
    let before = (snapshot(&w.old()), snapshot(&disk));
    let receipt = w.run().expect("move");
    same(&before.0, &snapshot(&w.old()));
    same(&before.1, &snapshot(&disk));
    assert_eq!(
        receipt.linked,
        [
            "link-dangling",
            "link-inside",
            "link-out",
            "link-to-old",
            "warehouses"
        ]
    );
    let house = w.to().warehouses_dir();
    assert_eq!(std::fs::read_link(&house).expect("link"), disk);
    let text = std::fs::read_to_string(house.join("mine.txt"));
    assert_eq!(text.expect("read"), "mine");
}
