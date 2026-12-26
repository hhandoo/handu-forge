//! Changes of an environment's packages: planned, checked, locked, and
//! repaired after an interruption. The packages are small wheels made here.
//!
//! Runs with `HDS_TEST_PYTHON`, a Python with ipykernel; without it every
//! test says that it was skipped.
#![cfg(unix)]

use std::collections::BTreeMap;
use std::fs;
use std::io::{BufRead, BufReader};
use std::os::unix::fs::symlink;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::Duration;

use hds_kernel::env::EnvStore;
use hds_kernel::{
    CancelToken, EnvState, Kernel, KernelError, KernelSpec, OpCtx, Package, Phase, Plan, Progress,
    Protected, Rebuild, Request, Source,
};

struct Place {
    dir: tempfile::TempDir,
    python: PathBuf,
    store: EnvStore,
}

fn place() -> Option<Place> {
    let Some(python) = std::env::var_os("HDS_TEST_PYTHON").filter(|p| !p.is_empty()) else {
        eprintln!("skipped: set HDS_TEST_PYTHON to a Python with ipykernel");
        return None;
    };
    let dir = tempfile::tempdir().expect("tempdir");
    fs::create_dir_all(dir.path().join("wheels")).expect("wheels");
    let store = EnvStore::new(dir.path().join("envs"), Protected::default())
        .with_stage(dir.path().join("stage"));
    Some(Place {
        store,
        python: python.into(),
        dir,
    })
}

/// Makes `<name>-<version>-py3-none-any.whl` with `count` modules.
const WHEEL: &str = r#"
import base64, hashlib, sys, zipfile
folder, name, version, count, *needs = sys.argv[1:]
module = name.replace("-", "_")
info = f"{module}-{version}.dist-info/"
files = {f"{module}/__init__.py": f"VERSION = {version!r}\n"}
for i in range(int(count)):
    files[f"{module}/m{i}.py"] = f"X = {i}\n" * 200
if name == "broken":
    # Cannot be written: the folder's name is taken by a file.
    files[f"{module}/__init__.py/x.py"] = ""
files[info + "METADATA"] = f"Metadata-Version: 2.1\nName: {name}\nVersion: {version}\n" + "".join(
    f"Requires-Dist: {n}\n" for n in needs)
files[info + "entry_points.txt"] = f"[console_scripts]\n{name} = {module}:main\n"
files[info + "WHEEL"] = "Wheel-Version: 1.0\nGenerator: t\nRoot-Is-Purelib: true\nTag: py3-none-any\n"
# As badly made wheels do: pip installs them all the same.
record = f"{module}/gone.py,sha256=AAAA,1\n" if name == "sloppy" else ""
path = f"{folder}/{module}-{version}-py3-none-any.whl"
with zipfile.ZipFile(path, "w") as z:
    for file, text in files.items():
        z.writestr(file, text)
        digest = base64.urlsafe_b64encode(hashlib.sha256(text.encode()).digest())
        record += f"{file},sha256={digest.rstrip(b'=').decode()},{len(text)}\n"
    z.writestr(info + "RECORD", record + info + "RECORD,,\n")
print(path)
"#;

impl Place {
    fn wheels(&self) -> PathBuf {
        self.dir.path().join("wheels")
    }

    fn wheel_with(&self, name: &str, version: &str, count: usize, needs: &[&str]) -> PathBuf {
        let out = Command::new(&self.python)
            .args(["-I", "-c", WHEEL])
            .arg(self.wheels())
            .args([name, version, &count.to_string()])
            .args(needs)
            .output()
            .expect("python");
        assert!(out.status.success());
        PathBuf::from(String::from_utf8_lossy(&out.stdout).trim())
    }

    fn wheel(&self, name: &str, version: &str, needs: &[&str]) -> PathBuf {
        self.wheel_with(name, version, 0, needs)
    }

    fn source(&self) -> Source {
        Source::Offline {
            find_links: vec![self.wheels()],
        }
    }

    fn plan(&self, env: &str, request: &Request) -> Result<Plan, KernelError> {
        self.store
            .plan(env, request, &self.source(), &mut OpCtx::default())
    }

    fn change(&self, env: &str, request: &Request) {
        let plan = self.plan(env, request).expect("plan");
        self.store
            .apply(&plan, &mut OpCtx::default())
            .expect("apply");
    }

    fn site(&self, env: &str) -> PathBuf {
        let lib = self.dir.path().join("envs").join(env).join("lib");
        let mut versions = fs::read_dir(lib).expect("lib").flatten();
        versions
            .next()
            .expect("python3")
            .path()
            .join("site-packages")
    }

    fn own(&self, env: &str) -> BTreeMap<String, String> {
        let packages = self.store.packages(env).expect("packages");
        let own = packages.into_iter().filter(|p| p.local && p.name != "pip");
        own.map(|p| (p.name, p.version)).collect()
    }

    fn state(&self, env: &str) -> EnvState {
        let list = self.store.list().expect("list");
        list.iter().find(|e| e.name == env).expect("listed").state
    }

