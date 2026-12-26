//! Changing the packages of an environment (ADR-0025, ADR-0065). Every
//! change is planned, can be shown, and is then made from files that were
//! checked before:
//!
//! 1. *Plan*: pip works out what to install (`install --dry-run
//!    --report`). Nothing is changed.
//! 2. *Fetch*: the files of the plan are copied to a private folder and
//!    compared with the SHA-256 of the plan. Nothing is changed.
//! 3. *Install*: pip installs exactly those files, offline. This part
//!    cannot be stopped.
//! 4. *Check*: the environment has what the plan said.
//!
//! While step 3 runs, `hds-env.json` says so and holds what was there
//! before. An environment whose record still says so when nobody works on
//! it was left half changed, and can be repaired.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

use serde::Deserialize;
use serde::de::DeserializeOwned;
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::env::{EnvStore, Package, normalise_requirements};
use crate::error::{KernelError, KernelResult};
use crate::lock::EnvLock;
use crate::process::{self, CancelToken, Line};
use crate::record::{self, Change, EnvRecord, canonical};
use crate::target::Checked;

/// Where packages come from.
#[derive(Debug, Clone)]
pub enum Source {
    /// Wheel files in folders the person chose. Nothing is downloaded, and
    /// nothing is built from source.
    Offline { find_links: Vec<PathBuf> },
}

/// What a person wants changed.
#[derive(Debug, Clone)]
pub enum Request {
    Install {
        /// Names with versions, as in a requirements file.
        requirements: Vec<String>,
        /// Wheel files. The folders they are in are searched as well.
        wheels: Vec<PathBuf>,
        /// Also replace what is good enough already.
        upgrade: bool,
    },
    Uninstall {
        packages: Vec<String>,
    },
    /// Go back to what was there before a change that did not finish.
    Repair,
}

/// What a change would do. Made by [`EnvStore::plan`]; made real by
/// [`EnvStore::apply`], as long as the environment is still the same.
#[derive(Debug, Clone)]
pub struct Plan {
    pub id: Uuid,
    pub env: String,
    pub add: Vec<PlanItem>,
    pub change: Vec<PlanItem>,
    pub remove: Vec<PlanItem>,
    pub warnings: Vec<String>,
    /// The packages the plan was made for.
    before: String,
    kind: Kind,
}

#[derive(Debug, Clone)]
enum Kind {
    Install {
        requirements: Vec<String>,
    },
    Uninstall,
    /// The unfinished files that go: the ones the person was told of.
    Repair {
        leftovers: Vec<PathBuf>,
    },
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PlanItem {
    pub name: String,
    pub from: Option<String>,
    pub to: Option<String>,
    /// In bytes, when it is known.
    pub size: Option<u64>,
    pub sha256: Option<String>,
    /// Named by the person, not only needed by another package.
    pub requested: bool,
    /// Withdrawn by its makers.
    pub yanked: bool,
    /// The base Python has the package too: it stays unchanged there, and
    /// this environment uses its own.
    pub hides_base: bool,
    file: Option<PathBuf>,
}

impl Plan {
    /// Whether there is nothing to do.
    pub fn is_empty(&self) -> bool {
        self.add.is_empty() && self.change.is_empty() && self.remove.is_empty()
    }

    fn installs(&self) -> impl Iterator<Item = &PlanItem> {
        self.add.iter().chain(&self.change)
    }
}

/// What a change did.
#[derive(Debug, Clone)]
pub struct Applied {
    /// The environment's packages now.
    pub packages: Vec<Package>,
    /// What pip says does not fit together (`pip check`).
    pub problems: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Phase {
    /// Copying the bundled Python (AppImage).
    CopyingRuntime,
    /// Making the environment itself.
    Creating,
    Resolving,
    Downloading,
    /// From here on the operation cannot be stopped.
    Installing,
    Checking,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Progress {
    Phase(Phase),
    /// Bytes done of one file, or of the whole when `name` is empty.
    Item {
        name: String,
        done: u64,
        total: Option<u64>,
    },
    /// A line a tool printed.
    Log(String),
}

type OnProgress<'a> = Box<dyn FnMut(Progress) + 'a>;
type Allowed<'a> = Box<dyn Fn() -> Result<(), String> + 'a>;

/// How a long operation reports, and how it is stopped.
pub struct OpCtx<'a> {
    pub cancel: CancelToken,
    on_progress: OnProgress<'a>,
    allowed: Allowed<'a>,
}

impl Default for OpCtx<'_> {
    /// Reports to nobody.
    fn default() -> Self {
        Self::new(CancelToken::new(), |_| {})
    }
}

impl<'a> OpCtx<'a> {
    pub fn new(cancel: CancelToken, on_progress: impl FnMut(Progress) + 'a) -> Self {
        Self {
            cancel,
            on_progress: Box::new(on_progress),
            allowed: Box::new(|| Ok(())),
        }
    }

    /// Ask `allowed` again and again while a step runs that can be
    /// stopped. Its error stops the step.
    pub fn while_allowed(mut self, allowed: impl Fn() -> Result<(), String> + 'a) -> Self {
        self.allowed = Box::new(allowed);
        self
    }

    pub(crate) fn report(&mut self, p: Progress) {
        (self.on_progress)(p);
    }

    pub(crate) fn phase(&mut self, p: Phase) {
        self.report(Progress::Phase(p));
    }

    pub(crate) fn check(&self) -> KernelResult<()> {
        if self.cancel.is_cancelled() {
            return Err(KernelError::Cancelled);
        }
        (self.allowed)().map_err(KernelError::Python)
    }

    /// Run a step that changes nothing that matters and can be stopped.
    pub(crate) fn run(
        &mut self,
        cmd: Command,
        timeout: Duration,
        what: &str,
    ) -> KernelResult<process::Output> {
        let cancel = self.cancel.clone();
        let Self {
            on_progress,
            allowed,
            ..
        } = self;
        process::run_streaming(
            cmd,
            Stdio::null(),
            timeout,
            what,
            &cancel,
            allowed,
            &mut |l| on_progress(log(l)),
        )
    }

