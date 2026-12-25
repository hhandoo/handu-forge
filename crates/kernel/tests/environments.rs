//! The bundled Python is protected (ADR-0065): no package operation and no
//! `%pip` changes it, and damage to it is found before a kernel starts.
//!
//! The first tests use a stand-in runtime and always run (Unix). The others
//! copy the Python named by `HDS_TEST_PYTHON` and are skipped, with a note,
//! when there is none or when it is not a self-contained runtime with
//! ipykernel, as `scripts/package/bundle_python.sh` makes. The copy leaves
//! out pyarrow, pandas and numpy, which nothing here imports.
#![cfg(unix)]

use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::time::Duration;

use hds_kernel::env::EnvStore;
use hds_kernel::integrity::{self, Integrity};
use hds_kernel::target::PROTECTED_MESSAGE;
use hds_kernel::{
    ExecuteHandler, Kernel, KernelError, KernelSpec, Output, OutputCollector, Protected,
};
use sha2::{Digest, Sha256};

const LEFT_OUT: [&str; 4] = ["pyarrow", "pandas", "numpy", "numpy.libs"];

fn copy_tree(from: &Path, to: &Path) {
    fs::create_dir_all(to).expect("folder");
    for e in fs::read_dir(from).expect("read") {
        let e = e.expect("entry");
        let (src, dst) = (e.path(), to.join(e.file_name()));
        let kind = e.file_type().expect("type");
        let name = e.file_name().to_string_lossy().into_owned();
        if kind.is_symlink() {
            symlink(fs::read_link(&src).expect("link"), &dst).expect("symlink");
        } else if kind.is_dir() {
            if !LEFT_OUT.contains(&name.as_str()) {
                copy_tree(&src, &dst);
            }
        } else {
            // Times are kept, as `cp -a` does when the packages are made:
            // Python would write byte code anew for files with other ones.
            fs::copy(&src, &dst).expect("copy");
            // (Read-only files cannot be given a time; the mode follows.)
            let time = e.metadata().and_then(|m| m.modified()).expect("time");
            fs::File::open(&dst)
                .and_then(|f| f.set_modified(time))
                .expect("set time");
        }
    }
}

/// `<dir>/app/python`, a writable copy of the runtime under test.
fn runtime_copy(dir: &Path) -> Option<PathBuf> {
    let Some(py) = std::env::var_os("HDS_TEST_PYTHON").filter(|p| !p.is_empty()) else {
        eprintln!("skipped: set HDS_TEST_PYTHON to a bundled Python with ipykernel");
        return None;
    };
    let real = fs::canonicalize(&py).expect("HDS_TEST_PYTHON");
    let home = real.parent().and_then(Path::parent).expect("runtime");
    let version = real.file_name().expect("name").to_string_lossy();
    let own = home.join("lib").join(&*version).join("site-packages");
    if home == Path::new("/usr") || !own.join("ipykernel").is_dir() {
        eprintln!(
            "skipped: {} is not a self-contained runtime with ipykernel",
            home.display()
        );
        return None;
    }
    let to = dir.join("app").join("python");
    copy_tree(home, &to);
    Some(to)
}

/// Every file and link below `dir`: contents, permissions and times.
fn snapshot(dir: &Path) -> Snapshot {
    let mut out = BTreeMap::new();
    let mut open = vec![dir.to_path_buf()];
    while let Some(d) = open.pop() {
        for e in fs::read_dir(&d).expect("read") {
            let p = e.expect("entry").path();
            let m = fs::symlink_metadata(&p).expect("stat");
            let what = if m.is_symlink() {
                fs::read_link(&p).expect("link").display().to_string()
            } else if m.is_dir() {
                open.push(p.clone());
                "folder".into()
            } else {
                hex::encode(Sha256::digest(fs::read(&p).expect("file")))
            };
            let time = if m.is_dir() { 0 } else { m.mtime() };
            out.insert(p, (m.mode(), time, what));
        }
    }
    out
}

type Snapshot = BTreeMap<PathBuf, (u32, i64, String)>;