    fn rebuild(&self, same_versions: bool) -> Rebuild {
        Rebuild {
            base: self.python.clone(),
            same_versions,
            ..Default::default()
        }
    }
}

fn install(requirements: &[&str]) -> Request {
    Request::Install {
        requirements: requirements.iter().map(|r| r.to_string()).collect(),
        wheels: vec![],
        upgrade: false,
    }
}

fn uninstall(packages: &[&str]) -> Request {
    Request::Uninstall {
        packages: packages.iter().map(|r| r.to_string()).collect(),
    }
}

fn names(items: &[hds_kernel::PlanItem]) -> Vec<String> {
    let v = |v: &Option<String>| v.clone().unwrap_or("-".into());
    items
        .iter()
        .map(|i| format!("{} {} {}", i.name, v(&i.from), v(&i.to)))
        .collect()
}

fn versions(list: &[(&str, &str)]) -> BTreeMap<String, String> {
    list.iter()
        .map(|(n, v)| (n.to_string(), v.to_string()))
        .collect()
}

/// A folder pip can build, whose build backend writes `marker` when pip
/// asks it anything.
fn source_folder(at: &std::path::Path, marker: &std::path::Path) {
    fs::create_dir_all(at).expect("folder");
    let project =
        "[build-system]\nrequires = []\nbuild-backend = \"backend\"\nbackend-path = [\".\"]\n";
    fs::write(at.join("pyproject.toml"), project).expect("project");
    let backend = format!(
        "open({marker:?}, 'w').write('ran')\n\
         def get_requires_for_build_wheel(config_settings=None):\n    return []\n\
         def build_wheel(d, config_settings=None, metadata_directory=None):\n    raise SystemExit('stop')\n"
    );
    fs::write(at.join("backend.py"), backend).expect("backend");
}

#[test]
fn a_plan_follows_no_address_in_a_wheel() {
    let Some(p) = place() else { return };
    p.store.create("etl", &p.python, true).expect("create");
    let marker = p.dir.path().join("ran");
    let folder = p.dir.path().join("evil");
    source_folder(&folder, &marker);
    let git = |args: &[&str]| {
        let mut c = Command::new("git");
        c.arg("-C")
            .arg(&folder)
            .args(["-c", "user.name=t", "-c", "user.email=t@t"]);
        assert!(c.args(args).output().expect("git").status.success());
    };
    git(&["init", "-q"]);
    git(&["add", "."]);
    git(&["commit", "-q", "-m", "x"]);

    for scheme in ["file", "git+file"] {
        let need = format!("evil @ {scheme}://{}", folder.display());
        let bad = p.wheel("bad", "1.0", &[&need]);
        // Chosen itself.
        let chosen = Request::Install {
            requirements: vec![],
            wheels: vec![bad],
            upgrade: false,
        };
        let e = p.plan("etl", &chosen).expect_err("address");
        assert!(!marker.exists(), "{scheme}: a plan ran foreign code");
        let e = e.to_string();
        assert!(
            e.contains("bad-1.0-py3-none-any.whl") && e.contains("evil"),
            "{e}"
        );
        // Needed by another one from the same folder.
        p.wheel("aa", "1.0", &["bad"]);
        let e = p.plan("etl", &install(&["aa"])).expect_err("address");
        assert!(!marker.exists(), "{scheme}: a plan ran foreign code");
        assert!(
            e.to_string()
                .contains("bad-1.0-py3-none-any.whl was not used"),
            "{e}"
        );
    }
    // Others in the folder can still be installed, and the plan says so.
    p.wheel("good", "1.0", &[]);
    let plan = p.plan("etl", &install(&["good"])).expect("plan");
    assert_eq!(names(&plan.add), ["good - 1.0"]);
    assert_eq!(plan.warnings.len(), 1, "{:?}", plan.warnings);
}

/// Gives the entry `METADATA` of the wheel another name.
const RENAME: &str = r#"
import os, sys, zipfile
path, name = sys.argv[1:]
with zipfile.ZipFile(path) as z:
    files = [(i.filename, z.read(i)) for i in z.infolist()]
with zipfile.ZipFile(path, "w") as z:
    for file, data in files:
        z.writestr(zipfile.ZipInfo(file.replace(".dist-info/METADATA", ".dist-info/" + name)), data)
"#;

#[test]
fn a_plan_reads_every_description_pip_would() {
    let Some(p) = place() else { return };
    p.store.create("etl", &p.python, true).expect("create");
    let marker = p.dir.path().join("ran");
    let folder = p.dir.path().join("evil");
    source_folder(&folder, &marker);
    // pip takes PKG-INFO when there is no METADATA, and does not mind how
    // the path is written.
    for name in ["PKG-INFO", "./METADATA", "/METADATA", "METADATA/."] {
        let bad = p.wheel(
            "bad",
            "1.0",
            &[&format!("evil @ file://{}", folder.display())],
        );
        let out = Command::new(&p.python)
            .args(["-I", "-c", RENAME])
            .arg(&bad)
            .arg(name)
            .output()
            .expect("python");
        assert!(out.status.success());
        let chosen = Request::Install {
            requirements: vec![],
            wheels: vec![bad],
            upgrade: false,
        };
        let e = p.plan("etl", &chosen).expect_err("address").to_string();
        assert!(!marker.exists(), "{name}: a plan ran foreign code");
        assert!(e.contains("evil from an address"), "{name}: {e}");
    }
}

