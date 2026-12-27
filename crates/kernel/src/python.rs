//! Finding and describing a Python interpreter. The app never searches the
//! system for Python on its own ([`discover`](crate::discover) runs when a
//! person asks): it uses the interpreter bundled with the
//! app, or one the user chose. A probe runs the interpreter in isolated
//! mode (`-I`) and reports its version and the packages notebooks need.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use serde::Deserialize;

use crate::error::{KernelError, KernelResult};
use crate::process::{self, CancelToken};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PythonInfo {
    pub executable: PathBuf,
    pub version: String,
    /// `sys.prefix` differs from `sys.base_prefix`: a virtual environment.
    pub is_venv: bool,
    pub prefix: String,
    pub ipykernel: Option<String>,
    pub pyarrow: Option<String>,
    pub pandas: Option<String>,
    /// For a virtual environment, the interpreter it was made from.
    pub base_executable: PathBuf,
    /// New environments can be made from it. Debian and Ubuntu keep the
    /// module that needs in a package of its own.
    pub has_ensurepip: bool,
    /// The processor it was built for, such as `x86_64`.
    pub machine: String,
    /// Where its own packages are.
    pub site_packages: PathBuf,
}

impl PythonInfo {
    /// Notebooks need `ipykernel`; the rest is optional.
    pub fn can_run_kernels(&self) -> bool {
        self.ipykernel.is_some()
    }
}

const PROBE: &str = r#"
import json, platform, sys, sysconfig
from importlib import metadata, util
def v(name):
    try:
        return metadata.version(name)
    except Exception:
        return None
print(json.dumps({
    "version": "%d.%d.%d" % sys.version_info[:3],
    "prefix": sys.prefix,
    "base_prefix": sys.base_prefix,
    "ipykernel": v("ipykernel"),
    "pyarrow": v("pyarrow"),
    "pandas": v("pandas"),
    "base_executable": getattr(sys, "_base_executable", None) or sys.executable,
    "has_ensurepip": util.find_spec("ensurepip") is not None,
    "machine": platform.machine(),
    "site_packages": sysconfig.get_path("purelib"),
}))
"#;

#[derive(Deserialize)]
struct Probe {
    version: String,
    prefix: String,
    base_prefix: String,
    ipykernel: Option<String>,
    pyarrow: Option<String>,
    pandas: Option<String>,
    base_executable: PathBuf,
    has_ensurepip: bool,
    machine: String,
    site_packages: PathBuf,
}

/// Run `executable` and describe it. Fails if it is not a working Python
/// 3.11 or newer: older ones cannot keep a notebook's folder off the import
/// path of the Pythons a kernel starts (HDS-116), and are past their end of
/// life.
pub fn probe(executable: &Path) -> KernelResult<PythonInfo> {
    probe_within(executable, Duration::from_secs(30), &CancelToken::new())
}

pub(crate) fn probe_within(
    executable: &Path,
    timeout: Duration,
    cancel: &CancelToken,
) -> KernelResult<PythonInfo> {
    if !executable.is_file() {
        return Err(KernelError::NoPython(format!(
            "{} is not a file",
            executable.display()
        )));
    }
    let mut cmd = Command::new(executable);
    // `-B`: looking at a Python writes no byte code into it.
    cmd.args(["-I", "-B", "-c", PROBE]);
    let out = process::run_cancellable(cmd, timeout, "the Python probe", cancel)?;
    if !out.success() {
        return Err(KernelError::NoPython(format!(
            "{} did not run as Python: {}",
            executable.display(),
            out.tail()
        )));
    }
    let p: Probe = serde_json::from_str(out.stdout.trim()).map_err(|_| {
        KernelError::NoPython(format!(
            "{} did not answer like Python 3",
            executable.display()
        ))
    })?;
    let minor_ok = p
        .version
        .split('.')
        .take(2)
        .map(|s| s.parse::<u32>().unwrap_or(0))
        .collect::<Vec<_>>();
    if minor_ok.first() != Some(&3) || minor_ok.get(1).copied().unwrap_or(0) < 11 {
        return Err(KernelError::NoPython(format!(
            "Python {} is too old; notebooks need Python 3.11 or newer",
            p.version
        )));
    }
    Ok(PythonInfo {
        executable: executable.to_path_buf(),
        version: p.version,
        is_venv: p.prefix != p.base_prefix,
        prefix: p.prefix,
        ipykernel: p.ipykernel,
        pyarrow: p.pyarrow,
        pandas: p.pandas,
        base_executable: p.base_executable,
        has_ensurepip: p.has_ensurepip,
        machine: p.machine,
        site_packages: p.site_packages,
    })
}

/// The interpreter inside a Python installation or virtual environment folder.
pub fn interpreter_in(dir: &Path) -> PathBuf {
    if cfg!(windows) {
        let scripts = dir.join("Scripts").join("python.exe");
        if scripts.is_file() {
            return scripts;
        }
        dir.join("python.exe")
    } else {
        dir.join("bin").join("python3")
    }
}

/// The app's folder, given the executable `exe` that is running: the folder
/// it is in, or the one above for the background runtime, which Linux
/// packages keep in `lib` (`scripts/package/linux.sh`).
pub(crate) fn app_dir(exe: &Path) -> Option<&Path> {
    let dir = exe.parent()?;
    let background = dir.file_name().is_some_and(|d| d == "lib")
        && exe
            .file_name()
            .is_some_and(|f| f.to_string_lossy().starts_with("hds-runtime"));
    if background { dir.parent() } else { Some(dir) }
}

/// The folder of the app's own Python, whether or not this build has one.
pub fn bundled_dir(exe: &Path) -> Option<PathBuf> {
    Some(app_dir(exe)?.join("python"))
}

/// Where the app's own Python is: a `python` folder in the app's folder.
/// Linux release packages carry one (ADR-0051, `scripts/package/bundle_python.sh`);
/// other builds have none, and the person chooses a Python.
pub fn bundled_candidate(exe: &Path) -> Option<PathBuf> {
    let p = interpreter_in(&bundled_dir(exe)?);
    p.is_file().then_some(p)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Linux packages keep the background runtime in the app's `lib` folder
    /// (`scripts/package/linux.sh`): scheduled notebooks use the same bundled
    /// Python as the app, and protect it.
    #[test]
    fn the_background_runtime_finds_the_bundle_of_its_app() {
        let app = Path::new("app");
        let python = Some(app.join("python"));
        assert_eq!(bundled_dir(&app.join("handu_forge")), python);
        assert_eq!(bundled_dir(&app.join("lib").join("hds-runtime")), python);
        // As Linux names a program whose file an update has replaced.
        assert_eq!(
            bundled_dir(&app.join("lib").join("hds-runtime (deleted)")),
            python
        );
        // The private copy an AppImage makes, and other programs.
        let copy = app.join("bin").join("hds-runtime");
        assert_eq!(bundled_dir(&copy), Some(app.join("bin").join("python")));
        let other = app.join("lib").join("handu_forge");
        assert_eq!(bundled_dir(&other), Some(app.join("lib").join("python")));
    }
}
