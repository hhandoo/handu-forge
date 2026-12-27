//! Moving the data of an earlier version through the bridge, in the order
//! the app does it: look, move, start. Each part is a process of its own
//! (the engine starts once in a process) with a made-up home folder and
//! stand-ins for `systemctl` and `loginctl`.
#![cfg(target_os = "linux")]

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

use hds_bridge::api::storage::{self, RelocationProgressDto};
use hds_bridge::api::{app, projects};
use hds_core::paths::LEGACY_DATA_FOLDER_NAME;
use hds_metadata::AppStore;
use hds_project::Project;

const PART: &str = "HDS_BRIDGE_TEST_PART";

/// A made-up user with the data of an earlier version.
struct Home {
    path: PathBuf,
    _dir: tempfile::TempDir,
}

impl Home {
    fn path(&self) -> &Path {
        &self.path
    }

    fn old(&self) -> PathBuf {
        old(self.path())
    }

    fn new() -> Self {
        Self::below("")
    }

    /// The home folder is `below` a temporary folder.
    fn below(below: &str) -> Self {
        let dir = tempfile::tempdir().expect("tmp");
        let path = dir.path().join(below);
        std::fs::create_dir_all(&path).expect("home");
        let home = Self { path, _dir: dir };
        let data = home.old();
        let sales = Project::create(&data.join("projects/Sales"), "Sales").expect("project");
        std::fs::write(sales.root().join("data.csv"), "a\n1\n").expect("data");
        let (store, _) = AppStore::open(&data.join("app.sqlite"), &data.join("backups"))
            .expect("the app's database");
        store
            .touch_recent_project(&sales.root().display().to_string(), "Sales")
            .expect("recent");
        std::fs::write(data.join("approval.key"), [7u8; 32]).expect("key");
        std::fs::set_permissions(
            data.join("approval.key"),
            std::fs::Permissions::from_mode(0o600),
        )
        .expect("mode");
        let tools = home.path().join("tools");
        std::fs::create_dir(&tools).expect("tools");
        // No start-up entry is there, so nothing has to be asked of it.
        for name in ["systemctl", "loginctl"] {
            let tool = tools.join(name);
            std::fs::write(&tool, "#!/bin/sh\nexit 1\n").expect("tool");
            std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o755)).expect("mode");
        }
        home
    }

    /// Run `part` as the app of this user would run.
    fn run(&self, part: &str, more: &[(&str, &Path)]) {
        let out = command(self.path(), part, more).output().expect("run");
        let text = String::from_utf8_lossy(&out.stdout);
        assert!(
            out.status.success() && text.contains(&format!("{part} is done")),
            "{part}: {text}{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }
}

fn command(home: &Path, part: &str, more: &[(&str, &Path)]) -> Command {
    let tools = home.join("tools");
    let mut c = Command::new(std::env::current_exe().expect("exe"));
    c.args(["--exact", "one_part", "--nocapture"])
        .env(PART, part)
        .env("HOME", home)
        .env("XDG_CONFIG_HOME", home.join(".config"))
        .env("XDG_DATA_HOME", home.join(".local/share"))
        .env("XDG_STATE_HOME", home.join(".local/state"))
        .env("XDG_CACHE_HOME", home.join(".cache"))
        .env("XDG_RUNTIME_DIR", home.join("run"))
        .env("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent/bus")
        .env("HDS_SYSTEMCTL", tools.join("systemctl"))
        .env("HDS_LOGINCTL", tools.join("loginctl"))
        .env("HDS_SYSTEMD_UNIT_DIR", home.join("units"))
        .env_remove("HDS_DATA_DIR")
        .envs(more.iter().copied());
    c
}

fn old(home: &Path) -> PathBuf {
    let name = LEGACY_DATA_FOLDER_NAME.to_lowercase().replace(' ', "");
    home.join(".local/share").join(name)
}

fn text(p: &Path) -> String {
    p.display().to_string()
}

fn mode(p: &Path) -> u32 {
    std::fs::metadata(p).expect("meta").permissions().mode() & 0o777
}

fn relocate() -> Vec<RelocationProgressDto> {
    let mut events = Vec::new();
    storage::run_relocation_with(&mut |e| events.push(e));
    let last = events.last().expect("events");
    assert!(last.finished);
    assert!(events.iter().rev().skip(1).all(|e| !e.finished));
    events
}

fn until(what: &str, mut f: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(30);
    while !f() {
        assert!(Instant::now() < deadline, "timed out: {what}");
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// Look, move, start.
fn moved(home: &Path) {
    let old = old(home);
    let new = home.join(".local/share/handuforge");
    let projects_dir = home.join(hds_core::paths::APP_FOLDER);

    let plan = storage::relocation_plan().expect("plan").expect("a move");
    assert_eq!(
        (plan.from, plan.to, plan.projects_to),
        (text(&old), text(&new), text(&projects_dir))
    );
    assert_eq!(plan.project_names, ["Sales.hdw"]);
    assert!(plan.bytes > 0 && plan.files > 2);
    assert_eq!((plan.blocked, plan.blocked_kind), (None, None));
    assert!(plan.auto_start && plan.last_problem.is_none());
    let info = storage::storage_info().expect("info");
    assert!(info.using_old_folder && info.relocation.is_none());
    assert_eq!(info.data_dir, text(&old));
    assert!(!new.exists(), "looking changes nothing");

    let events = relocate();
    let last = events.last().expect("last");
    assert_eq!((&last.error, last.cancelled), (&None, false));
    for phase in ["copying", "verifying", "switching"] {
        assert!(events.iter().any(|e| e.phase == phase), "{phase}");
    }
    assert!(storage::relocation_plan().expect("plan").is_none());
    let again = relocate();
    assert_eq!(again.len(), 1, "nothing is left to do");
    assert_eq!(again[0].error, None);

    // As if the app had ended before it did what comes after the switch.
    let rest = new.join(".relocation-rest.json");
    std::fs::write(
        &rest,
        r#"{"format":1,"runtime":null,"packages":{},"audited":false,"staging":null}"#,
    )
    .expect("rest");
    let status = app::init_engine(None).expect("engine");
    assert_eq!(status.data_dir, text(&new));
    until("the rest is done beside the start", || !rest.exists());

    let recent = projects::recent_projects().expect("recent");
    assert_eq!(recent.len(), 1);
    let project = projects_dir.join("Sales.hdw");
    assert_eq!(recent[0].path, text(&project));
    assert!(recent[0].exists);
    projects::open_project(recent[0].path.clone()).expect("open");
    assert!(old.join("app.sqlite").is_file(), "the original stays");
    assert!(old.join("projects/Sales.hdw/data.csv").is_file());

    // What happened is shown until the person has seen it.
    let info = storage::storage_info().expect("info");
    assert!(!info.using_old_folder && !info.is_override);
    assert_eq!(info.projects_dir, text(&projects_dir));
    assert!(info.projects_dir_is_default && info.last_problem.is_none());
    let receipt = info.relocation.expect("receipt");
    assert_eq!(receipt.projects[0].name, "Sales.hdw");
    assert_eq!(receipt.projects[0].state, "copied");
    assert_eq!(receipt.projects[0].detail, text(&project));
    assert_eq!(receipt.unit, "none");
    assert!(!receipt.seen && !receipt.old_folder_needed);
    storage::acknowledge_relocation().expect("seen");
    let info = storage::storage_info().expect("info");
    assert!(info.relocation.expect("receipt").seen);

    // Too late now.
    let last = relocate().pop().expect("last");
    let why = last.error.expect("refused");
    assert!(why.contains("in use"), "{why}");
    assert!(storage::relocation_plan().expect("plan").is_none());

    // Another folder for new projects.
    assert!(storage::set_projects_dir(Some(text(&home.join("nowhere")))).is_err());
    let own = home.join("Work");
    std::fs::create_dir(&own).expect("dir");
    let info = storage::set_projects_dir(Some(text(&own))).expect("choose");
    assert_eq!(info.projects_dir, text(&own));
    assert!(!info.projects_dir_is_default);
    std::fs::remove_dir(&own).expect("gone");
    let info = storage::storage_info().expect("info");
    assert_eq!(info.projects_dir, text(&projects_dir), "the default helps");
    let why = info.last_problem.expect("why");
    assert!(why.contains("Work"), "{why}");
    let info = storage::set_projects_dir(None).expect("default");
    assert!(info.projects_dir_is_default && info.last_problem.is_none());
}

/// The person says "not now": the app works with the old folder, and no
/// other window moves it meanwhile.
fn not_now(home: &Path) {
    storage::relocation_plan().expect("plan").expect("a move");
    storage::retry_relocation_at_next_start().expect("retry");
    assert!(storage::relocation_start_over()
        .expect("start over")
        .is_empty());
    let status = app::init_engine(None).expect("engine");
    assert_eq!(status.data_dir, text(&old(home)));
    assert_eq!(projects::recent_projects().expect("recent").len(), 1);
    let info = storage::storage_info().expect("info");
    assert!(info.using_old_folder && info.relocation.is_none());
    assert!(relocate().pop().expect("last").error.is_some());
    let out = command(home, "another_window", &[]).output().expect("run");
    assert!(
        out.status.success(),
        "{}{}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
}

fn another_window() {
    let plan = storage::relocation_plan().expect("plan").expect("a move");
    assert_eq!(plan.blocked_kind.as_deref(), Some("app_open"));
    assert!(plan.blocked.expect("why").contains("another window"));
    let last = relocate().pop().expect("last");
    assert_eq!(last.blocked_kind.as_deref(), Some("app_open"));
    assert!(last.error.is_some() && !last.cancelled);
}

fn cancelled(home: &Path) {
    let mut events = Vec::new();
    storage::run_relocation_with(&mut |e| {
        storage::cancel_relocation();
        events.push(e);
    });
    let last = events.last().expect("last");
    assert!(last.finished && last.cancelled, "{:?}", last.error);
    assert_eq!(last.error, None);
    // A cancel is no failure, and the next attempt is not cancelled.
    let plan = storage::relocation_plan().expect("plan").expect("a move");
    assert!(plan.auto_start);
    assert_eq!(relocate().pop().expect("last").error, None);
    let status = app::init_engine(None).expect("engine");
    assert_eq!(status.data_dir, text(&home.join(".local/share/handuforge")));
}

/// Looking at the data again does not take back a cancel.
fn cancelled_while_looking() {
    let mut looking = None;
    let mut last = None;
    storage::run_relocation_with(&mut |e| {
        if looking.is_none() {
            storage::cancel_relocation();
            looking = Some(std::thread::spawn(storage::relocation_plan));
            std::thread::sleep(Duration::from_millis(300));
        }
        last = Some(e);
    });
    let last = last.expect("last");
    assert!(last.finished && last.cancelled, "{:?}", last.error);
    let plan = looking.expect("looking").join().expect("thread");
    assert!(plan.expect("plan").is_some(), "there is still a move");
}

/// "Not now", but the app cannot start; then the person moves the data after
/// all. The attempt to start does not count as another window.
fn failed_start(home: &Path) {
    let cache = home
        .join(".cache")
        .join(old(home).file_name().expect("name"));
    std::fs::create_dir_all(home.join(".cache")).expect("dir");
    std::fs::write(&cache, "in the way").expect("file");
    assert!(app::init_engine(None).is_err());
    std::fs::remove_file(&cache).expect("gone");
    let plan = storage::relocation_plan().expect("plan").expect("a move");
    assert_eq!(plan.blocked, None);

    std::fs::write(&cache, "in the way").expect("file");
    assert!(app::init_engine(None).is_err());
    std::fs::remove_file(&cache).expect("gone");
    assert_eq!(relocate().pop().expect("last").error, None);
    let status = app::init_engine(None).expect("engine");
    assert_eq!(status.data_dir, text(&home.join(".local/share/handuforge")));
}

/// A given data folder: nothing is moved, and the user's own folders are
/// left alone.
fn override_folder(home: &Path) {
    assert!(storage::relocation_plan().expect("plan").is_none());
    let events = relocate();
    assert!(events.len() == 1 && events[0].error.is_none());
    let status = app::init_engine(None).expect("engine");
    assert_eq!(status.data_dir, text(&home.join("given/data")));
    let info = storage::set_projects_dir(Some(text(home))).expect("nothing");
    assert!(info.is_override && !info.using_old_folder);
    assert_eq!(info.projects_dir, text(&home.join("given/projects")));
    storage::acknowledge_relocation().expect("nothing");
    storage::retry_relocation_at_next_start().expect("nothing");
    assert!(!home.join(".config").exists());

    // The folder for projects is made for the user alone; others are not.
    projects::create_project(info.projects_dir.clone(), "First".into()).expect("project");
    assert_eq!(mode(Path::new(&info.projects_dir)), 0o700);
    let own = home.join("own");
    std::fs::create_dir(&own).expect("own");
    std::fs::set_permissions(&own, std::fs::Permissions::from_mode(0o755)).expect("mode");
    projects::create_project(text(&own), "Second".into()).expect("project");
    assert_eq!(mode(&own), 0o755);
}

/// The new data folder is a link to a disk that is not there. The old data
/// is not used in its place, and the message names the folder.
fn out_of_reach(home: &Path) {
    let new = home.join(".local/share/handuforge");
    std::os::unix::fs::symlink(home.join("not-mounted"), &new).expect("link");
    assert!(storage::relocation_plan().expect("plan").is_none());
    let e = app::init_engine(None).err().expect("no data folder");
    let why = format!("{e:#}");
    assert!(why.contains(&text(&new)), "{why}");
    assert!(why.contains("os error"), "{why}");
}

/// Does nothing unless started by one of the tests below.
#[test]
fn one_part() {
    let Ok(part) = std::env::var(PART) else {
        return;
    };
    let home = PathBuf::from(std::env::var_os("HOME").expect("home"));
    match part.as_str() {
        "moved" => moved(&home),
        "not_now" => not_now(&home),
        "another_window" => another_window(),
        "cancelled" => cancelled(&home),
        "cancelled_while_looking" => cancelled_while_looking(),
        "failed_start" => failed_start(&home),
        "override_folder" => override_folder(&home),
        "out_of_reach" => out_of_reach(&home),
        other => panic!("{other}"),
    }
    println!("{part} is done");
}

#[test]
fn data_moves_before_the_start_and_projects_are_found_after_it() {
    Home::new().run("moved", &[]);
}

/// The same where the path of the old folder is longer than that of a
/// socket may be, as it is on macOS (HDS-254).
#[test]
fn data_moves_out_of_a_folder_with_a_long_path() {
    let home = Home::below("a home folder with a rather long name/and another one below it");
    let socket = hds_service::RuntimeDir::new(&home.old()).socket();
    assert!(socket.as_os_str().len() > 108, "{}", socket.display());
    home.run("moved", &[]);
}

#[test]
fn the_old_folder_is_used_when_the_person_does_not_move_it() {
    Home::new().run("not_now", &[]);
}

#[test]
fn a_move_can_be_cancelled_and_started_again() {
    Home::new().run("cancelled", &[]);
}

#[test]
fn a_cancel_is_kept_while_the_data_is_looked_at_again() {
    Home::new().run("cancelled_while_looking", &[]);
}

#[test]
fn data_can_still_move_after_a_start_that_failed() {
    Home::new().run("failed_start", &[]);
}

#[test]
fn nothing_moves_with_a_given_data_folder() {
    let home = Home::new();
    let given = home.path().join("given");
    home.run("override_folder", &[("HDS_DATA_DIR", &given)]);
}

#[test]
fn a_data_folder_out_of_reach_is_named() {
    Home::new().run("out_of_reach", &[]);
}