#[test]
fn a_plan_follows_no_link_in_a_page_beside_the_wheels() {
    let Some(p) = place() else { return };
    p.store.create("etl", &p.python, true).expect("create");
    let aa = p.wheel("aa", "1.0", &[]);
    let elsewhere = p.dir.path().join("elsewhere");
    fs::create_dir_all(&elsewhere).expect("elsewhere");
    let moved = elsewhere.join(aa.file_name().expect("name"));
    fs::rename(&aa, &moved).expect("move");
    let page = format!("<a href=\"file://{}\">aa</a>", moved.display());
    fs::write(p.wheels().join("page.html"), page).expect("page");
    assert!(p.plan("etl", &install(&["aa"])).is_err());
    // A folder with unusual letters in its name works.
    let odd = p.dir.path().join("a #50% & \"b\" é");
    fs::rename(&elsewhere, &odd).expect("rename");
    let source = Source::Offline {
        find_links: vec![odd],
    };
    let plan = p
        .store
        .plan("etl", &install(&["aa"]), &source, &mut OpCtx::default())
        .expect("plan");
    p.store.apply(&plan, &mut OpCtx::default()).expect("apply");
    assert_eq!(p.own("etl"), versions(&[("aa", "1.0")]));
}

#[test]
fn plan_then_apply() {
    let Some(p) = place() else { return };
    p.wheel("aa", "1.0", &["bb>=1"]);
    p.wheel("bb", "1.0", &[]);
    p.store.create("etl", &p.python, true).expect("create");

    let plan = p.plan("etl", &install(&["aa==1.0"])).expect("plan");
    assert_eq!(names(&plan.add), ["aa - 1.0", "bb - 1.0"]);
    assert_eq!(
        (plan.add[0].requested, plan.add[1].requested),
        (true, false)
    );
    assert!(plan.add[0].size.is_some_and(|s| s > 0));
    assert!(plan.change.is_empty() && plan.remove.is_empty() && plan.warnings.is_empty());
    assert!(p.own("etl").is_empty(), "a plan changes nothing");

    let mut phases = Vec::new();
    let mut ctx = OpCtx::new(CancelToken::new(), |x| {
        if let Progress::Phase(x) = x {
            phases.push(x);
        }
    });
    let done = p.store.apply(&plan, &mut ctx).expect("apply");
    drop(ctx);
    assert_eq!(
        phases,
        [Phase::Downloading, Phase::Installing, Phase::Checking]
    );
    assert!(done.problems.is_empty(), "{:?}", done.problems);
    let find = |list: &[Package], n: &str| list.iter().find(|p| p.name == n).cloned();
    assert_eq!(
        find(&done.packages, "bb").expect("bb").required_by,
        ["aa"],
        "who needs it"
    );
    assert_eq!(p.own("etl"), versions(&[("aa", "1.0"), ("bb", "1.0")]));
    let record = |p: &Place| p.store.list().expect("list")[0].record.clone();
    assert_eq!(record(&p).requested, ["aa==1.0"]);
    assert_eq!(record(&p).change, None);

    // Nothing to do is a plan too, and an upgrade says what it breaks.
    assert!(
        p.plan("etl", &install(&["aa"]))
            .expect("there already")
            .is_empty()
    );
    let newer = p.wheel("bb", "0.5", &[]);
    let request = Request::Install {
        requirements: vec![],
        wheels: vec![newer],
        upgrade: false,
    };
    let plan = p.plan("etl", &request).expect("plan");
    assert_eq!(names(&plan.change), ["bb 1.0 0.5"]);
    assert_eq!(plan.warnings, ["aa needs bb>=1, and would find 0.5"]);
    let done = p
        .store
        .apply(&plan, &mut OpCtx::default())
        .expect("the person's choice");
    assert_eq!(done.problems.len(), 1, "{:?}", done.problems);
    assert_eq!(record(&p).requested, ["aa==1.0", "bb==0.5"]);

    // A package of the base: the environment gets its own.
    p.wheel("pygments", "99.0", &[]);
    let request = Request::Install {
        requirements: vec!["pygments".into()],
        wheels: vec![],
        upgrade: true,
    };
    let plan = p.plan("etl", &request).expect("plan");
    assert!(plan.add[0].hides_base && plan.add[0].from.is_some());
    let bases = plan.add[0].from.clone().expect("version");
    p.store.apply(&plan, &mut OpCtx::default()).expect("apply");
    assert_eq!(p.own("etl")["pygments"], "99.0");
    p.change("etl", &uninstall(&["pygments"]));
    let seen = p.store.packages("etl").expect("packages");
    let seen = seen
        .iter()
        .find(|x| x.name.eq_ignore_ascii_case("pygments"));
    assert_eq!(
        seen.map(|x| (x.version.clone(), x.local)),
        Some((bases, false))
    );

    // Removing.
    let plan = p.plan("etl", &uninstall(&["BB"])).expect("plan");
    assert_eq!(names(&plan.remove), ["bb 0.5 -"]);
    p.change("etl", &uninstall(&["bb", "aa"]));
    assert!(p.own("etl").is_empty());
    assert!(record(&p).requested.is_empty());
    for (name, why) in [
        ("pip", "cannot be removed"),
        ("ipykernel", "comes from the Python"),
        ("nothing-there", "was not found"),
        ("-r", "is not a package name"),
    ] {
        let e = p.plan("etl", &uninstall(&[name])).expect_err(name);
        assert!(e.to_string().contains(why), "{name}: {e}");
    }
    assert_eq!(
        fs::read_dir(p.dir.path().join("stage"))
            .expect("stage")
            .count(),
        0,
        "nothing of the operations is left"
    );
}

