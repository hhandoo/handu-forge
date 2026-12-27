//! A real environment. Needs `HDS_TEST_PYTHON`, a Python with ipykernel.

use std::path::Path;
use std::time::Duration;

use hds_kernel::output::Output;
use hds_kernel::{EnvState, EnvStore, ExecuteHandler, Kernel, KernelSpec, Protected};

use super::{Host, World, killed_at, same, snapshot};
use crate::state::EnvironmentState;

/// A wheel with one module and a program that says where it runs.
fn wheel(python: &Path, dir: &Path) -> std::path::PathBuf {
    let script = r#"
import base64, hashlib, sys, zipfile
info = "hds_test_tool-1.0.dist-info/"
files = {
    "hds_test_tool/__init__.py": "import sys\ndef main():\n    print(sys.prefix)\n",
    info + "METADATA": "Metadata-Version: 2.1\nName: hds-test-tool\nVersion: 1.0\n",
    info + "WHEEL": "Wheel-Version: 1.0\nGenerator: t\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
    info + "entry_points.txt": "[console_scripts]\nhds-test-tool = hds_test_tool:main\n",
}
record = ""
with zipfile.ZipFile(sys.argv[1], "w") as z:
    for name, text in files.items():
        z.writestr(name, text)
        digest = base64.urlsafe_b64encode(hashlib.sha256(text.encode()).digest())
        record += f"{name},sha256={digest.rstrip(b'=').decode()},{len(text)}\n"
    z.writestr(info + "RECORD", record + info + "RECORD,,\n")
"#;
    let wheel = dir.join("hds_test_tool-1.0-py3-none-any.whl");
    let status = std::process::Command::new(python)
        .args(["-I", "-c", script])
        .arg(&wheel)
        .status()
        .expect("python");
    assert!(status.success());
    wheel
}

#[derive(Default)]
struct Text(String);

impl ExecuteHandler for Text {
    fn output(&mut self, output: Output) {
        if let Output::Stream { text, .. } = output {
            self.0.push_str(&text);
        }
    }

    fn input(&mut self, _: &str, _: bool) -> String {
        String::new()
    }
}

/// Environments work at the new place without the old one, also when the
/// app ended right after the switch, and looking at them there changed
/// nothing in the old folder.
#[test]
fn environments_move() {
    let Some(py) = std::env::var_os("HDS_TEST_PYTHON").filter(|p| !p.is_empty()) else {
        eprintln!("skipped: set HDS_TEST_PYTHON to a Python with ipykernel");
        return;
    };
    let py = Path::new(&py);
    let w = World::new();
    let old = w.old();
    let store = EnvStore::new(old.join("python-envs"), Protected::default());
    store.create("etl", py, true).expect("create");
    store.create("broken", py, true).expect("create");
    let wheel = wheel(py, &w.home);
    store
        .install_offline("etl", &[wheel], None, &[])
        .expect("install");
    std::fs::remove_file(old.join("python-envs/broken/pyvenv.cfg")).expect("damage");
    // As pip leaves it when it was told not to compile.
    for e in walkdir::WalkDir::new(old.join("python-envs/etl")) {
        let e = e.expect("walk");
        if e.path().extension().is_some_and(|x| x == "pyc") {
            std::fs::remove_file(e.path()).expect("remove");
        }
    }
    let before = snapshot(&old);
    assert_eq!(w.plan(&Host::none()).environments, ["broken", "etl"]);
    let out = killed_at(&w, "move", "environment");
    assert!(!out.status.success());
    same(&before, &snapshot(&old));
    assert!(w.resolved().pending.is_none());
    let receipt = crate::finish(&w.to(), &Host::none())
        .expect("finish")
        .expect("left");
    same(&before, &snapshot(&old));
    let state = |name: &str| {
        let found = receipt.environments.iter().find(|e| e.name == name);
        found.expect("environment").clone()
    };
    assert_eq!(
        state("etl").state,
        EnvironmentState::Ok,
        "{:?}",
        state("etl")
    );
    assert_eq!(state("broken").state, EnvironmentState::NeedsRecreate);

    std::fs::rename(&old, w.home.join("gone")).expect("the old folder goes");
    let to = w.to();
    let store = EnvStore::new(to.python_envs_dir(), Protected::default());
    let list = store.list().expect("list");
    let etl = list.iter().find(|e| e.name == "etl").expect("etl");
    assert_eq!(etl.state, EnvState::Ready);
    let prefix = to.python_envs_dir().join("etl").display().to_string();
    // On Windows the path is inside a program, which is not corrected.
    if cfg!(unix) {
        let tool = to.python_envs_dir().join("etl/bin/hds-test-tool");
        let out = std::process::Command::new(tool).output().expect("run");
        assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), prefix);
    }

    let kernel = Kernel::start(KernelSpec {
        python: store.interpreter("etl").expect("interpreter"),
        cwd: w.home.clone(),
        runtime_dir: w.home.join("k"),
        env: vec![],
        pythonpath: vec![],
        startup_timeout: Duration::from_secs(60),
        limits: Default::default(),
        protected_base: false,
        runtime: None,
    })
    .expect("a kernel starts");
    let mut said = Text::default();
    kernel
        .execute(
            "import sys, hds_test_tool; print(sys.prefix, hds_test_tool.__name__)",
            &mut said,
        )
        .expect("run");
    assert_eq!(said.0.trim(), format!("{prefix} hds_test_tool"));
}