fn unchanged(before: &Snapshot, after: &Snapshot) {
    let changed: Vec<_> = before
        .iter()
        .filter(|(p, v)| after.get(*p) != Some(v))
        .map(|(p, _)| p)
        .chain(after.keys().filter(|p| !before.contains_key(*p)))
        .take(10)
        .collect();
    assert!(changed.is_empty(), "the runtime was changed: {changed:#?}");
}

/// Every way the store works on an environment's packages.
fn every_package_operation(store: &EnvStore, name: &str, dir: &Path) -> Vec<KernelError> {
    let wheel = dir.join("a-1.0-py3-none-any.whl");
    fs::write(&wheel, "").expect("wheel");
    let requirements = dir.join("requirements.txt");
    fs::write(&requirements, "pygments\n").expect("requirements");
    let links = [dir.to_path_buf()];
    vec![
        store.target(name).map(|_| ()).expect_err("target"),
        store.packages(name).map(|_| ()).expect_err("list"),
        store
            .install_offline(name, &[wheel], None, &[])
            .expect_err("install a wheel"),
        store
            .install_offline(name, &[], Some(&requirements), &links)
            .expect_err("install from a file"),
        store.uninstall(name, "pygments").expect_err("uninstall"),
        store.export_requirements(name).expect_err("export"),
    ]
}

fn write_program(path: &Path, text: &str) {
    fs::create_dir_all(path.parent().expect("parent")).expect("folder");
    fs::write(path, text).expect("write");
    fs::set_permissions(path, fs::Permissions::from_mode(0o755)).expect("chmod");
}

/// HDS-162, without a real Python: folders that look like environments but
/// lead to the bundled runtime, or are not environments of the app. The
/// runtime's stand-in interpreter leaves a mark when it runs: the checks of
/// the files refuse each of them before anything runs.
#[test]
fn package_operations_refuse_what_is_not_an_environment() {
    let dir = tempfile::tempdir().expect("tempdir");
    let ran = dir.path().join("ran");
    let runtime = dir.path().join("app/python");
    let program = format!("#!/bin/sh\necho ran >> '{}'\n", ran.display());
    write_program(&runtime.join("bin/python3"), &program);
    fs::create_dir_all(runtime.join("lib/python3.12/site-packages/pygments")).expect("lib");
    let before = snapshot(&runtime);
    let protected = Protected::new(
        Some(&dir.path().join("app/handu_forge")),
        &dir.path().join("data"),
    );
    let envs = dir.path().join("data/python-envs");
    let store = EnvStore::new(&envs, protected.clone());
    let config = format!("home = {}\n", runtime.join("bin").display());

    // A link to the runtime.
    fs::create_dir_all(&envs).expect("envs");
    symlink(&runtime, envs.join("linked")).expect("link");
    // No `pyvenv.cfg`, one that names no base, and one that is a link.
    for name in ["bare", "empty", "borrowed"] {
        fs::create_dir_all(envs.join(name).join("bin")).expect("bin");
        symlink(
            runtime.join("bin/python3"),
            envs.join(name).join("bin/python3"),
        )
        .expect("link");
    }
    fs::write(envs.join("empty/pyvenv.cfg"), "version = 3.12\n").expect("cfg");
    fs::write(dir.path().join("cfg"), &config).expect("cfg");
    symlink(dir.path().join("cfg"), envs.join("borrowed/pyvenv.cfg")).expect("link");
    // Its `lib`, or its `bin`, is the runtime's.
    for (name, part) in [("lib-link", "lib"), ("bin-link", "bin")] {
        fs::create_dir_all(envs.join(name)).expect("env");
        fs::write(envs.join(name).join("pyvenv.cfg"), &config).expect("cfg");
        symlink(runtime.join(part), envs.join(name).join(part)).expect("link");
    }
    for name in [
        "linked", "bare", "empty", "borrowed", "lib-link", "bin-link",
    ] {
        for e in every_package_operation(&store, name, dir.path()) {
            assert!(matches!(e, KernelError::Protected(_)), "{name}: {e:?}");
            assert_eq!(e.to_string(), PROTECTED_MESSAGE, "{name}");
        }
        // Nor does a kernel start there.
        let e = store.interpreter(name).expect_err("interpreter");
        assert!(matches!(e, KernelError::Protected(_)), "{name}: {e:?}");
    }
    // The list shows them, with the reason.
    let list = store.list().expect("list");
    assert_eq!(list.len(), 6);
    assert!(
        list.iter()
            .all(|e| e.python.is_none() && e.problem.as_deref() == Some(PROTECTED_MESSAGE)),
        "{list:#?}"
    );

    // Environments kept inside the runtime itself.
    let inside = runtime.join("envs");
    let before_inside = {
        fs::create_dir_all(inside.join("x/bin")).expect("env");
        fs::write(inside.join("x/pyvenv.cfg"), &config).expect("cfg");
        snapshot(&inside)
    };
    let nested = EnvStore::new(&inside, protected);
    for e in every_package_operation(&nested, "x", dir.path()) {
        assert!(matches!(e, KernelError::Protected(_)), "{e:?}");
    }
    let base = runtime.join("bin/python3");
    for e in [
        nested.create("new", &base, true).expect_err("create"),
        nested.retire("x").expect_err("retire"),
    ] {
        assert!(matches!(e, KernelError::Protected(_)), "{e:?}");
    }
    unchanged(&before_inside, &snapshot(&inside));
    fs::remove_dir_all(&inside).expect("rm");

    // A link to somewhere else is refused as well, and says why.
    let elsewhere = dir.path().join("elsewhere");
    fs::create_dir_all(&elsewhere).expect("folder");
    symlink(&elsewhere, envs.join("away")).expect("link");
    let e = store.target("away").expect_err("a link");
    assert!(
        matches!(&e, KernelError::Protected(m) if m.contains("its folder is a link")),
        "{e:?}"
    );
    // What is not there at all is still "not found".
    let e = store.target("nothing").expect_err("missing");
    assert!(matches!(e, KernelError::NotFound(_)), "{e:?}");

    // A link can be moved away: the link itself, not what it leads to.
    let moved = store.retire("linked").expect("retire");
    assert!(moved.is_symlink());
    assert!(!ran.exists(), "the runtime's Python ran");
    unchanged(&before, &snapshot(&runtime));
}

