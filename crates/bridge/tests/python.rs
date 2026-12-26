//! Python environments through the bridge: planned changes, the list of
//! deleted ones, and the environments of a project. The packages are small
//! wheels made here. Runs when `HDS_TEST_PYTHON` names a Python with
//! ipykernel; skipped otherwise.

use std::path::{Path, PathBuf};
use std::process::Command;

use hds_bridge::api::python::{
    self as py, PythonEnvDto, PythonNewEnvDto, PythonOpEventDto, PythonPackageDto, PythonPlanDto,
    PythonPlanRequestDto,
};
use hds_bridge::api::{app, audit, projects};

/// `<name>-<version>-py3-none-any.whl` with one empty module.
const WHEEL: &str = r#"
import sys, zipfile
folder, name, version, *needs = sys.argv[1:]
info = f"{name}-{version}.dist-info/"
files = {
    f"{name}/__init__.py": "",
    info + "METADATA": f"Metadata-Version: 2.1\nName: {name}\nVersion: {version}\nSummary: The {name}\n"
        + "".join(f"Requires-Dist: {n}\n" for n in needs),
    info + "WHEEL": "Wheel-Version: 1.0\nGenerator: t\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
}
path = f"{folder}/{name}-{version}-py3-none-any.whl"
with zipfile.ZipFile(path, "w") as z:
    for file, text in files.items():
        z.writestr(file, text)
    z.writestr(info + "RECORD", "".join(f"{f},,\n" for f in files) + info + "RECORD,,\n")
print(path)
"#;

fn wheel(python: &str, folder: &Path, name: &str, version: &str, needs: &[&str]) -> PathBuf {
    let out = Command::new(python)
        .args(["-I", "-c", WHEEL])
        .arg(folder)
        .args([name, version])
        .args(needs)
        .output()
        .expect("python");
    assert!(out.status.success());
    PathBuf::from(String::from_utf8_lossy(&out.stdout).trim())
}

fn events(run: impl FnOnce(&mut dyn FnMut(PythonOpEventDto))) -> Vec<PythonOpEventDto> {
    let mut events = Vec::new();
    run(&mut |e| events.push(e));
    events
}

fn end(run: impl FnOnce(&mut dyn FnMut(PythonOpEventDto))) -> PythonOpEventDto {
    let last = events(run).pop().expect("an end");
    assert!(
        !["phase", "item", "log"].contains(&last.kind.as_str()),
        "{}",
        last.kind
    );
    last
}

fn new_env(name: &str) -> PythonNewEnvDto {
    PythonNewEnvDto {
        name: name.into(),
        base: None,
        inherit: true,
        note: String::new(),
        copy_runtime: false,
        project_name: None,
    }
}

fn create(op: i64, spec: PythonNewEnvDto) {
    let e = end(|emit| py::python_env_create_with(op, spec, emit));
    assert_eq!(e.kind, "done", "{:?}", e.text);
}

fn change(env: &str, action: &str) -> PythonPlanRequestDto {
    PythonPlanRequestDto {
        env: env.into(),
        action: action.into(),
        requirements: vec![],
        requirements_file: None,
        wheels: vec![],
        upgrade: false,
        packages: vec![],
        find_links: vec![],
    }
}

fn plan(op: i64, request: PythonPlanRequestDto) -> PythonPlanDto {
    let e = end(|emit| py::python_plan_with(op, request, emit));
    assert_eq!(e.kind, "plan", "{:?}", e.text);
    e.plan.expect("plan")
}

fn apply(op: i64, plan: &PythonPlanDto) -> PythonOpEventDto {
    end(|emit| py::python_apply_with(op, plan.id.clone(), emit))
}

fn items(p: &PythonPlanDto) -> Vec<(&str, &str, bool)> {
    p.items
        .iter()
        .map(|i| (i.action.as_str(), i.name.as_str(), i.requested))
        .collect()
}

fn env(name: &str) -> PythonEnvDto {
    let mut envs = py::python_envs().expect("envs");
    let i = envs.iter().position(|e| e.name == name).expect("listed");
    envs.remove(i)
}

fn package(env: &str, name: &str) -> Option<PythonPackageDto> {
    let list = py::python_env_packages(env.into()).expect("packages");
    list.into_iter().find(|p| p.name == name)
}