    /// Run a step that must finish. It holds the lock too.
    fn run_to_its_end(
        &mut self,
        cmd: Command,
        lock: &EnvLock,
        what: &str,
    ) -> KernelResult<process::Output> {
        let on_progress = &mut self.on_progress;
        process::run_streaming(
            cmd,
            lock.as_stdin(),
            INSTALL_LIMIT,
            what,
            &CancelToken::new(),
            &|| Ok(()),
            &mut |l| on_progress(log(l)),
        )
    }
}

fn log(line: Line) -> Progress {
    match line {
        Line::Out(l) | Line::Err(l) => Progress::Log(l),
    }
}

const RESOLVE_LIMIT: Duration = Duration::from_secs(600);
pub(crate) const INSTALL_LIMIT: Duration = Duration::from_secs(1800);
const HELPER_LIMIT: Duration = Duration::from_secs(120);

/// Port 9 (discard) on loopback: nothing answers.
const DEAD_PROXY: &str = "http://127.0.0.1:9";

/// pip with no index, no configuration files, no cache and no version
/// check.
fn pip(env: &Checked) -> Command {
    let mut c = Command::new(&env.python);
    // `--isolated`: pip ignores PIP_* variables and user configuration
    // (an inherited PIP_INDEX_URL or PIP_FIND_LINKS). Any connection it
    // tries anyway goes to a proxy address where nothing listens.
    c.args(["-I", "-B", "-m", "pip", "--isolated", "--no-cache-dir"])
        .env("PIP_NO_INDEX", "1")
        .env("HTTP_PROXY", DEAD_PROXY)
        .env("HTTPS_PROXY", DEAD_PROXY)
        .env("ALL_PROXY", DEAD_PROXY)
        .env("http_proxy", DEAD_PROXY)
        .env("https_proxy", DEAD_PROXY)
        .env("all_proxy", DEAD_PROXY)
        .env_remove("NO_PROXY")
        .env_remove("no_proxy")
        // git, which pip starts for `git+…` addresses, may use no way of
        // reaching a repository, not even a local one.
        .env("GIT_ALLOW_PROTOCOL", "none")
        .env(
            "PIP_CONFIG_FILE",
            if cfg!(windows) { "NUL" } else { "/dev/null" },
        )
        .env("PIP_DISABLE_PIP_VERSION_CHECK", "1")
        .env("PIP_NO_INPUT", "1");
    c
}

/// Every package `python` sees. The first line of each script names it.
const PACKAGES: &str = r#"# hds: packages
import json, os, re, sys
from importlib import metadata
try:
    from pip._vendor.packaging.requirements import Requirement
except Exception:
    Requirement = None
def canonical(name):
    return re.sub(r"[-_.]+", "-", name).lower()
own = os.path.realpath(sys.prefix) + os.sep
out, needs = {}, {}
for d in metadata.distributions():
    path = str(getattr(d, "_path", ""))
    # What pip sets aside while it replaces a package.
    if os.path.basename(path).startswith("~"):
        continue
    try:
        name, version = d.metadata["Name"], d.version
        summary = d.metadata["Summary"] or ""
        requires = d.requires or []
    except Exception:
        continue
    if not name or not version or canonical(name) in out:
        continue
    key = canonical(name)
    out[key] = {"name": name, "version": version, "summary": summary, "required_by": [],
                "local": os.path.realpath(path).startswith(own)}
    needs[key] = requires
for key, requires in needs.items():
    for text in requires if Requirement else []:
        try:
            r = Requirement(text)
            if r.marker and not r.marker.evaluate({"extra": ""}):
                continue
        except Exception:
            continue
        other = out.get(canonical(r.name))
        if other and out[key]["name"] not in other["required_by"]:
            other["required_by"].append(out[key]["name"])
for p in out.values():
    p["required_by"].sort(key=str.lower)
print(json.dumps(sorted(out.values(), key=lambda p: p["name"].lower())))
"#;

/// What pip's report says, with the files as paths.
const REPORT: &str = r#"# hds: report
import json, os, sys
from urllib.parse import urlsplit
from urllib.request import url2pathname
with open(sys.argv[1], encoding="utf-8") as f:
    report = json.load(f)
out = []
for i in report["install"]:
    info = i["download_info"]
    url = urlsplit(info["url"])
    file = None
    if url.scheme == "file":
        file = url2pathname(url.path)
        if url.netloc not in ("", "localhost"):
            file = "\\\\" + url.netloc + file
    archive = info.get("archive_info") or {}
    sha = (archive.get("hashes") or {}).get("sha256")
    if not sha and (archive.get("hash") or "").startswith("sha256="):
        sha = archive["hash"][7:]
    out.append({"name": i["metadata"]["name"], "version": i["metadata"]["version"], "sha256": sha,
                "file": file, "size": os.path.getsize(file) if file else None,
                "requested": bool(i.get("requested")), "yanked": bool(i.get("is_yanked"))})
print(json.dumps(out))
"#;

/// Reads what the wheels say they need, before pip does. pip follows an
/// address in a wheel's `Requires-Dist` (`name @ git+ssh://…`, or a folder
/// it then builds) even when it only plans. Arguments: the list to write
/// for pip, the file for the answer, how many of the paths are chosen
/// wheels, those wheels, and the folders.
///
/// pip gets the list and not the folders, because it would also follow the
/// links of an HTML file it finds in one.
const SCAN: &str = r#"# hds: scan
import email, html, json, os, pathlib, sys, zipfile
links, answer, count = sys.argv[1], sys.argv[2], int(sys.argv[3])
chosen, folders = sys.argv[4:4 + count], sys.argv[4 + count:]
def show(text):
    return text.encode("utf-8", "replace").decode("utf-8")
def problem(path):
    try:
        with zipfile.ZipFile(path) as z:
            # Every entry, also a second one with the same name.
            for i in z.infolist():
                top, _, rest = i.filename.replace("\\", "/").partition("/")
                # pip takes PKG-INFO when METADATA is missing or empty, and
                # reads the path as this does: `./METADATA` is METADATA.
                last = pathlib.PurePosixPath(rest).name.lower()
                if not top.lower().endswith(".dist-info") or last not in ("metadata", "pkg-info"):
                    continue
                if i.file_size > 32 * 1024 * 1024:
                    return "its description is too large"
                text = z.read(i).decode("utf-8", "replace")
                for need in email.message_from_string(text).get_all("Requires-Dist") or []:
                    # Before the markers, `@` only stands for an address.
                    name, at, _ = str(need).split(";")[0].partition("@")
                    if at:
                        return "it takes " + show(" ".join(name.split())) + " from an address"
    except Exception:
        return "it cannot be read as a wheel file"
    return None
out = {"refused": [], "left_out": []}
for path in chosen:
    why = problem(path)
    if why:
        out["refused"].append([show(os.path.basename(path)), why])
found = []
for folder in folders if not out["refused"] else []:
    for name in sorted(os.listdir(folder)):
        path = os.path.join(folder, name)
        if not name.lower().endswith(".whl") or not os.path.isfile(path):
            continue
        why = problem(path)
        if why:
            out["left_out"].append([show(name), why])
        else:
            found.append(path)
with open(links, "w", encoding="ascii") as f:
    f.write("<!DOCTYPE html>\n<html><body>\n")
    for path in found:
        f.write('<a href="' + html.escape(pathlib.Path(path).as_uri()) + '">wheel</a>\n')
    f.write("</body></html>\n")
with open(answer, "w", encoding="utf-8") as f:
    json.dump(out, f)
"#;

/// Which installed packages would no longer have what they need.
const IMPACT: &str = r#"# hds: impact
import json, re, sys
from importlib import metadata
from pip._vendor.packaging.requirements import Requirement
def canonical(name):
    return re.sub(r"[-_.]+", "-", name).lower()
plan = json.loads(sys.argv[1])
now, needs = {}, {}
for d in metadata.distributions():
    try:
        key = canonical(d.metadata["Name"])
        if key not in now:
            now[key] = d.version
            needs[key] = (d.metadata["Name"], d.requires or [])
    except Exception:
        continue
then = {k: v for k, v in now.items() if k not in plan["remove"]}
then.update(plan["set"])
def fits(r, versions):
    v = versions.get(canonical(r.name))
    return v is not None and r.specifier.contains(v, prereleases=True)
out = []
for key, (name, requires) in needs.items():
    if key in plan["set"] or key in plan["remove"]:
        continue
    for text in requires:
        try:
            r = Requirement(text)
            if r.marker and not r.marker.evaluate({"extra": ""}):
                continue
            if fits(r, now) and not fits(r, then):
                out.append({"name": name, "needs": r.name + str(r.specifier),
                            "found": then.get(canonical(r.name))})
        except Exception:
            continue
print(json.dumps(out))
"#;

/// The top-level names each of the environment's own packages has in
/// `site-packages`, and which of the packages named as arguments lost a
/// file or have one that was changed.
const FILES: &str = r#"# hds: files
import base64, csv, hashlib, json, os, re, sys
from importlib import metadata
def canonical(name):
    return re.sub(r"[-_.]+", "-", name).lower()
own = os.path.realpath(sys.prefix) + os.sep
asked = set(sys.argv[1:])
folders, damaged = {}, []
def listed(d):
    # Not `d.files`: since Python 3.12 it leaves out the files that are gone.
    text = d.read_text("RECORD")
    if text is None:
        return None
    return [(row + [""])[:2] for row in csv.reader(text.splitlines()) if row]
def sound(d, files):
    for name, checksum in files:
        path = d.locate_file(name)
        if os.path.isabs(name) or name.endswith(".pyc"):
            continue
        # Programs outside site-packages are written anew for the folder.
        if name.startswith(".."):
            if not os.path.lexists(path):
                return False
            continue
        try:
            with open(path, "rb") as h:
                data = h.read()
        except OSError:
            return False
        mode, _, value = checksum.partition("=")
        if mode == "sha256":
            digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest())
            if digest.rstrip(b"=").decode() != value.rstrip("="):
                return False
    return True