/// A link that leads nowhere keeps its name from being used, so it is
/// listed and can be moved away like any other broken environment.
#[test]
fn a_link_that_leads_nowhere_is_listed_and_can_be_moved_away() {
    let dir = tempfile::tempdir().expect("tempdir");
    let envs = dir.path().join("envs");
    fs::create_dir_all(&envs).expect("envs");
    symlink(dir.path().join("gone"), envs.join("work")).expect("link");
    let store = EnvStore::new(&envs, Protected::default());
    let e = store
        .create("work", Path::new("/nothing/python3"), true)
        .expect_err("the name is taken");
    assert!(matches!(e, KernelError::Exists(_)), "{e:?}");
    let list = store.list().expect("list");
    assert_eq!(list.len(), 1);
    assert!(
        list[0]
            .problem
            .as_deref()
            .is_some_and(|p| p.contains("link")),
        "{list:?}"
    );
    let moved = store.retire("work").expect("retire");
    assert!(moved.is_symlink());
    assert!(store.list().expect("list").is_empty());
}

/// An interpreter that says it installs somewhere else is not trusted, even
/// when the folder looks right.
#[test]
fn an_environment_that_installs_elsewhere_is_refused() {
    let dir = tempfile::tempdir().expect("tempdir");
    let envs = dir.path().join("envs");
    let env = envs.join("work");
    let store = EnvStore::new(&envs, Protected::default());
    fs::create_dir_all(env.join("lib")).expect("env");
    fs::write(env.join("pyvenv.cfg"), "home = /usr/bin\n").expect("cfg");
    let other = dir.path().join("other");
    let answers = |prefix: &Path, base: &Path, lib: &Path| {
        let places = serde_json::json!({
            "prefix": prefix, "base_prefix": base,
            "installs": [lib, env.join("lib"), env.join("bin"), prefix],
        });
        let python = env.join("bin/python3");
        let _ = fs::remove_file(&python);
        write_program(&python, &format!("#!/bin/sh\necho '{places}'\n"));
        store.target("work")
    };
    let usr = Path::new("/usr");
    let own = answers(&env, usr, &env.join("lib")).expect("its own folder");
    assert_eq!((own.name(), own.dir()), ("work", env.as_path()));
    assert_eq!(own.python(), env.join("bin/python3"));
    for (prefix, base, lib) in [
        (other.as_path(), usr, env.join("lib")),
        (env.as_path(), env.as_path(), env.join("lib")),
        (env.as_path(), usr, other.join("lib")),
    ] {
        let e = answers(prefix, base, &lib).expect_err("elsewhere");
        assert!(
            matches!(&e, KernelError::Protected(m) if m.contains("outside")),
            "{e:?}"
        );
    }
}