/// The folder of an operation that was killed goes with the next operation,
/// but not while anyone may still need it.
#[test]
fn what_a_killed_operation_left_is_removed() {
    let Some(p) = place() else { return };
    p.store.create("etl", &p.python, true).expect("create");
    let stage = p.dir.path().join("stage");
    let left = stage.join("hds-pip-killed");
    fs::create_dir_all(left.join("wheels")).expect("left");
    fs::write(left.join("wheels/aa.whl"), "x").expect("wheel");
    let other = p.dir.path().join("other");
    fs::create_dir(&other).expect("other");
    fs::write(other.join("mine"), "x").expect("mine");
    symlink(&other, stage.join("hds-pip-link")).expect("link");
    fs::write(stage.join("notes"), "x").expect("notes");
    let open = |path: PathBuf| {
        let mut options = fs::OpenOptions::new();
        let options = options.read(true).write(true).create(true).truncate(false);
        options.open(path).expect("open")
    };

    // Another process works in the folder.
    let held = open(p.dir.path().join("stage.lock"));
    held.lock_shared().expect("lock");
    p.store.export_requirements("etl").expect("export");
    assert!(left.exists());
    drop(held);
    // The app was killed, and its pip goes on: it holds the environment.
    let pip = open(p.dir.path().join("envs/.locks/busy.lock"));
    pip.lock().expect("lock");
    p.store.export_requirements("etl").expect("export");
    assert!(left.exists());
    drop(pip);

    p.store.export_requirements("etl").expect("export");
    assert!(!left.exists());
    assert!(stage.join("notes").is_file() && other.join("mine").is_file());
}

#[test]
fn a_plan_is_refused_when_something_has_changed() {
    let Some(p) = place() else { return };
    let wheel = p.wheel("aa", "1.0", &[]);
    p.wheel("bb", "1.0", &[]);
    p.store.create("etl", &p.python, false).expect("create");

    // Another file under the same name.
    let plan = p.plan("etl", &install(&["aa"])).expect("plan");
    let good = fs::read(&wheel).expect("read");
    p.wheel("aa", "1.0", &["bb"]);
    let e = p
        .store
        .apply(&plan, &mut OpCtx::default())
        .expect_err("another file");
    assert!(matches!(&e, KernelError::Stale(m) if m.contains("Nothing was installed")));
    assert!(p.own("etl").is_empty());
    assert_eq!(p.state("etl"), EnvState::NoKernel);

    // Another state of the environment.
    fs::write(&wheel, good).expect("write");
    p.change("etl", &install(&["bb"]));
    let e = p
        .store
        .apply(&plan, &mut OpCtx::default())
        .expect_err("another state");
    assert!(matches!(e, KernelError::Stale(_)), "{e:?}");
    assert_eq!(p.own("etl"), versions(&[("bb", "1.0")]));
}

#[test]
fn cancel_leaves_the_environment_unchanged() {
    let Some(p) = place() else { return };
    p.wheel("aa", "1.0", &[]);
    p.store.create("etl", &p.python, false).expect("create");
    let cancelling = |at: Phase| {
        let cancel = CancelToken::new();
        let token = cancel.clone();
        OpCtx::new(cancel, move |x| {
            if x == Progress::Phase(at) {
                token.cancel();
            }
        })
    };
    let e = p
        .store
        .plan(
            "etl",
            &install(&["aa"]),
            &p.source(),
            &mut cancelling(Phase::Resolving),
        )
        .expect_err("cancelled");
    assert!(matches!(e, KernelError::Cancelled), "{e:?}");
    let plan = p.plan("etl", &install(&["aa"])).expect("plan");
    let e = p
        .store
        .apply(&plan, &mut cancelling(Phase::Downloading))
        .expect_err("cancelled");
    assert!(matches!(e, KernelError::Cancelled), "{e:?}");
    assert!(p.own("etl").is_empty());
    // Too late: the change is made to its end.
    p.store
        .apply(&plan, &mut cancelling(Phase::Installing))
        .expect("finished");
    assert_eq!(p.own("etl"), versions(&[("aa", "1.0")]));

    // Making an environment can be cancelled too, and leaves nothing.
    let new = hds_kernel::NewEnv {
        name: "other".into(),
        base: p.python.clone(),
        ..Default::default()
    };
    let e = p
        .store
        .create_with(&new, &mut cancelling(Phase::Creating))
        .expect_err("cancelled");
    assert!(matches!(e, KernelError::Cancelled), "{e:?}");
    assert!(!p.dir.path().join("envs/other").exists());
}