for d in metadata.distributions():
    path = str(getattr(d, "_path", ""))
    top = os.path.basename(path)
    if top.startswith("~") or not os.path.realpath(path).startswith(own):
        continue
    try:
        key = canonical(d.metadata["Name"])
    except Exception:
        continue
    files = listed(d)
    tops = {name.replace("\\", "/").split("/")[0] for name, _ in files or []}
    folders[key] = sorted((tops | {top}) - {"..", "__pycache__", ""})
    if key in asked and (files is None or not sound(d, files)):
        damaged.append(key)
print(json.dumps({"folders": folders, "damaged": damaged}))
"#;

#[derive(Deserialize)]
struct Reported {
    name: String,
    version: String,
    sha256: Option<String>,
    file: Option<PathBuf>,
    size: Option<u64>,
    requested: bool,
    yanked: bool,
}

#[derive(Deserialize)]
struct Broken {
    name: String,
    needs: String,
    found: Option<String>,
}

/// File names, each with the reason.
#[derive(Deserialize)]
struct Scanned {
    refused: Vec<(String, String)>,
    left_out: Vec<(String, String)>,
}

#[derive(Default, Deserialize)]
struct Files {
    folders: BTreeMap<String, Vec<String>>,
    damaged: Vec<String>,
}

/// Run one of the scripts above and read its answer.
fn ask<T: DeserializeOwned>(python: &Path, script: &str, args: &[&str]) -> KernelResult<T> {
    let mut cmd = Command::new(python);
    cmd.args(["-I", "-B", "-c", script]).args(args);
    let out = process::run(cmd, HELPER_LIMIT, "Python")?;
    if !out.success() {
        return Err(KernelError::Python(out.tail()));
    }
    serde_json::from_str(out.stdout.trim()).map_err(|e| KernelError::Python(e.to_string()))
}

/// Every package `python` sees, its own first. Looking writes nothing.
pub fn list_packages(python: &Path) -> KernelResult<Vec<Package>> {
    ask(python, PACKAGES, &[])
}

/// The environment's own packages, by [`canonical`] name.
fn own(packages: &[Package]) -> BTreeMap<String, &Package> {
    packages
        .iter()
        .filter(|p| p.local)
        .map(|p| (canonical(&p.name), p))
        .collect()
}

pub(crate) fn pinned(packages: &[Package]) -> Vec<String> {
    packages
        .iter()
        .filter(|p| p.local)
        .map(|p| format!("{}=={}", p.name, p.version))
        .collect()
}