#[test]
fn environments_are_planned_changed_restored_and_described_in_projects() {
    let Some(python) = std::env::var("HDS_TEST_PYTHON")
        .ok()
        .filter(|p| !p.is_empty())
    else {
        eprintln!("skipped: set HDS_TEST_PYTHON to a Python with ipykernel");
        return;
    };
    let dir = tempfile::tempdir().expect("tmp");
    let wheels = dir.path().join("wheels");
    std::fs::create_dir(&wheels).expect("dir");
    // Looking for Pythons must not leave the test's own folders.
    std::env::set_var("HOME", dir.path());
    std::env::remove_var("HDS_PYTHON");
    app::init_engine(Some(dir.path().join("app").display().to_string())).expect("engine");

    // Without a Python nothing is made, and the reason arrives as an event.
    let e = end(|emit| py::python_env_create_with(1, new_env("etl"), emit));
    assert_eq!(e.kind, "failed");
    assert!(e.text.expect("why").contains("no Python is set up"));
    py::python_set_interpreter(Some(python.clone())).expect("python");
    let found = py::python_discover().expect("discover");
    let chosen = found.first().expect("the chosen one comes first");
    assert_eq!(chosen.origin, "chosen");
    assert!(chosen.version.is_some() && chosen.problem.is_none());

    // Cancelled before it began: nothing is made.
    py::python_op_cancel(2);
    let e = end(|emit| py::python_env_create_with(2, new_env("etl"), emit));
    assert_eq!(e.kind, "cancelled");
    assert!(py::python_envs().expect("envs").is_empty());

    let made = events(|emit| {
        let spec = PythonNewEnvDto {
            note: "for the nightly load".into(),
            ..new_env(" etl ")
        };
        py::python_env_create_with(3, spec, emit);
    });
    assert_eq!(made[0].kind, "phase");
    assert_eq!(made[0].phase.as_deref(), Some("creating"));
    let last = made.last().expect("last");
    assert_eq!(
        (last.kind.as_str(), last.name.as_deref()),
        ("done", Some("etl"))
    );
    let etl = env("etl");
    assert_eq!(etl.state, "ready");
    assert_eq!(etl.note, "for the nightly load");
    assert_eq!(etl.base_kind, "chosen");
    assert!(etl.inherit && !etl.in_use && etl.requested.is_empty());

    // Install: a plan first, with what the package needs. Then for real.
    wheel(&python, &wheels, "aa", "1.0", &["bb>=1"]);
    wheel(&python, &wheels, "bb", "1.0", &[]);
    let requirements = dir.path().join("requirements.txt");
    std::fs::write(&requirements, "# the one\naa==1.0\n").expect("write");
    let links = || vec![wheels.display().to_string()];
    let from_file = || PythonPlanRequestDto {
        requirements_file: Some(requirements.display().to_string()),
        find_links: links(),
        ..change("etl", "install")
    };
    let p = plan(4, from_file());
    assert_eq!(items(&p), [("add", "aa", true), ("add", "bb", false)]);
    assert!(p.items.iter().all(|i| i.size.is_some_and(|s| s > 0)));
    assert!(package("etl", "aa").is_none(), "a plan changes nothing");
    let late = plan(5, from_file());
    let done = apply(6, &p);
    assert_eq!(done.kind, "done", "{:?}", done.text);
    assert_eq!(apply(7, &p).kind, "failed", "a plan is used once");
    let stale = apply(8, &late);
    assert_eq!(stale.kind, "failed");
    assert!(stale.text.expect("why").contains("changed since"));
    let (aa, bb) = (package("etl", "aa"), package("etl", "bb"));
    let (aa, bb) = (aa.expect("aa"), bb.expect("bb"));
    assert!(aa.local && aa.requested && !bb.requested);
    assert_eq!(
        (aa.summary.as_str(), &bb.required_by[..]),
        ("The aa", &["aa".to_string()][..])
    );
    assert_eq!(env("etl").requested, ["aa==1.0"]);

    // A file that asks for something else than packages.
    std::fs::write(&requirements, "--index-url https://example.invalid/\naa\n").expect("write");
    assert_eq!(
        end(|emit| py::python_plan_with(9, from_file(), emit)).kind,
        "failed"
    );
    assert_eq!(
        end(|emit| py::python_plan_with(9, change("etl", "burn"), emit)).kind,
        "failed"
    );

    // Upgrade with a wheel file; removing says what else that breaks.
    let newer = wheel(&python, &wheels, "bb", "2.0", &[]);
    let p = plan(
        10,
        PythonPlanRequestDto {
            wheels: vec![newer.display().to_string()],
            ..change("etl", "install")
        },
    );
    assert_eq!(items(&p), [("change", "bb", true)]);
    assert_eq!(
        (p.items[0].from.as_deref(), p.items[0].to.as_deref()),
        (Some("1.0"), Some("2.0"))
    );
    assert_eq!(apply(11, &p).kind, "done");
    let p = plan(
        12,
        PythonPlanRequestDto {
            packages: vec!["bb".into()],
            ..change("etl", "uninstall")
        },
    );
    assert_eq!(items(&p).len(), 1);
    assert!(
        p.warnings.iter().any(|w| w.contains("aa")),
        "{:?}",
        p.warnings
    );

    // A copy, with the same packages.
    let e = end(|emit| {
        py::python_env_duplicate_with(13, "etl".into(), "copy".into(), links(), emit);
    });
    assert_eq!(
        (e.kind.as_str(), &e.notes[..]),
        ("done", &[][..]),
        "{:?}",
        e.text
    );
    assert_eq!(package("copy", "bb").expect("bb").version, "2.0");
    let how = py::Recreate {
        inherit: true,
        same_versions: true,
        find_links: links(),
        ..Default::default()
    };
    let e = end(|emit| py::python_env_recreate_with(14, "copy".into(), how, emit));
    assert_eq!(e.kind, "done", "{:?}", e.text);

    // Deleted ones can be brought back, or erased with the name typed.
    py::python_env_retire("copy".into()).expect("retire");
    let deleted = py::python_envs_deleted().expect("deleted");
    assert_eq!(deleted.len(), 2, "the one that was replaced, too");
    assert!(deleted.iter().all(|d| d.name == "copy" && d.bytes > 0));
    let id = deleted[0].id.clone();
    assert!(py::python_env_erase(id.clone(), "cop".into()).is_err());
    assert!(py::python_env_erase(id, "copy".into()).expect("erase") > 0);
    let back = py::python_env_restore(deleted[1].id.clone()).expect("restore");
    assert_eq!(back.name, "copy");
    assert!(py::python_envs_deleted().expect("deleted").is_empty());
    py::python_env_set_note("copy".into(), "a spare".into()).expect("note");
    assert_eq!(env("copy").note, "a spare");
    assert!(py::python_runtime_copies().expect("copies").is_empty());

    // A project describes the environment; on another computer the name may
    // mean another one.
    assert!(py::python_project_envs().is_err(), "no project is open");
    projects::create_project(dir.path().display().to_string(), "Lab".into()).expect("project");
    let saved = py::python_env_save_to_project("etl".into(), false).expect("save");
    assert!(saved.written && Path::new(&saved.path).is_file());
    assert!(
        !py::python_env_save_to_project("etl".into(), false)
            .expect("ask")
            .written
    );
    assert!(
        py::python_env_save_to_project("etl".into(), true)
            .expect("replace")
            .written
    );
    let one = || {
        let mut list = py::python_project_envs().expect("envs");
        assert_eq!(list.len(), 1);
        list.remove(0)
    };
    let e = one();
    assert!(
        e.exists && e.described && e.locked && e.inherit,
        "{:?}",
        e.problem
    );
    assert_eq!((e.name.as_str(), e.local.as_str()), ("etl", "etl"));
    assert_eq!(e.requirements, ["aa==1.0", "bb==2.0"]);

    assert!(py::python_env_bind("etl".into(), Some("nope".into())).is_err());
    py::python_env_bind("etl".into(), Some("copy".into())).expect("bind");
    assert_eq!(one().local, "copy");
    py::python_env_retire("copy".into()).expect("retire");
    assert!(!one().exists);
    // One made from the description is the one the project means from then
    // on, although the older choice named another.
    py::python_env_retire("etl".into()).expect("retire");
    create(
        15,
        PythonNewEnvDto {
            project_name: Some("etl".into()),
            ..new_env("etl")
        },
    );
    let e = one();
    assert_eq!((e.local.as_str(), e.exists), ("etl", true));

    // What was done is in the audit log, with names and versions only.
    let log = audit::audit_list(None, None, None, 200).expect("log");
    let said = |action: &str, detail: &str| {
        log.iter()
            .any(|e| e.category == "notebooks" && e.action == action && e.detail == detail)
    };
    assert!(said("created a Python environment", ""));
    assert!(said(
        "changed Python packages",
        "added aa 1.0, added bb 1.0"
    ));
    assert!(said("changed Python packages", "changed bb 1.0 to 2.0"));
    for action in ["recreated", "removed", "restored", "erased"] {
        assert!(
            said(&format!("{action} a Python environment"), ""),
            "{action}"
        );
    }
    let here = dir.path().display().to_string();
    assert!(log.iter().all(|e| !e.detail.contains(&here)));
    assert!(py::python_ops_stop(0), "nothing runs");
}