/// pip leaves what it had written of a new package when it fails. The
/// environment is not as it was, and says so.
#[test]
fn a_failed_installation_that_left_files_is_reported_and_repaired() {
    let Some(p) = place() else { return };
    p.wheel("broken", "1.0", &[]);
    p.store.create("etl", &p.python, true).expect("create");
    let plan = p.plan("etl", &install(&["broken"])).expect("plan");
    let e = p
        .store
        .apply(&plan, &mut OpCtx::default())
        .expect_err("cannot be written");
    assert!(e.to_string().contains("repair the environment"), "{e}");
    assert_eq!(p.state("etl"), EnvState::Interrupted);
    p.change("etl", &Request::Repair);
    assert_eq!(p.state("etl"), EnvState::Ready);
    assert!(!p.site("etl").join("broken").exists());
}

/// Some wheels list files they do not have. pip does not mind, and neither
/// is the environment broken.
#[test]
fn a_badly_made_wheel_can_be_installed() {
    let Some(p) = place() else { return };
    p.wheel("sloppy", "1.0", &[]);
    p.store.create("etl", &p.python, true).expect("create");
    p.change("etl", &install(&["sloppy"]));
    assert_eq!(p.state("etl"), EnvState::Ready);
}

/// A repair deletes what its plan named, and nothing when it cannot know
/// what was there before.
#[test]
fn a_repair_deletes_only_what_it_said() {
    let Some(p) = place() else { return };
    p.wheel("aa", "1.0", &[]);
    p.store.create("etl", &p.python, true).expect("create");
    p.change("etl", &install(&["aa"]));
    let (env, site) = (p.dir.path().join("envs/etl"), p.site("etl"));
    let list = |d: &PathBuf| -> Vec<String> {
        let names = fs::read_dir(d).expect("dir").flatten();
        names
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect()
    };
    let packages = p.store.packages("etl").expect("packages");
    let local = packages.iter().filter(|x| x.local);
    let whole = serde_json::json!({
        "op": "uninstall", "started_at": "2026-12-26T00:00:00Z", "touched": ["aa"],
        "before": local.map(|x| format!("{}=={}", x.name, x.version)).collect::<Vec<_>>(),
        "folders": {"aa": ["aa", "aa-1.0.dist-info"], "pip": ["pip"]},
        "entries": list(&site), "programs": list(&env.join("bin")),
    });
    let interrupt = |change: &serde_json::Value| {
        let file = env.join("hds-env.json");
        let text = fs::read_to_string(&file).expect("record");
        let mut record: serde_json::Value = serde_json::from_str(&text).expect("json");
        record["change"] = change.clone();
        fs::write(&file, record.to_string()).expect("write");
    };

    // As another version may write it.
    for missing in ["before", "folders", "entries", "programs"] {
        let mut change = whole.clone();
        change.as_object_mut().expect("object").remove(missing);
        interrupt(&change);
        let e = p.plan("etl", &Request::Repair).expect_err(missing);
        assert!(e.to_string().contains("recreate"), "{missing}: {e}");
    }

    // A module that is gone, and nothing else.
    interrupt(&whole);
    let module = site.join("aa/__init__.py");
    let text = fs::read(&module).expect("module");
    fs::remove_file(&module).expect("the module of aa");
    let plan = p.plan("etl", &Request::Repair).expect("plan");
    assert_eq!(names(&plan.change), ["aa 1.0 1.0"]);
    fs::write(&module, text).expect("back");

    // The program is the first thing pip takes away.
    interrupt(&whole);
    fs::remove_file(env.join("bin/aa")).expect("the program of aa");
    fs::write(site.join("left"), "").expect("left");
    let plan = p.plan("etl", &Request::Repair).expect("plan");
    assert_eq!(names(&plan.change), ["aa 1.0 1.0"]);
    // Of `aa` nothing stays either: it is installed anew.
    let named = plan.warnings[0].rsplit(": ").next().expect("names");
    assert_eq!(named, "aa, aa-1.0.dist-info, left");
    fs::write(site.join("mine.py"), "").expect("a file of the person");
    let e = p
        .store
        .apply(&plan, &mut OpCtx::default())
        .expect_err("it was not named");
    assert!(matches!(e, KernelError::Stale(_)), "{e:?}");
    assert!(site.join("mine.py").is_file() && site.join("left").is_file());
    fs::remove_file(site.join("mine.py")).expect("rm");
    p.store.apply(&plan, &mut OpCtx::default()).expect("repair");
    assert_eq!(p.state("etl"), EnvState::Ready);
    assert!(env.join("bin/aa").is_file() && !site.join("left").exists());
}