/// Two equal answers mean the same packages.
fn state_of(packages: &[Package]) -> String {
    let mut h = Sha256::new();
    for p in packages {
        h.update(format!(
            "{}\t{}\t{}\n",
            canonical(&p.name),
            p.version,
            p.local
        ));
    }
    hex::encode(h.finalize())
}

/// How the names of the folders of [`private_folder`] begin.
pub(crate) const PRIVATE: &str = "hds-pip-";

/// A new folder that only this user can open, removed when dropped.
pub(crate) fn private_folder(parent: Option<&Path>) -> KernelResult<tempfile::TempDir> {
    let mut builder = tempfile::Builder::new();
    builder.prefix(PRIVATE);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        builder.permissions(fs::Permissions::from_mode(0o700));
    }
    match parent {
        Some(p) => {
            crate::kernel::create_private_dir(p)?;
            builder.tempdir_in(p).map_err(|e| KernelError::io(p, e))
        }
        None => builder
            .tempdir()
            .map_err(|e| KernelError::io(std::env::temp_dir(), e)),
    }
}

/// Copy a regular file and return the SHA-256 of what was copied.
pub(crate) fn copy_hashed(
    from: &Path,
    to: &Path,
    cancel: &CancelToken,
    copied: &mut dyn FnMut(u64),
) -> KernelResult<String> {
    let mut source =
        hds_core::fs_guard::open_regular(from).map_err(|e| KernelError::io(from, e))?;
    let mut target = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(to)
        .map_err(|e| KernelError::io(to, e))?;
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 256 * 1024];
    loop {
        if cancel.is_cancelled() {
            return Err(KernelError::Cancelled);
        }
        match source.read(&mut buf) {
            Ok(0) => return Ok(hex::encode(h.finalize())),
            Ok(n) => {
                h.update(&buf[..n]);
                target
                    .write_all(&buf[..n])
                    .map_err(|e| KernelError::io(to, e))?;
                copied(n as u64);
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            Err(e) => return Err(KernelError::io(from, e)),
        }
    }
}

/// What pip is asked to find.
struct Wanted<'a> {
    requirements: &'a [String],
    wheels: &'a [PathBuf],
    upgrade: bool,
    /// Exactly these, whatever is installed, and nothing they need.
    exact: bool,
}

fn absolute(path: &Path) -> KernelResult<PathBuf> {
    std::path::absolute(path).map_err(|e| KernelError::io(path, e))
}

/// The folders pip may take wheels from.
fn folders(source: &Source, wheels: &[PathBuf]) -> KernelResult<Vec<PathBuf>> {
    let Source::Offline { find_links } = source;
    let mut out: Vec<PathBuf> = Vec::new();
    for d in find_links {
        if !d.is_dir() {
            return Err(KernelError::Invalid(format!(
                "{} is not a folder",
                d.display()
            )));
        }
        out.push(absolute(d)?);
    }
    out.extend(wheels.iter().filter_map(|w| w.parent()).map(Into::into));
    out.dedup();
    Ok(out)
}

/// Write the wheels pip may choose from to `links`. Returns a sentence for
/// each wheel in the folders that pip is not shown.
fn scan(
    env: &Checked,
    wheels: &[PathBuf],
    folders: &[PathBuf],
    files: &Path,
    links: &Path,
    ctx: &mut OpCtx,
) -> KernelResult<Vec<String>> {
    let answer = files.join("scan.json");
    let mut cmd = Command::new(&env.python);
    cmd.current_dir(files);
    cmd.args(["-I", "-B", "-c", SCAN]).arg(links).arg(&answer);
    cmd.arg(wheels.len().to_string()).args(wheels).args(folders);
    let out = ctx.run(cmd, RESOLVE_LIMIT, "Python")?;
    if !out.success() {
        return Err(KernelError::Python(out.tail()));
    }
    let text = fs::read_to_string(&answer).map_err(|e| KernelError::io(&answer, e))?;
    let scanned: Scanned =
        serde_json::from_str(&text).map_err(|e| KernelError::Python(e.to_string()))?;
    if let Some((name, why)) = scanned.refused.first() {
        return Err(KernelError::Invalid(format!(
            "{name} cannot be installed: {why}. Packages come only from wheel files."
        )));
    }
    Ok(scanned
        .left_out
        .into_iter()
        .map(|(name, why)| format!("{name} was not used: {why}."))
        .collect())
}

/// Ask pip what it would install, and say which wheels it was not shown.
/// Changes nothing.
fn resolve(
    env: &Checked,
    wanted: &Wanted,
    source: &Source,
    stage: Option<&Path>,
    ctx: &mut OpCtx,
) -> KernelResult<(Vec<Reported>, Vec<String>)> {
    ctx.phase(Phase::Resolving);
    let work = private_folder(stage)?;
    // pip reads local paths relative to its working folder, so it runs in
    // an empty private one, never in the app's own (a project folder or
    // the home folder). Its files are in another one, and all paths given
    // to it are absolute.
    let files = private_folder(stage)?;
    let report = files.path().join("report.json");
    let links = files.path().join("links.html");
    let from = folders(source, wanted.wheels)?;
    let left_out = scan(env, wanted.wheels, &from, files.path(), &links, ctx)?;
    let mut cmd = pip(env);
    cmd.current_dir(work.path());
    cmd.args([
        "install",
        "--dry-run",
        "--no-index",
        "--only-binary",
        ":all:",
    ]);
    cmd.arg("--report").arg(&report);
    if wanted.upgrade {
        cmd.arg("--upgrade");
    }
    if wanted.exact {
        cmd.args(["--no-deps", "--force-reinstall"]);
    }
    cmd.arg("--find-links").arg(&links);
    if !wanted.requirements.is_empty() {
        // pip reads the checked lines, not the person's file (F17).
        let list = files.path().join("requirements.txt");
        fs::write(
            &list,
            normalise_requirements(&wanted.requirements.join("\n"))?,
        )
        .map_err(|e| KernelError::io(&list, e))?;
        cmd.arg("-r").arg(&list);
    }
    cmd.args(wanted.wheels);
    let out = ctx.run(cmd, RESOLVE_LIMIT, "pip install")?;
    if !out.success() {
        return Err(KernelError::Python(format!(
            "pip could not install them offline: {}{}",
            out.tail(),
            left_out
                .iter()
                .map(|l| format!("\n{l}"))
                .collect::<String>()
        )));
    }
    let found: Vec<Reported> = ask(&env.python, REPORT, &[&report.to_string_lossy()])?;
    if let Some(r) = found
        .iter()
        .find(|r| r.file.is_none() || r.sha256.is_none())
    {
        return Err(KernelError::Python(format!(
            "pip did not name a file with a checksum for {}",
            r.name
        )));
    }
    Ok((found, left_out))
}