/// HDS-162 with a copy of the real bundled Python, writable as it is in a
/// folder of the user's own. Environments made from it work; whatever leads
/// back to it is refused; and it is byte for byte the same afterwards.
#[test]
fn package_operations_refuse_the_bundle() {
    let dir = tempfile::tempdir().expect("tempdir");
    let Some(runtime) = runtime_copy(dir.path()) else {
        return;
    };
    let before = snapshot(&runtime);
    let envs = dir.path().join("data/python-envs");
    let protected = Protected::new(
        Some(&dir.path().join("app/handu_forge")),
        &dir.path().join("data"),
    );
    let store = EnvStore::new(&envs, protected.clone());
    let base = runtime.join("bin/python3");
    assert!(protected.is_base(&base));

    let made = store.create("work", &base, true).expect("create");
    let python = made.python.expect("probe").executable;
    assert!(!protected.is_base(&python));
    assert_eq!(
        protected.runtime_of(&python),
        Some(fs::canonicalize(&runtime).expect("real"))
    );
    let packages = store.packages("work").expect("packages");
    assert!(
        packages.iter().any(|p| p.name == "ipykernel" && !p.local),
        "the bundle's packages are inherited"
    );
    assert!(
        store
            .export_requirements("work")
            .expect("export")
            .contains("pip==")
    );
    // An inherited package is not the environment's: pip leaves it alone.
    store.uninstall("work", "pygments").expect("pip answers");
    unchanged(&before, &snapshot(&runtime));

    // The environment loses its marker: its interpreter is the bundle's.
    fs::remove_file(envs.join("work/pyvenv.cfg")).expect("rm");
    symlink(&runtime, envs.join("linked")).expect("link");
    for name in ["work", "linked"] {
        for e in every_package_operation(&store, name, dir.path()) {
            assert!(matches!(e, KernelError::Protected(_)), "{name}: {e:?}");
            assert_eq!(e.to_string(), PROTECTED_MESSAGE, "{name}");
        }
    }
    unchanged(&before, &snapshot(&runtime));
}

struct Shown(OutputCollector);

impl ExecuteHandler for Shown {
    fn output(&mut self, output: Output) {
        self.0.apply(output);
    }
    fn input(&mut self, _prompt: &str, _password: bool) -> String {
        String::new()
    }
}

fn kernel_on(python: &Path, protected: &Protected, dir: &Path) -> KernelSpec {
    KernelSpec {
        python: python.to_path_buf(),
        cwd: dir.to_path_buf(),
        runtime_dir: dir.join("runtime"),
        env: vec![],
        pythonpath: vec![],
        startup_timeout: Duration::from_secs(60),
        limits: Default::default(),
        protected_base: protected.is_base(python),
        runtime: protected.runtime_of(python),
    }
}