const CHILD: &str = "HDS_TEST_CHILD_ENVS";

/// Not a test of its own: the process that the next test ends. It does
/// nothing unless that test started it.
#[test]
fn child_that_installs() {
    let Some(dir) = std::env::var_os(CHILD).map(PathBuf::from) else {
        return;
    };
    let store = EnvStore::new(dir.join("envs"), Protected::default());
    let source = Source::Offline {
        find_links: vec![dir.join("wheels")],
    };
    let mut ctx = OpCtx::default();
    let request = install(&["aa==2.0", "big"]);
    let plan = store
        .plan("etl", &request, &source, &mut ctx)
        .expect("plan");
    store.apply(&plan, &mut ctx).expect("apply");
}

/// The app is ended in the middle of an installation. pip still works and
/// keeps the lock; then pip is ended as well. The environment says so, and
/// goes back to what it was.
#[cfg(target_os = "linux")]
#[test]
fn an_interrupted_change_is_reported_and_repaired() {
    let Some(p) = place() else { return };
    p.wheel("aa", "1.0", &[]);
    p.wheel("aa", "2.0", &[]);
    p.wheel("cc", "1.0", &[]);
    p.wheel_with("big", "1.0", 6000, &[]);
    p.store.create("etl", &p.python, true).expect("create");
    p.change("etl", &install(&["aa==1.0", "cc"]));
    let before = p.store.packages("etl").expect("packages");

    let mut child = Command::new(std::env::current_exe().expect("exe"))
        .args(["--exact", "child_that_installs"])
        .env(CHILD, p.dir.path())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("child");
    let env = p.dir.path().join("envs/etl");
    let site = fs::read_dir(env.join("lib"))
        .expect("lib")
        .flatten()
        .next()
        .expect("python3")
        .path()
        .join("site-packages");
    let started = std::time::Instant::now();
    while !site.join("big").is_dir() {
        assert!(started.elapsed() < Duration::from_secs(120), "never began");
        assert!(child.try_wait().expect("wait").is_none(), "ended too soon");
        std::thread::sleep(Duration::from_millis(2));
    }
    child.kill().expect("kill");
    child.wait().expect("wait");

    // pip is on its own now, and nobody else may change its environment.
    let e = p.store.retire("etl").expect_err("pip still works");
    assert!(e.to_string().contains("is being changed"), "{e}");
    assert_eq!(p.state("etl"), EnvState::Changing);
    let python = env.join("bin/python3").display().to_string();
    let mut ended = 0;
    for entry in fs::read_dir("/proc").expect("proc").flatten() {
        let line = fs::read(entry.path().join("cmdline")).unwrap_or_default();
        if line.split(|b| *b == 0).next() == Some(python.as_bytes()) {
            let pid = entry.file_name();
            let status = Command::new("kill").arg("-KILL").arg(&pid).status();
            assert!(status.expect("kill").success());
            ended += 1;
        }
    }
    assert!(ended > 0, "pip had ended already");
    let started = std::time::Instant::now();
    while p.state("etl") == EnvState::Changing {
        assert!(started.elapsed() < Duration::from_secs(10));
        std::thread::sleep(Duration::from_millis(10));
    }

    assert_eq!(p.state("etl"), EnvState::Interrupted);
    assert!(site.join("big").is_dir(), "half of it is there");
    let e = p.plan("etl", &install(&["cc"])).expect_err("not now");
    assert!(e.to_string().contains("did not finish"), "{e}");

    let plan = p.plan("etl", &Request::Repair).expect("plan");
    assert!(
        plan.warnings.iter().any(|w| w.contains("big")),
        "{:?}",
        plan.warnings
    );
    assert!(
        plan.add.iter().chain(&plan.change).all(|i| i.name != "cc"),
        "what was not touched needs no wheel: {plan:?}"
    );
    p.store.apply(&plan, &mut OpCtx::default()).expect("repair");
    assert_eq!(p.store.packages("etl").expect("packages"), before);
    assert_eq!(p.state("etl"), EnvState::Ready);
    assert!(!site.join("big").exists());
    let odd: Vec<_> = fs::read_dir(&site)
        .expect("site")
        .flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|n| n.starts_with('~') || n.contains("2.0"))
        .collect();
    assert!(odd.is_empty(), "{odd:?}");
    let out = Command::new(env.join("bin/python3"))
        .args(["-I", "-c", "import aa, cc; print(aa.VERSION, cc.VERSION)"])
        .output()
        .expect("run");
    assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), "1.0 1.0");
    // And it can be changed again.
    p.change("etl", &install(&["aa==2.0"]));
}