/// Sentences about packages a change would leave without what they need.
fn impact(env: &Checked, set: &[PlanItem], remove: &[PlanItem]) -> KernelResult<Vec<String>> {
    let set: BTreeMap<_, _> = set
        .iter()
        .map(|i| (canonical(&i.name), i.to.clone().unwrap_or_default()))
        .collect();
    let remove: Vec<_> = remove.iter().map(|i| canonical(&i.name)).collect();
    let plan = serde_json::json!({ "set": set, "remove": remove }).to_string();
    let broken: Vec<Broken> = ask(&env.python, IMPACT, &[&plan])?;
    Ok(broken
        .into_iter()
        .map(|b| match b.found {
            Some(v) => format!("{} needs {}, and would find {v}", b.name, b.needs),
            None => format!("{} needs {}, which would be gone", b.name, b.needs),
        })
        .collect())
}

fn sorted(mut items: Vec<PlanItem>) -> Vec<PlanItem> {
    items.sort_by_key(|i| canonical(&i.name));
    items
}

/// Divide what pip found into what is new and what replaces something.
fn divide(found: Vec<Reported>, packages: &[Package]) -> (Vec<PlanItem>, Vec<PlanItem>) {
    let seen: BTreeMap<_, _> = packages.iter().map(|p| (canonical(&p.name), p)).collect();
    let items = found.into_iter().map(|r| {
        let now = seen.get(&canonical(&r.name));
        PlanItem {
            from: now.map(|p| p.version.clone()),
            hides_base: now.is_some_and(|p| !p.local),
            to: Some(r.version),
            name: r.name,
            size: r.size,
            sha256: r.sha256,
            requested: r.requested,
            yanked: r.yanked,
            file: r.file,
        }
    });
    let (change, add) = items.partition(|i| i.from.is_some() && !i.hides_base);
    (sorted(add), sorted(change))
}

fn check_wheels(wheels: &[PathBuf]) -> KernelResult<Vec<PathBuf>> {
    wheels
        .iter()
        .map(|w| {
            let is_wheel = w.extension().is_some_and(|e| e.eq_ignore_ascii_case("whl"));
            if !is_wheel || !w.is_file() {
                return Err(KernelError::Invalid(format!(
                    "{} is not a wheel file",
                    w.display()
                )));
            }
            absolute(w)
        })
        .collect()
}

/// Work out what `request` would do in `env`.
pub(crate) fn plan_in(
    env: &Checked,
    record: &EnvRecord,
    request: &Request,
    source: &Source,
    stage: Option<&Path>,
    ctx: &mut OpCtx,
) -> KernelResult<Plan> {
    if record.change.is_some() && !matches!(request, Request::Repair) {
        return Err(KernelError::Invalid(format!(
            "the last change of {:?} did not finish: repair or recreate it first",
            env.name
        )));
    }
    let packages = list_packages(&env.python)?;
    let mut plan = Plan {
        id: Uuid::new_v4(),
        env: env.name.clone(),
        add: vec![],
        change: vec![],
        remove: vec![],
        warnings: vec![],
        before: state_of(&packages),
        kind: Kind::Uninstall,
    };
    match request {
        Request::Install {
            requirements,
            wheels,
            upgrade,
        } => {
            let requirements: Vec<String> = normalise_requirements(&requirements.join("\n"))?
                .lines()
                .map(str::to_string)
                .collect();
            let wheels = check_wheels(wheels)?;
            if wheels.is_empty() && requirements.is_empty() {
                return Err(KernelError::Invalid(
                    "choose wheel files or a requirements file to install".into(),
                ));
            }
            let wanted = Wanted {
                requirements: &requirements,
                wheels: &wheels,
                upgrade: *upgrade,
                exact: false,
            };
            let (found, left_out) = resolve(env, &wanted, source, stage, ctx)?;
            (plan.add, plan.change) = divide(found, &packages);
            let set: Vec<_> = plan.installs().cloned().collect();
            if !set.is_empty() {
                plan.warnings = impact(env, &set, &[])?;
            }
            plan.warnings.extend(left_out);
            plan.kind = Kind::Install { requirements };
        }
        Request::Uninstall { packages: names } => {
            plan.remove = uninstall_items(&env.name, names, &packages)?;
            plan.warnings = impact(env, &[], &plan.remove)?;
        }
        Request::Repair => {
            plan_repair(env, record, source, stage, &packages, &mut plan, ctx)?;
        }
    }
    Ok(plan)
}

fn uninstall_items(
    env: &str,
    names: &[String],
    packages: &[Package],
) -> KernelResult<Vec<PlanItem>> {
    if names.is_empty() {
        return Err(KernelError::Invalid("choose packages to remove".into()));
    }
    let mut out: Vec<PlanItem> = Vec::new();
    for name in names {
        let plain = name.starts_with(|c: char| c.is_ascii_alphanumeric())
            && name
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c));
        if !plain {
            return Err(KernelError::Invalid(format!(
                "{name:?} is not a package name"
            )));
        }
        let key = canonical(name);
        if key == "pip" {
            return Err(KernelError::Invalid(
                "pip cannot be removed: handuFORGE changes packages with it".into(),
            ));
        }
        let Some(p) = packages.iter().find(|p| canonical(&p.name) == key) else {
            return Err(KernelError::NotFound(format!("{name} in {env:?}")));
        };
        if !p.local {
            return Err(KernelError::Invalid(format!(
                "{} comes from the Python that {env:?} was made from, and is not changed there",
                p.name
            )));
        }
        if out.iter().all(|i| i.name != p.name) {
            out.push(PlanItem {
                name: p.name.clone(),
                from: Some(p.version.clone()),
                requested: true,
                ..Default::default()
            });
        }
    }
    Ok(sorted(out))
}