/// A sealed copy of the bundle, as release packages carry it: `%pip`
/// changes nothing in a kernel of the bundled Python, neither does running
/// it, the packager and the engine agree on the manifest, and a damaged
/// runtime starts no kernel, not even one of an environment made from it.
#[test]
fn pip_in_a_bundle_kernel_is_refused() {
    let dir = tempfile::tempdir().expect("tempdir");
    let Some(runtime) = runtime_copy(dir.path()) else {
        return;
    };
    let base = runtime.join("bin/python3");
    let script = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../scripts/package/python_manifest.py")
        .canonicalize()
        .expect("script");
    let run = |args: &[&std::ffi::OsStr]| {
        let out = std::process::Command::new(&base)
            .args(["-I", "-B"])
            .arg(&script)
            .args(args)
            .output()
            .expect("run");
        (
            out.status.success(),
            String::from_utf8_lossy(&[out.stdout, out.stderr].concat()).into_owned(),
        )
    };
    let (ok, text) = run(&[runtime.as_os_str(), "test".as_ref()]);
    assert!(ok, "{text}");
    let sealed = snapshot(&runtime);
    let started = std::time::Instant::now();
    let quick = integrity::quick(&runtime);
    eprintln!("quick check: {:?}", started.elapsed());
    let Integrity::Ok { id } = quick else {
        panic!("{quick:?}");
    };
    assert!(text.contains(&id), "{id} is not in {text}");
    assert!(
        sealed.values().all(|(mode, _, what)| what == "folder"
            || mode & 0o170_000 != 0o100_000
            || mode & 0o222 == 0),
        "a file is writable"
    );

    let protected = Protected::new(
        Some(&dir.path().join("app/handu_forge")),
        &dir.path().join("data"),
    );
    let store = EnvStore::new(dir.path().join("data/python-envs"), protected.clone());
    let made = store.create("work", &base, true).expect("create");
    let env_python = made.python.expect("probe").executable;

    let spec = kernel_on(&base, &protected, dir.path());
    assert!(spec.protected_base);
    let k = Kernel::start(spec).expect("start");
    let say = |k: &Kernel, code: &str| {
        let mut h = Shown(OutputCollector::new());
        k.execute(code, &mut h).expect("run");
        format!("{:?}", h.0.outputs())
    };
    let shown = say(&k, "%pip install --no-index pygments-extra");
    assert!(
        shown.contains("Could not find an activated virtualenv"),
        "{shown}"
    );
    let shown = say(&k, "%pip uninstall -y pygments");
    assert!(
        shown.contains("Could not find an activated virtualenv"),
        "{shown}"
    );
    // The marker refuses it as well, whatever the variables say.
    let shown = say(
        &k,
        "import os\ndel os.environ['PIP_REQUIRE_VIRTUALENV']\n%pip uninstall -y pygments",
    );
    assert!(shown.contains("externally-managed-environment"), "{shown}");
    k.shutdown(Duration::from_secs(10));
    unchanged(&sealed, &snapshot(&runtime));
    let (ok, text) = run(&["--check".as_ref(), runtime.as_os_str()]);
    assert!(ok, "{text}");

    // Damage: the launcher is changed without changing its size.
    let version = env_python.canonicalize().expect("real");
    let launcher = runtime
        .join("lib")
        .join(version.file_name().expect("name"))
        .join("site-packages/ipykernel_launcher.py");
    let text = fs::read_to_string(&launcher).expect("read");
    fs::set_permissions(&launcher, fs::Permissions::from_mode(0o644)).expect("chmod");
    fs::write(&launcher, text.replacen('i', "I", 1)).expect("write");
    // This process has seen the runtime unchanged and does not look again;
    // the same folder under a new name is looked at.
    let moved = dir.path().join("moved");
    fs::rename(dir.path().join("app"), &moved).expect("rename");
    let protected = Protected::new(Some(&moved.join("handu_forge")), &dir.path().join("data"));
    symlink(&moved, dir.path().join("app")).expect("link");
    for python in [&moved.join("python/bin/python3"), &env_python] {
        let e = Kernel::start(kernel_on(python, &protected, dir.path()))
            .err()
            .expect("refused");
        let e = e.to_string();
        assert!(
            e.contains("ipykernel_launcher.py is changed") && e.contains("Reinstall handuFORGE"),
            "{e}"
        );
    }
}