/// Another process, such as `hds-runtime` with a scheduled notebook, uses
/// the environment.
#[test]
fn locks_across_processes() {
    let Some(p) = place() else { return };
    p.wheel("aa", "1.0", &[]);
    p.store.create("etl", &p.python, false).expect("create");
    let plan = p.plan("etl", &install(&["aa"])).expect("plan");
    let mut other = Command::new(&p.python)
        .args([
            "-I",
            "-c",
            "import fcntl, sys\nf = open(sys.argv[1], 'r+')\nfcntl.flock(f, fcntl.LOCK_SH)\n\
             print('held', flush=True)\nsys.stdin.read()",
        ])
        .arg(p.dir.path().join("envs/.locks/etl.lock"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("python");
    let mut line = String::new();
    BufReader::new(other.stdout.take().expect("stdout"))
        .read_line(&mut line)
        .expect("line");
    assert_eq!(line.trim(), "held");
    for e in [
        p.store
            .apply(&plan, &mut OpCtx::default())
            .map(|_| ())
            .expect_err("install"),
        p.store.retire("etl").map(|_| ()).expect_err("remove"),
        p.store
            .recreate("etl", &p.rebuild(false), &p.source(), &mut OpCtx::default())
            .map(|_| ())
            .expect_err("recreate"),
    ] {
        assert!(
            matches!(&e, KernelError::Busy(m) if m.contains("in use by a running kernel")),
            "{e:?}"
        );
    }
    // Looking, and writing a note, do no harm.
    assert!(p.store.list().expect("list")[0].in_use);
    p.store.packages("etl").expect("packages");
    p.store.set_note("etl", " nightly ").expect("note");
    drop(other.stdin.take());
    other.wait().expect("wait");
    let info = &p.store.list().expect("list")[0];
    assert!(!info.in_use);
    assert_eq!(info.record.note, "nightly");
    p.store
        .apply(&plan, &mut OpCtx::default())
        .expect("free again");
}

/// A kernel holds its environment until it has ended, whoever started it.
#[test]
fn a_running_kernel_keeps_its_environment() {
    let Some(p) = place() else { return };
    p.store.create("etl", &p.python, true).expect("create");
    let spec = || KernelSpec {
        python: p.store.interpreter("etl").expect("interpreter"),
        cwd: p.dir.path().to_path_buf(),
        runtime_dir: p.dir.path().join("runtime"),
        env: vec![],
        pythonpath: vec![],
        startup_timeout: Duration::from_secs(60),
        limits: Default::default(),
        protected_base: false,
        runtime: None,
    };
    let first = Kernel::start(spec()).expect("start");
    let second = Kernel::start(spec()).expect("two may share it");
    first.shutdown(Duration::from_secs(10));
    let e = p.store.retire("etl").expect_err("in use");
    assert!(matches!(e, KernelError::Busy(_)), "{e:?}");
    second.shutdown(Duration::from_secs(10));
    let moved = p.store.retire("etl").expect("retire");
    assert!(moved.is_dir());
}

#[test]
fn recreate_brings_the_old_one_back_on_failure() {
    let Some(p) = place() else { return };
    let aa = p.wheel("aa", "1.0", &["bb"]);
    p.wheel("bb", "1.0", &[]);
    p.store.create("etl", &p.python, false).expect("create");
    p.change("etl", &install(&["aa"]));
    p.store.set_note("etl", "mine").expect("note");
    let mark = p.dir.path().join("envs/etl/mark");
    fs::write(&mark, "old").expect("mark");
    let recreate = |how: &Rebuild, ctx: &mut OpCtx| p.store.recreate("etl", how, &p.source(), ctx);

    // The packages are not to be had: the old one was never moved.
    fs::rename(&aa, p.dir.path().join("aside")).expect("away");
    let e = recreate(&p.rebuild(false), &mut OpCtx::default()).expect_err("no wheel");
    assert!(matches!(e, KernelError::Python(_)), "{e:?}");
    assert!(p.store.deleted().expect("deleted").is_empty());
    fs::rename(p.dir.path().join("aside"), &aa).expect("back");

    // Stopped after it was moved away: at the second environment made.
    let cancel = CancelToken::new();
    let (token, mut made) = (cancel.clone(), 0);
    let mut ctx = OpCtx::new(cancel, move |x| {
        if x == Progress::Phase(Phase::Creating) {
            made += 1;
            if made == 2 {
                token.cancel();
            }
        }
    });
    let e = recreate(&p.rebuild(false), &mut ctx).expect_err("stopped");
    assert!(matches!(e, KernelError::Cancelled), "{e:?}");
    assert!(mark.is_file(), "the old one is at its place");
    assert!(p.store.deleted().expect("deleted").is_empty());
    assert_eq!(p.own("etl"), versions(&[("aa", "1.0"), ("bb", "1.0")]));

    // Now it works. What was asked for is there again, in its newest form.
    p.wheel("bb", "2.0", &[]);
    let done = recreate(&p.rebuild(false), &mut OpCtx::default()).expect("recreate");
    assert!(!mark.exists());
    assert_eq!(p.own("etl"), versions(&[("aa", "1.0"), ("bb", "2.0")]));
    assert_eq!(done.env.record.requested, ["aa"]);
    assert_eq!(done.env.record.note, "mine");
    assert!(done.left_out.is_empty());

    // The old one comes back under its name, once that is free.
    let id = done.replaced.expect("the old one");
    let e = p.store.restore(&id).expect_err("taken");
    assert!(matches!(e, KernelError::Exists(_)), "{e:?}");
    p.store.retire("etl").expect("retire");
    p.store.restore(&id).expect("restore");
    assert!(mark.is_file());
    assert_eq!(p.own("etl"), versions(&[("aa", "1.0"), ("bb", "1.0")]));

    // Every version as it is, there and in a second one.
    let done = recreate(&p.rebuild(true), &mut OpCtx::default()).expect("recreate");
    assert_eq!(done.env.record.requested, ["aa"]);
    p.store
        .duplicate("etl", "copy", &p.source(), &mut OpCtx::default())
        .expect("duplicate");
    for env in ["etl", "copy"] {
        assert_eq!(p.own(env), versions(&[("aa", "1.0"), ("bb", "1.0")]));
    }
}

#[test]
fn erasing_needs_the_name_and_follows_no_link() {
    let Some(p) = place() else { return };
    p.store.create("etl", &p.python, false).expect("create");
    let outside = p.dir.path().join("outside");
    fs::create_dir_all(&outside).expect("dir");
    fs::write(outside.join("keep"), "x").expect("file");
    symlink(&outside, p.dir.path().join("envs/etl/data")).expect("link");
    symlink(&outside, p.dir.path().join("envs/linked")).expect("link");
    p.store.retire("etl").expect("retire");
    p.store.retire("linked").expect("retire");
    let deleted = p.store.deleted().expect("deleted");
    assert_eq!(deleted.len(), 2);
    for d in &deleted {
        for wrong in ["", "ETL", &d.id] {
            let e = p.store.erase(&d.id, wrong).expect_err("the name");
            assert!(matches!(e, KernelError::Invalid(_)), "{e:?}");
        }
        let freed = p.store.erase(&d.id, &d.name).expect("erase");
        assert_eq!(freed, d.bytes);
        assert_eq!(freed > 100_000, d.name == "etl", "{d:?}");
    }
    assert!(outside.join("keep").is_file());
    assert!(p.store.deleted().expect("deleted").is_empty());
    for bad in ["../outside", ".", "etl", "outside-20260101-000000"] {
        let e = p.store.erase(bad, "outside").expect_err(bad);
        assert!(matches!(e, KernelError::NotFound(_)), "{bad}: {e:?}");
    }
}

/// The states a list tells apart, and that looking writes nothing.
#[test]
fn environments_say_what_is_wrong_with_them() {
    let Some(p) = place() else { return };
    let envs = p.dir.path().join("envs");
    let real = fs::canonicalize(&p.python).expect("python");
    p.store.create("etl", &p.python, true).expect("create");
    p.store.create("plain", &p.python, false).expect("create");
    assert_eq!(p.state("etl"), EnvState::Ready);
    assert_eq!(p.state("plain"), EnvState::NoKernel);

    // As 0.2 made them.
    fs::remove_file(envs.join("etl/hds-env.json")).expect("rm");
    assert_eq!(p.state("etl"), EnvState::Ready);
    assert!(!envs.join("etl/hds-env.json").exists());
    let config = fs::read_to_string(envs.join("etl/pyvenv.cfg")).expect("cfg");

    // The base was updated, in its patch version and then in its minor one.
    let version = config
        .lines()
        .find_map(|l| l.strip_prefix("version = "))
        .expect("version");
    let minor = version.rsplit_once('.').expect("minor").0;
    let with = |v: &str| {
        let text = config.replace(&format!("version = {version}"), &format!("version = {v}"));
        fs::write(envs.join("etl/pyvenv.cfg"), text).expect("cfg");
    };
    with(&format!("{minor}.0"));
    assert_eq!(p.state("etl"), EnvState::BaseChanged);
    p.store.accept_base("etl").expect("accept");
    assert_eq!(p.state("etl"), EnvState::Ready);
    with("3.99.0");
    assert_eq!(p.state("etl"), EnvState::BaseMissing);
    with(version);

    // The base is gone.
    let link = envs.join("etl/bin/python3");
    fs::remove_file(&link).expect("rm");
    symlink("/nothing/python3", &link).expect("link");
    let info = &p.store.list().expect("list")[0];
    assert_eq!(info.state, EnvState::BaseMissing);
    let problem = info.problem.as_deref().expect("problem");
    assert!(problem.contains("no longer there"), "{problem}");
    // It can be made anew all the same.
    let how = Rebuild {
        base: real,
        inherit: true,
        ..Default::default()
    };
    p.store
        .recreate("etl", &how, &p.source(), &mut OpCtx::default())
        .expect("recreate");
    assert_eq!(p.state("etl"), EnvState::Ready);
}