/// What to put back, and what to take away.
fn plan_repair(
    env: &Checked,
    record: &EnvRecord,
    source: &Source,
    stage: Option<&Path>,
    packages: &[Package],
    plan: &mut Plan,
    ctx: &mut OpCtx,
) -> KernelResult<()> {
    plan.kind = Kind::Repair { leftovers: vec![] };
    let Some(change) = &record.change else {
        return Ok(());
    };
    // Every environment has pip and Python, so none of these is ever empty.
    // Without them everything would look like a leftover.
    if change.before.is_empty()
        || change.folders.is_empty()
        || change.entries.is_empty()
        || change.programs.is_empty()
    {
        return Err(KernelError::Invalid(format!(
            "the record of the interrupted change of {:?} does not say what was there before: \
             recreate the environment",
            env.name
        )));
    }
    let now = own(packages);
    let touched: Vec<&str> = change.touched.iter().map(String::as_str).collect();
    let damaged = ask::<Files>(&env.python, FILES, &touched)?.damaged;
    let before: BTreeMap<String, (&str, &str)> = change
        .before
        .iter()
        .filter_map(|l| l.split_once("=="))
        .map(|(n, v)| (canonical(n), (n, v)))
        .collect();
    let lost: Vec<_> = before
        .iter()
        .filter(|(key, (_, version))| {
            damaged.contains(key) || now.get(*key).is_none_or(|p| p.version != *version)
        })
        .collect();
    if lost.iter().any(|(key, _)| *key == "pip") {
        return Err(KernelError::Invalid(format!(
            "pip itself is damaged in {:?}: recreate the environment",
            env.name
        )));
    }
    plan.remove = now
        .iter()
        .filter(|(key, _)| !before.contains_key(*key))
        .map(|(_, p)| PlanItem {
            name: p.name.clone(),
            from: Some(p.version.clone()),
            ..Default::default()
        })
        .collect();
    if !lost.is_empty() {
        let requirements: Vec<String> = lost
            .iter()
            .map(|(_, (name, version))| format!("{name}=={version}"))
            .collect();
        let wanted = Wanted {
            requirements: &requirements,
            wheels: &[],
            upgrade: false,
            exact: true,
        };
        let (found, left_out) = resolve(env, &wanted, source, stage, ctx).map_err(|e| match e {
            KernelError::Python(why) => KernelError::Python(format!(
                "the repair needs the wheel files of {}. {why}",
                requirements.join(", ")
            )),
            other => other,
        })?;
        (plan.add, plan.change) = divide(found, packages);
        plan.warnings.extend(left_out);
    }
    let left = leftovers(env, change, &lost_keys(&lost))?;
    if !left.is_empty() {
        plan.warnings.push(format!(
            "These unfinished files of the interrupted change are removed: {}",
            left.iter()
                .filter_map(|p| p.file_name())
                .map(|n| n.to_string_lossy())
                .collect::<Vec<_>>()
                .join(", ")
        ));
    }
    plan.kind = Kind::Repair { leftovers: left };
    Ok(())
}

fn lost_keys(lost: &[(&String, &(&str, &str))]) -> BTreeSet<String> {
    lost.iter().map(|(key, _)| (*key).clone()).collect()
}

fn names_in(dir: &Path) -> KernelResult<Vec<String>> {
    let entries = fs::read_dir(dir).map_err(|e| KernelError::io(dir, e))?;
    let mut out = entries
        .map(|e| {
            e.map(|e| e.file_name().to_string_lossy().into_owned())
                .map_err(|e| KernelError::io(dir, e))
        })
        .collect::<KernelResult<Vec<_>>>()?;
    out.sort();
    Ok(out)
}

fn site_folder(env: &Checked) -> KernelResult<PathBuf> {
    record::site_packages(&env.dir)
        .ok_or_else(|| KernelError::NotFound(format!("the package folder of {:?}", env.name)))
}

fn programs_folder(env: &Checked) -> PathBuf {
    env.dir.join(if cfg!(windows) { "Scripts" } else { "bin" })
}

/// Files that a change which did not finish left behind: what was not
/// there before it and does not belong to a package that was, and the
/// remains of the packages `lost`. All directly in the environment's own
/// folders.
fn leftovers(
    env: &Checked,
    change: &Change,
    lost: &BTreeSet<String>,
) -> KernelResult<Vec<PathBuf>> {
    let site = site_folder(env)?;
    let programs = programs_folder(env);
    let kept: BTreeSet<&str> = change
        .folders
        .iter()
        .filter(|(key, _)| !lost.contains(*key))
        .flat_map(|(_, tops)| tops)
        .map(String::as_str)
        .collect();
    let of_lost: BTreeSet<&str> = change
        .folders
        .iter()
        .filter(|(key, _)| lost.contains(*key))
        .flat_map(|(_, tops)| tops)
        .map(String::as_str)
        .collect();
    let mut out = Vec::new();
    for name in names_in(&site)? {
        let new = !change.entries.contains(&name) && name != "__pycache__";
        if !kept.contains(name.as_str()) && (new || of_lost.contains(name.as_str())) {
            out.push(site.join(name));
        }
    }
    for name in names_in(&programs)? {
        if !change.programs.contains(&name) && name != "__pycache__" {
            out.push(programs.join(name));
        }
    }
    Ok(out)
}

fn remove_entry(path: &Path) -> KernelResult<()> {
    let is_dir = fs::symlink_metadata(path).is_ok_and(|m| m.is_dir());
    if is_dir {
        fs::remove_dir_all(path)
    } else {
        fs::remove_file(path)
    }
    .map_err(|e| KernelError::io(path, e))
}

/// Copy the plan's files to `to`, and make sure they are the ones the plan
/// was made with.
fn fetch(plan: &Plan, to: &Path, ctx: &mut OpCtx) -> KernelResult<()> {
    if plan.installs().next().is_none() {
        return Ok(());
    }
    ctx.phase(Phase::Downloading);
    for item in plan.installs() {
        ctx.check()?;
        let (Some(file), Some(sha)) = (&item.file, &item.sha256) else {
            return Err(KernelError::Invalid(format!(
                "the plan has no file for {}",
                item.name
            )));
        };
        let Some(name) = file.file_name() else {
            return Err(KernelError::Invalid(format!(
                "{} is not a wheel file",
                file.display()
            )));
        };
        let cancel = ctx.cancel.clone();
        let mut done = 0;
        let copied = copy_hashed(file, &to.join(name), &cancel, &mut |n| {
            done += n;
            ctx.report(Progress::Item {
                name: item.name.clone(),
                done,
                total: item.size,
            });
        })?;
        if copied != *sha {
            return Err(KernelError::Stale(format!(
                "{} has changed since the changes were planned. Nothing was installed; plan them \
                 again.",
                file.display()
            )));
        }
    }
    Ok(())
}

/// `name==version --hash=sha256:…` for everything the plan installs.
fn pins(plan: &Plan) -> KernelResult<String> {
    let mut lines = String::new();
    for i in plan.installs() {
        lines.push_str(&format!(
            "{}=={} --hash=sha256:{}\n",
            i.name,
            i.to.as_deref().unwrap_or_default(),
            i.sha256.as_deref().unwrap_or_default()
        ));
    }
    normalise_requirements(&lines)
}

/// Install the files in `files` as the plan names them. What the person
/// saw is what is installed: no other version, no other file, and also
/// when the same version is there already.
fn install(
    env: &Checked,
    lock: &EnvLock,
    plan: &Plan,
    work: &Path,
    files: &Path,
    ctx: &mut OpCtx,
) -> KernelResult<process::Output> {
    let list = files.join("requirements.txt");
    fs::write(&list, pins(plan)?).map_err(|e| KernelError::io(&list, e))?;
    let mut cmd = pip(env);
    cmd.current_dir(work);
    cmd.args(["install", "--no-index", "--only-binary", ":all:"]);
    cmd.args(["--no-deps", "--require-hashes", "--force-reinstall"]);
    cmd.arg("--find-links").arg(files).arg("-r").arg(&list);
    ctx.run_to_its_end(cmd, lock, "pip install")
}

/// Do what `plan` says in `env`, which is locked with `lock`.
pub(crate) fn apply_in(
    env: &Checked,
    lock: &EnvLock,
    mut record: EnvRecord,
    plan: &Plan,
    stage: Option<&Path>,
    ctx: &mut OpCtx,
) -> KernelResult<Applied> {
    let repair = matches!(plan.kind, Kind::Repair { .. });
    if record.change.is_some() != repair && !(repair && plan.is_empty()) {
        return Err(changed_meanwhile(&env.name));
    }
    let before = list_packages(&env.python)?;
    if state_of(&before) != plan.before {
        return Err(changed_meanwhile(&env.name));
    }
    let done = |packages, problems| Applied { packages, problems };
    if plan.is_empty() && !repair {
        return Ok(done(before, vec![]));
    }
    if let (Kind::Repair { leftovers: named }, Some(change)) = (&plan.kind, &record.change) {
        let lost = plan.installs().map(|i| canonical(&i.name)).collect();
        // Only what the plan named is deleted.
        if leftovers(env, change, &lost)? != *named {
            return Err(changed_meanwhile(&env.name));
        }
    }
    let work = private_folder(stage)?;
    let files = private_folder(stage)?;
    fetch(plan, files.path(), ctx)?;
    ctx.check()?;

    // From here on the environment changes, and nothing stops it.
    let touched: Vec<String> = plan
        .installs()
        .chain(&plan.remove)
        .map(|i| canonical(&i.name))
        .collect();
    if record.change.is_none() && !repair {
        record.change = Some(Change {
            op: if matches!(plan.kind, Kind::Uninstall) {
                "uninstall"
            } else {
                "install"
            }
            .into(),
            started_at: record::now(),
            before: pinned(&before),
            touched: touched.clone(),
            folders: ask::<Files>(&env.python, FILES, &[])?.folders,
            entries: names_in(&site_folder(env)?)?,
            programs: names_in(&programs_folder(env))?,
            ..Default::default()
        });
        record.write(&env.dir)?;
    }
    ctx.phase(Phase::Installing);
    let result = match &plan.kind {
        Kind::Install { .. } => install(env, lock, plan, work.path(), files.path(), ctx),
        Kind::Uninstall => {
            let mut cmd = pip(env);
            cmd.current_dir(work.path()).args(["uninstall", "-y"]);
            cmd.args(plan.remove.iter().map(|i| &i.name));
            ctx.run_to_its_end(cmd, lock, "pip uninstall")
        }
        Kind::Repair { leftovers } => {
            for path in leftovers {
                remove_entry(path)?;
            }
            if plan.installs().next().is_some() {
                install(env, lock, plan, work.path(), files.path(), ctx)
            } else {
                Ok(process::Output {
                    status: Some(0),
                    stdout: String::new(),
                    stderr: String::new(),
                })
            }
        }
    };
    ctx.phase(Phase::Checking);
    let failed = match result {
        Ok(out) if out.success() => None,
        Ok(out) => Some(out.tail()),
        Err(e) => Some(e.to_string()),
    };
    let asked: Vec<&str> = touched.iter().map(String::as_str).collect();
    let after = list_packages(&env.python)?;
    if let Some(why) = failed {
        let damaged = ask::<Files>(&env.python, FILES, &asked)?.damaged;
        // pip brings back what it had set aside when something goes wrong,
        // but it leaves what it had written of new packages.
        let left = match &record.change {
            Some(change) => leftovers(env, change, &BTreeSet::new())?,
            None => vec![],
        };
        let unchanged = state_of(&after) == plan.before && damaged.is_empty() && left.is_empty();
        if !repair && unchanged {
            record.change = None;
            record.write(&env.dir)?;
            return Err(KernelError::Python(format!(
                "pip could not make the change, and the environment has the same packages as \
                 before: {why}"
            )));
        }
        return Err(KernelError::Python(format!(
            "the change of {:?} did not finish, repair the environment: {why}",
            env.name
        )));
    }
    let as_planned = match (&plan.kind, &record.change) {
        (Kind::Repair { .. }, Some(change)) => {
            let (now, then) = (pinned(&after), &change.before);
            now.len() == then.len() && now.iter().all(|p| then.contains(p))
        }
        _ => {
            let now = own(&after);
            plan.installs().all(|i| {
                now.get(&canonical(&i.name))
                    .is_some_and(|p| Some(&p.version) == i.to.as_ref())
            }) && plan
                .remove
                .iter()
                .all(|i| !now.contains_key(&canonical(&i.name)))
        }
    };
    // The files themselves are not compared: some wheels list files they do
    // not have, and pip installs those all the same.
    if !as_planned {
        return Err(KernelError::Python(format!(
            "pip ended without an error, but {:?} does not have the planned packages: repair the \
             environment",
            env.name
        )));
    }
    match &plan.kind {
        Kind::Install { requirements } => {
            let named: BTreeSet<_> = requirements
                .iter()
                .map(|r| record::requirement_name(r))
                .collect();
            for i in plan.installs().filter(|i| i.requested) {
                // Chosen as a file: the version is what was asked for.
                if !named.contains(&canonical(&i.name)) {
                    let pin = format!("{}=={}", i.name, i.to.as_deref().unwrap_or_default());
                    record.add_requested(&pin);
                }
            }
            for r in requirements {
                // A checksum belongs to one platform's file.
                record.add_requested(r.split(" --hash=").next().unwrap_or(r).trim());
            }
        }
        Kind::Uninstall => {
            for i in &plan.remove {
                record.remove_requested(&canonical(&i.name));
            }
        }
        Kind::Repair { .. } => {}
    }
    record.change = None;
    record.write(&env.dir)?;
    Ok(done(after, conflicts(env, work.path())))
}

fn changed_meanwhile(env: &str) -> KernelError {
    KernelError::Stale(format!(
        "{env:?} has changed since these changes were planned. Nothing was done; plan them again."
    ))
}

/// The lines of `pip check`. The change is made already, so a check that
/// does not work is no failure of it.
fn conflicts(env: &Checked, work: &Path) -> Vec<String> {
    let mut cmd = pip(env);
    cmd.current_dir(work).arg("check");
    match process::run(cmd, HELPER_LIMIT, "pip check") {
        Ok(out) if out.success() => vec![],
        Ok(out) => out.stdout.lines().map(str::to_string).collect(),
        Err(e) => vec![e.to_string()],
    }
}

/// Copy the plan's files to `to` and let the plan take them from there.
pub(crate) fn fetch_ahead(plan: &mut Plan, to: &Path, ctx: &mut OpCtx) -> KernelResult<()> {
    fs::create_dir_all(to).map_err(|e| KernelError::io(to, e))?;
    fetch(plan, to, ctx)?;
    for i in plan.add.iter_mut().chain(&mut plan.change) {
        i.file = i
            .file
            .as_deref()
            .and_then(Path::file_name)
            .map(|n| to.join(n));
    }
    Ok(())
}

impl EnvStore {
    /// Work out what a change would do. Nothing is changed.
    pub fn plan(
        &self,
        env: &str,
        request: &Request,
        source: &Source,
        ctx: &mut OpCtx,
    ) -> KernelResult<Plan> {
        let _stage = self.use_stage();
        let env = self.readable(env)?;
        let record = EnvRecord::read_or_derive(&env.dir, &env.name, self.protected());
        plan_in(&env, &record, request, source, self.stage(), ctx)
    }

    /// Make a planned change. It is refused when the environment has
    /// changed since, or is in use. It can be stopped until
    /// [`Phase::Installing`].
    pub fn apply(&self, plan: &Plan, ctx: &mut OpCtx) -> KernelResult<Applied> {
        let _stage = self.use_stage();
        let target = self.target(&plan.env)?;
        let record = EnvRecord::read_or_derive(target.dir(), target.name(), self.protected());
        apply_in(target.env(), target.lock(), record, plan, self.stage(), ctx)
    }

    /// Install wheel files, or the packages of a requirements file found in
    /// the given folders, in one go. Returns what was installed.
    pub fn install_offline(
        &self,
        name: &str,
        wheels: &[PathBuf],
        requirements: Option<&Path>,
        find_links: &[PathBuf],
    ) -> KernelResult<String> {
        let mut lines = Vec::new();
        if let Some(r) = requirements {
            if !fs::metadata(r).is_ok_and(|m| m.is_file() && m.len() <= 1024 * 1024) {
                return Err(KernelError::Invalid(format!(
                    "{} is not a requirements file",
                    r.display()
                )));
            }
            let text = fs::read_to_string(r).map_err(|e| KernelError::io(r, e))?;
            lines = normalise_requirements(&text)?
                .lines()
                .map(str::to_string)
                .collect();
        }
        let request = Request::Install {
            requirements: lines,
            wheels: wheels.to_vec(),
            upgrade: false,
        };
        let source = Source::Offline {
            find_links: find_links.to_vec(),
        };
        let mut ctx = OpCtx::default();
        let plan = self.plan(name, &request, &source, &mut ctx)?;
        if plan.is_empty() {
            return Ok("Everything is installed already".into());
        }
        self.apply(&plan, &mut ctx)?;
        let what: Vec<String> = plan
            .installs()
            .map(|i| format!("{} {}", i.name, i.to.as_deref().unwrap_or_default()))
            .collect();
        Ok(format!("Installed {}", what.join(", ")))
    }

    /// Remove one package, in one go.
    pub fn uninstall(&self, name: &str, package: &str) -> KernelResult<()> {
        let request = Request::Uninstall {
            packages: vec![package.to_string()],
        };
        let source = Source::Offline { find_links: vec![] };
        let mut ctx = OpCtx::default();
        let plan = self.plan(name, &request, &source, &mut ctx)?;
        self.apply(&plan, &mut ctx).map(|_| ())
    }

    /// `name==version` lines for the packages installed in the environment
    /// itself (`pip list --format=freeze`, which, unlike `pip freeze`, does
    /// not write the local file paths wheels were installed from).
    pub fn export_requirements(&self, name: &str) -> KernelResult<String> {
        let env = self.readable(name)?;
        let _stage = self.use_stage();
        let work = private_folder(self.stage())?;
        let mut cmd = pip(&env);
        cmd.current_dir(work.path())
            .args(["list", "--local", "--format=freeze"]);
        let out = process::run(cmd, HELPER_LIMIT, "pip list")?;
        if out.success() {
            Ok(out.stdout)
        } else {
            Err(KernelError::Python(out.tail()))
        }
    }
}
