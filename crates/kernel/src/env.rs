//! Python environments for notebooks: virtual environments under the
//! app's data folder, created from a base interpreter with `venv`. Their
//! packages are changed in [`ops`](crate::ops), always offline: packages
//! are installed only from wheel files or folders the user picks
//! (`--no-index`, binary wheels only), and pip's own configuration files
//! are ignored so that no index is ever contacted. Every change takes an
//! [`EnvTarget`], so none can run in the Python that came with the app
//! (ADR-0065), nor in an environment a kernel uses.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, SystemTime};

use parking_lot::Mutex;
use serde::Deserialize;

use crate::error::{KernelError, KernelResult};
use crate::integrity;
use crate::lock::{self, EnvLock, LockState, StageLock};
use crate::ops::{self, OpCtx, Phase, Request, Source};
use crate::python::{self, PythonInfo};
use crate::record::{self, Base, EnvRecord};
use crate::runtime_copy;
use crate::target::{self, Checked, EnvTarget, PROTECTED_MESSAGE, Protected};

const DELETED: &str = ".deleted";

/// What an environment can be used for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EnvState {
    Ready,
    /// It works, but has no ipykernel.
    NoKernel,
    /// The Python it was made from is gone, or is another one now.
    BaseMissing,
    /// It works, but the Python it was made from was updated.
    BaseChanged,
    /// A change did not finish.
    Interrupted,
    /// Someone is changing it now.
    Changing,
    /// Python 3.10 or older.
    TooOld,
    Unusable,
}

#[derive(Debug, Clone)]
pub struct EnvInfo {
    pub name: String,
    pub path: PathBuf,
    /// Set when the environment's interpreter answered.
    pub python: Option<PythonInfo>,
    /// Why it could not be used, when it could not.
    pub problem: Option<String>,
    pub state: EnvState,
    /// A sentence about a state that does not keep it from being used.
    pub hint: Option<String>,
    /// A kernel, here or in the background runtime, runs in it.
    pub in_use: bool,
    /// Its base Python, its note and what was asked for.
    pub record: EnvRecord,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct Package {
    pub name: String,
    pub version: String,
    /// Installed in the environment itself (false: seen from the base Python).
    pub local: bool,
    /// One line about it, in its makers' words.
    #[serde(default)]
    pub summary: String,
    /// The installed packages that need it.
    #[serde(default)]
    pub required_by: Vec<String>,
}

/// A new environment.
#[derive(Debug, Clone, Default)]
pub struct NewEnv {
    pub name: String,
    /// The Python it is made from.
    pub base: PathBuf,
    /// Packages of the base (such as ipykernel) are visible in it.
    pub inherit: bool,
    pub note: String,
    /// The person agreed to a private copy of the bundled Python, where one
    /// is needed ([`KernelError::RuntimeCopyNeeded`]).
    pub copy_runtime: bool,
}

/// How to make an environment anew.
#[derive(Debug, Clone, Default)]
pub struct Rebuild {
    pub base: PathBuf,
    pub inherit: bool,
    /// Every package in the version it has, instead of what was asked for
    /// and whatever that needs now.
    pub same_versions: bool,
    pub copy_runtime: bool,
}

/// An environment made anew, or from another one.
#[derive(Debug, Clone)]
pub struct Recreated {
    pub env: EnvInfo,
    /// The old one, in the list of deleted environments.
    pub replaced: Option<String>,
    /// Packages the old one had of its own that the new one does not have.
    pub left_out: Vec<String>,
}

/// An environment that was moved to `.deleted`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeletedEnv {
    /// Names the entry: [`EnvStore::restore`], [`EnvStore::erase`].
    pub id: String,
    pub name: String,
    pub removed_at: chrono::DateTime<chrono::Utc>,
    pub bytes: u64,
}

pub struct EnvStore {
    root: PathBuf,
    protected: Protected,
    stage: Option<PathBuf>,
}

/// Names become folder names.
pub fn validate_name(name: &str) -> KernelResult<()> {
    let ok = !name.is_empty()
        && name.len() <= 64
        && !name.starts_with(['-', '_', '.'])
        && name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.');
    if ok && name != "." && name != ".." {
        Ok(())
    } else {
        Err(KernelError::Invalid(format!(
            "{name:?} is not a valid environment name: use 1–64 letters, digits, '-', '_' or '.'"
        )))
    }
}

/// [`validate_name`] for a new environment. Names that Windows reserves
/// for devices, or changes by itself, are refused everywhere, so that a
/// notebook's environment can have the same name on every system.
pub fn validate_new_name(name: &str) -> KernelResult<()> {
    validate_name(name)?;
    let stem = name.split('.').next().unwrap_or(name).to_ascii_lowercase();
    let numbered = |prefix: &str| {
        stem.strip_prefix(prefix)
            .is_some_and(|n| n.len() == 1 && n.chars().all(|c| c.is_ascii_digit()))
    };
    let device = matches!(stem.as_str(), "con" | "prn" | "aux" | "nul")
        || numbered("com")
        || numbered("lpt");
    if device || name.ends_with('.') {
        return Err(KernelError::Invalid(format!(
            "{name:?} is not a valid environment name: Windows cannot use it for a folder"
        )));
    }
    Ok(())
}

/// Check a requirements file for an offline install: each line is a
/// package name with optional extras, version specifiers, environment
/// markers and `--hash` options. Anything pip could fetch or build from
/// elsewhere is refused: options (`-r`, `-c`, `-e`, `--find-links`,
/// `--index-url`, `--no-binary`…), URLs, `name @ url` references and paths.
pub fn check_requirements(text: &str) -> KernelResult<()> {
    normalise_requirements(text).map(|_| ())
}

/// The checked requirements of a requirements file, one per line, as the
/// file pip is given: the user's file itself never reaches pip (F17), so
/// pip can only read what was checked here.
///
/// Lines are read the way pip reads them (`pip/_internal/req/req_file.py`),
/// and wherever pip and a simpler reader could disagree the file is
/// refused instead: any line break but `\n` (pip splits with Python's
/// `str.splitlines`, which also breaks at `\r`, `\x0b`, `\x0c`, `\x1c`–`\x1e`,
/// `\x85`, U+2028 and U+2029), any other control character, non-ASCII
/// white space, and a comment that ends in a line continuation. The only
/// option kept is `--hash`; every other one, wherever it is on the line, is
/// refused.
pub fn normalise_requirements(text: &str) -> KernelResult<String> {
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    let bad = |n: usize, why: &str| {
        KernelError::Invalid(format!(
            "requirements line {n}: {why}; only package names with versions can be installed offline"
        ))
    };
    let mut physical = Vec::new();
    for (i, raw) in text.split('\n').enumerate() {
        let line = raw.strip_suffix('\r').unwrap_or(raw);
        let refused = line
            .chars()
            .any(|c| (c.is_control() && c != '\t') || (c.is_whitespace() && !c.is_ascii()));
        if refused {
            return Err(bad(
                i + 1,
                "control characters and line breaks other than a newline are not allowed",
            ));
        }
        physical.push((i + 1, line));
    }
    // pip's join_lines: a line ending in `\` continues on the next one.
    let mut logical: Vec<(usize, String)> = Vec::new();
    let mut open: Option<(usize, String)> = None;
    for (n, line) in physical {
        if line.ends_with('\\') {
            if comment_start(line).is_some() {
                return Err(bad(n, "a comment cannot be continued on the next line"));
            }
            let part = line.trim_matches('\\');
            open.get_or_insert_with(|| (n, String::new()))
                .1
                .push_str(part);
        } else if let Some((first, mut joined)) = open.take() {
            joined.push_str(line);
            logical.push((first, joined));
        } else {
            logical.push((n, line.to_string()));
        }
    }
    logical.extend(open);

    let mut out = String::new();
    for (n, raw) in logical {
        // pip's ignore_comments: `#` at the start or after white space.
        let line = match comment_start(&raw) {
            Some(i) => &raw[..i],
            None => raw.as_str(),
        }
        .trim();
        if line.is_empty() {
            continue;
        }
        // pip's break_args_options: options start at the first word that
        // starts with `-`. Tabs separate words here too, so this finds every
        // option pip would see, and more.
        let option_at = word_starts(line)
            .find(|&i| line[i..].starts_with('-'))
            .unwrap_or(line.len());
        let requirement = line[..option_at].trim();
        let mut hashes = Vec::new();
        let mut words = line[option_at..].split_whitespace();
        while let Some(word) = words.next() {
            let value = match word.strip_prefix("--hash") {
                Some("") => words.next(),
                Some(v) => v.strip_prefix('='),
                None => None,
            };
            let ok = value
                .and_then(|h| h.split_once(':'))
                .is_some_and(|(algo, hex)| {
                    !algo.is_empty()
                        && algo.chars().all(|c| c.is_ascii_alphanumeric())
                        && !hex.is_empty()
                        && hex.chars().all(|c| c.is_ascii_hexdigit())
                });
            match value {
                Some(h) if ok => hashes.push(h),
                _ => return Err(bad(n, "pip options are not allowed")),
            }
        }
        if requirement.is_empty() {
            return Err(bad(n, "pip options are not allowed"));
        }
        if requirement.contains("://") || requirement.contains('@') {
            return Err(bad(n, "addresses and direct references are not allowed"));
        }
        if !requirement.starts_with(|c: char| c.is_ascii_alphanumeric()) {
            return Err(bad(n, "options and paths are not allowed"));
        }
        if !requirement
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || " ._-[],<>=!~;'\"*+()".contains(c))
        {
            return Err(bad(n, "unexpected characters"));
        }
        let lower = requirement.to_ascii_lowercase();
        if [
            ".whl", ".zip", ".tar.gz", ".tgz", ".tar.", ".tbz", ".txz", ".tlz",
        ]
        .iter()
        .any(|e| lower.contains(e))
            || names_an_archive(&lower)
        {
            return Err(bad(
                n,
                "file names are not allowed; choose wheel files instead",
            ));
        }
        out.push_str(requirement);
        for h in hashes {
            out.push_str(" --hash=");
            out.push_str(h);
        }
        out.push('\n');
    }
    Ok(out)
}

/// pip's archive suffixes (`pip._internal.utils.filetypes.ARCHIVE_EXTENSIONS`).
const ARCHIVE_SUFFIXES: [&str; 12] = [
    ".zip",
    ".whl",
    ".tar.bz2",
    ".tbz",
    ".tar.xz",
    ".txz",
    ".tlz",
    ".tar.lz",
    ".tar.lzma",
    ".tar.gz",
    ".tgz",
    ".tar",
];

/// Whether pip would read the (lower-case) requirement as a local archive
/// file: pip's `parse_req_from_line` drops the markers (from the first
/// `;`), strips white space and trailing `[extras]`, and `is_archive_file`
/// then looks at the suffix. Trailing dots and spaces are dropped too,
/// because Windows drops them from file names (`os.path.abspath`).
fn names_an_archive(requirement: &str) -> bool {
    let mut s = requirement.split(';').next().unwrap_or("");
    loop {
        s = s.trim_end_matches(|c: char| c == '.' || c.is_whitespace());
        match (s.strip_suffix(']'), s.rfind('[')) {
            (Some(_), Some(i)) => s = &s[..i],
            _ => break,
        }
    }
    ARCHIVE_SUFFIXES.iter().any(|e| s.ends_with(e))
}

/// Where a pip comment starts: `#` at the start of the line or after
/// white space.
fn comment_start(line: &str) -> Option<usize> {
    let mut prev_space = true;
    for (i, c) in line.char_indices() {
        if c == '#' && prev_space {
            return Some(i);
        }
        prev_space = c.is_whitespace();
    }
    None
}

/// Byte offsets where the words of `line` start.
fn word_starts(line: &str) -> impl Iterator<Item = usize> + '_ {
    let mut prev_space = true;
    line.char_indices().filter_map(move |(i, c)| {
        let start = prev_space && !c.is_whitespace();
        prev_space = c.is_whitespace();
        start.then_some(i)
    })
}

/// What the interpreter of an environment said, for as long as its files
/// have the same times. Only good answers are kept: a Python that lacked
/// something may have got it since.
struct Seen {
    stamp: Stamp,
    interpreter: Option<PathBuf>,
    python: PythonInfo,
}

type Stamp = [Option<SystemTime>; 4];

static SEEN: Mutex<BTreeMap<PathBuf, Seen>> = Mutex::new(BTreeMap::new());

/// How many interpreters are asked at a time.
const PROBES: usize = 4;

fn modified(path: &Path) -> Option<SystemTime> {
    fs::metadata(path).and_then(|m| m.modified()).ok()
}

fn stamp(env: &Path, interpreter: &Path, site_packages: &Path) -> Stamp {
    [
        // Of the program its link leads to: an update replaces it.
        modified(interpreter),
        modified(&env.join("pyvenv.cfg")),
        modified(&env.join(record::RECORD)),
        modified(site_packages),
    ]
}

fn probe_env(env: &Path, interpreter: &Path) -> KernelResult<PythonInfo> {
    let real = fs::canonicalize(interpreter).ok();
    if let Some(seen) = SEEN.lock().get(env)
        && seen.interpreter == real
        && seen.stamp == stamp(env, interpreter, &seen.python.site_packages)
    {
        return Ok(seen.python.clone());
    }
    let python = python::probe(interpreter)?;
    if python.can_run_kernels() {
        let seen = Seen {
            stamp: stamp(env, interpreter, &python.site_packages),
            interpreter: real,
            python: python.clone(),
        };
        SEEN.lock().insert(env.to_path_buf(), seen);
    }
    Ok(python)
}

/// `3.12` of `3.12.16`.
fn minor(version: &str) -> Option<(u32, u32)> {
    let mut parts = version.split('.');
    Some((parts.next()?.parse().ok()?, parts.next()?.parse().ok()?))
}

/// What a new environment is made of.
struct Making {
    base: PathBuf,
    info: PythonInfo,
    inherit: bool,
    note: String,
}

/// Makes `dir`, an empty folder, a virtual environment.
fn run_venv(new: &Making, dir: &Path, ctx: &mut OpCtx) -> KernelResult<()> {
    let mut cmd = Command::new(&new.base);
    cmd.args(["-I", "-B", "-m", "venv"]);
    if new.inherit {
        cmd.arg("--system-site-packages");
    }
    cmd.arg(dir);
    let out = ctx.run(cmd, Duration::from_secs(180), "venv")?;
    if out.success() {
        Ok(())
    } else {
        Err(KernelError::Python(format!(
            "the environment could not be created: {}",
            out.tail()
        )))
    }
}

/// Bytes of the files below `path`. Links count as nothing and are not
/// followed.
pub(crate) fn bytes_below(path: &Path) -> u64 {
    let mut total = 0;
    let mut open = vec![path.to_path_buf()];
    while let Some(p) = open.pop() {
        match fs::symlink_metadata(&p) {
            Ok(m) if m.is_dir() => {
                if let Ok(entries) = fs::read_dir(&p) {
                    open.extend(entries.flatten().map(|e| e.path()));
                }
            }
            Ok(m) if m.is_file() => total += m.len(),
            _ => {}
        }
    }
    total
}

/// The environment's name and the time in the name of a folder in
/// `.deleted`: `<name>-<YYYYmmdd-HHMMSS>`, or that and `-<n>`.
fn deleted_name(id: &str) -> Option<(String, chrono::DateTime<chrono::Utc>)> {
    let parse = |s: &str| {
        let at = s.len().checked_sub(16)?;
        let (name, stamp) = (s.get(..at)?, s.get(at..)?.strip_prefix('-')?);
        let time = chrono::NaiveDateTime::parse_from_str(stamp, "%Y%m%d-%H%M%S").ok()?;
        validate_name(name).ok()?;
        Some((name.to_string(), time.and_utc()))
    };
    parse(id).or_else(|| {
        let (rest, n) = id.rsplit_once('-')?;
        n.parse::<u32>().ok()?;
        parse(rest)
    })
}

/// Name and version of the environment's own packages, read from its
/// files: also when its Python is gone.
fn packages_on_disk(env: &Path) -> Vec<String> {
    let entries = record::site_packages(env).and_then(|d| fs::read_dir(d).ok());
    let mut out: Vec<String> = entries
        .into_iter()
        .flatten()
        .flatten()
        .filter(|e| {
            let name = e.file_name().to_string_lossy().into_owned();
            name.ends_with(".dist-info") && !name.starts_with('~')
        })
        .filter_map(|e| {
            const MAX: u64 = 16 * 1024 * 1024;
            let file = e.path().join("METADATA");
            let bytes = hds_core::fs_guard::read_regular_bounded(&file, MAX).ok()??;
            let text = String::from_utf8_lossy(&bytes);
            let field = |key: &str| {
                text.lines()
                    .take_while(|l| !l.trim().is_empty())
                    .find_map(|l| l.strip_prefix(key)?.strip_prefix(':'))
                    .map(|v| v.trim().to_string())
            };
            Some(format!("{}=={}", field("Name")?, field("Version")?))
        })
        .collect();
    out.sort_by_key(|p| p.to_ascii_lowercase());
    out
}

impl EnvStore {
    /// The environments below `root`. No operation touches the folders in
    /// `protected`.
    pub fn new(root: impl Into<PathBuf>, protected: Protected) -> Self {
        Self {
            root: root.into(),
            protected,
            stage: None,
        }
    }

    /// Where the files of an operation are kept while it runs, in a folder
    /// of its own that is removed afterwards. Without it: the system's
    /// folder for temporary files.
    pub fn with_stage(mut self, dir: impl Into<PathBuf>) -> Self {
        self.stage = Some(dir.into());
        self
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    pub(crate) fn protected(&self) -> &Protected {
        &self.protected
    }

    pub(crate) fn stage(&self) -> Option<&Path> {
        self.stage.as_deref()
    }

    /// For the length of an operation with files in the stage folder. First
    /// the folders of operations that were killed are removed, if nobody
    /// works there.
    pub(crate) fn use_stage(&self) -> Option<StageLock> {
        StageLock::hold(self.stage()?, &self.root)
    }

    pub fn path(&self, name: &str) -> KernelResult<PathBuf> {
        validate_name(name)?;
        Ok(self.root.join(name))
    }

    /// The interpreter that runs the environment's kernels. A folder that is
    /// not a virtual environment of the app has none: its interpreter would
    /// be another Python.
    pub fn interpreter(&self, name: &str) -> KernelResult<PathBuf> {
        let dir = target::check_files(&self.root, name, &self.protected)?;
        // A kernel started with it locks the environment, because this
        // folder is there. Without the folder (it cannot be made) it runs
        // all the same.
        let _ = lock::prepare(&self.root);
        Ok(python::interpreter_in(&dir))
    }

    /// The environment, checked and locked for a change.
    pub fn target(&self, name: &str) -> KernelResult<EnvTarget> {
        EnvTarget::check(&self.root, name, &self.protected)
    }

    /// The environment, checked, to look at.
    pub(crate) fn readable(&self, name: &str) -> KernelResult<Checked> {
        let env = Checked::check(&self.root, name, &self.protected)?;
        lock::check_not_changing(&self.root, name)?;
        Ok(env)
    }

    /// Every environment, with what its interpreter reports.
    pub fn list(&self) -> KernelResult<Vec<EnvInfo>> {
        let mut names = Vec::new();
        let entries = match fs::read_dir(&self.root) {
            Ok(e) => e,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(e) => return Err(KernelError::io(&self.root, e)),
        };
        for entry in entries {
            let entry = entry.map_err(|e| KernelError::io(&self.root, e))?;
            let name = entry.file_name().to_string_lossy().into_owned();
            // A link is listed wherever it leads: it takes the name.
            let is_link = entry.file_type().is_ok_and(|t| t.is_symlink());
            if validate_name(&name).is_ok() && (is_link || entry.path().is_dir()) {
                names.push(name);
            }
        }
        names.sort();
        let next = AtomicUsize::new(0);
        let found = Mutex::new(Vec::with_capacity(names.len()));
        std::thread::scope(|s| {
            for _ in 0..PROBES.min(names.len()) {
                s.spawn(|| {
                    while let Some(name) = names.get(next.fetch_add(1, Ordering::Relaxed)) {
                        let info = self.describe(name);
                        found.lock().push(info);
                    }
                });
            }
        });
        let mut out = found.into_inner();
        out.sort_by(|a: &EnvInfo, b: &EnvInfo| a.name.cmp(&b.name));
        Ok(out)
    }

    fn describe(&self, name: &str) -> EnvInfo {
        let dir = self.root.join(name);
        let mut info = EnvInfo {
            name: name.to_string(),
            path: dir.clone(),
            python: None,
            problem: None,
            state: EnvState::Unusable,
            hint: None,
            in_use: false,
            record: EnvRecord::default(),
        };
        if let Err(e) = target::check_files(&self.root, name, &self.protected) {
            info.problem = Some(e.to_string());
            return info;
        }
        let interpreter = python::interpreter_in(&dir);
        info.record = EnvRecord::read_or_derive(&dir, name, &self.protected);
        let made_with = target::config_value(&dir.join("pyvenv.cfg"), "version")
            .or_else(|| target::config_value(&dir.join("pyvenv.cfg"), "version_info"))
            .unwrap_or_else(|| info.record.base.version.clone());
        let too_old = minor(&made_with).is_some_and(|v| v < (3, 11));
        let probed = if interpreter.is_file() {
            probe_env(&dir, &interpreter)
        } else {
            info.state = EnvState::BaseMissing;
            Err(KernelError::NoPython(format!(
                "its Python at {} is no longer there; recreate the environment",
                info.record.base.path.display()
            )))
        };
        match probed {
            Err(e) => {
                info.problem = Some(e.to_string());
                if too_old {
                    info.state = EnvState::TooOld;
                }
            }
            Ok(p) if minor(&p.version) != minor(&made_with) && minor(&made_with).is_some() => {
                info.state = EnvState::BaseMissing;
                info.problem = Some(format!(
                    "it was made with Python {made_with}, and {} is Python {} now: its packages \
                     are not found; recreate the environment",
                    info.record.base.path.display(),
                    p.version
                ));
                info.python = Some(p);
            }
            Ok(p) => {
                let base = &info.record.base;
                let runtime = self.protected.runtime_of(&interpreter);
                let updated = p.version != base.version
                    || base.runtime.is_some()
                        && runtime.and_then(|r| integrity::id(&r)) != base.runtime;
                if !p.can_run_kernels() {
                    info.state = EnvState::NoKernel;
                    info.hint = Some("install ipykernel to use it for notebooks".into());
                } else if updated && !base.version.is_empty() {
                    info.state = EnvState::BaseChanged;
                    info.hint = Some(format!(
                        "the Python it was made from was updated (from {} to {}); packages it \
                         takes from there may have other versions",
                        base.version, p.version
                    ));
                } else {
                    info.state = EnvState::Ready;
                }
                info.python = Some(p);
            }
        }
        // Looked at after the record was read: a change that has just ended
        // is not taken for one that was interrupted.
        match lock::state(&self.root, name) {
            LockState::Exclusive => {
                info.state = EnvState::Changing;
                info.hint = Some("it is being changed".into());
            }
            held => {
                info.in_use = held == LockState::Shared;
                let interrupted = EnvRecord::read(&dir).is_some_and(|r| r.change.is_some());
                if interrupted && lock::state(&self.root, name) != LockState::Exclusive {
                    info.state = EnvState::Interrupted;
                    info.problem = Some(
                        "its last change did not finish; repair or recreate the environment".into(),
                    );
                }
            }
        }
        info
    }

    /// The Python to make environments from when the person chose `base`,
    /// and what it says.
    fn usable_base(
        &self,
        base: &Path,
        copy_runtime: bool,
        ctx: &mut OpCtx,
    ) -> KernelResult<(PathBuf, PythonInfo)> {
        // A base too old for kernels makes no environment at all.
        let info = python::probe(base)?;
        let mut base = base.to_path_buf();
        // Made from another environment, it would break when that one goes.
        if info.is_venv && info.base_executable.is_file() {
            base = info.base_executable.clone();
        }
        if !info.has_ensurepip {
            let version = minor(&info.version).map_or("3".into(), |(a, b)| format!("{a}.{b}"));
            return Err(KernelError::NoPython(format!(
                "{} cannot make environments: its module ensurepip is missing. On Debian and \
                 Ubuntu it is in the package python{version}-venv",
                base.display()
            )));
        }
        if let Some(runtime) = self.protected.runtime_of(&base)
            && runtime_copy::is_temporary(&runtime)
        {
            let copies = self
                .protected
                .copies()
                .ok_or_else(|| KernelError::Unsupported("there is no place for a copy".into()))?;
            let copy = match runtime_copy::existing(&runtime, copies) {
                Some(copy) => copy,
                None if copy_runtime => runtime_copy::ensure(&runtime, copies, ctx)?,
                None => {
                    return Err(KernelError::RuntimeCopyNeeded {
                        bytes: runtime_copy::bytes(&runtime)?,
                    });
                }
            };
            base = python::interpreter_in(&copy);
        }
        Ok((base, info))
    }

    /// Make the environment's folder and what is in it. `lock` is held.
    fn make(&self, name: &str, new: &Making, ctx: &mut OpCtx) -> KernelResult<()> {
        let dir = self.path(name)?;
        // A private copy of Python is not removed before the environment
        // that needs it is there.
        let _base = lock::for_kernel(&new.base)?;
        ctx.phase(Phase::Creating);
        // Made here, so that whatever is in it is this call's.
        fs::create_dir(&dir).map_err(|e| match e.kind() {
            std::io::ErrorKind::AlreadyExists => {
                KernelError::Exists(format!("environment {name:?}"))
            }
            _ => KernelError::io(&dir, e),
        })?;
        let made = run_venv(new, &dir, ctx).and_then(|()| {
            Checked::check(&self.root, name, &self.protected)?;
            let runtime = self.protected.runtime_of(&new.base);
            let base = Base::of(&new.base, &new.info.version, runtime.as_deref());
            EnvRecord::new(name, &new.note, base, new.inherit).write(&dir)
        });
        if made.is_err() {
            // Leave no half-made folder behind.
            let _ = fs::remove_dir_all(&dir);
        }
        made
    }

    /// A new virtual environment from `base`. With `inherit`, packages of
    /// the base interpreter (such as ipykernel) are visible in it.
    pub fn create(&self, name: &str, base: &Path, inherit: bool) -> KernelResult<EnvInfo> {
        let new = NewEnv {
            name: name.to_string(),
            base: base.to_path_buf(),
            inherit,
            ..Default::default()
        };
        self.create_with(&new, &mut OpCtx::default())
    }

    /// A new, empty virtual environment.
    pub fn create_with(&self, new: &NewEnv, ctx: &mut OpCtx) -> KernelResult<EnvInfo> {
        self.check_free(&new.name)?;
        let (base, info) = self.usable_base(&new.base, new.copy_runtime, ctx)?;
        let making = Making {
            base,
            info,
            inherit: new.inherit,
            note: new.note.clone(),
        };
        let lock = EnvLock::exclusive(&self.root, &new.name)?;
        self.make(&new.name, &making, ctx)?;
        drop(lock);
        Ok(self.describe(&new.name))
    }

    /// Whether a new environment may have this name.
    fn check_free(&self, name: &str) -> KernelResult<()> {
        validate_new_name(name)?;
        let dir = self.path(name)?;
        // Also a link that leads nowhere: `venv` would follow it.
        if fs::symlink_metadata(&dir).is_ok() {
            return Err(KernelError::Exists(format!("environment {name:?}")));
        }
        self.check_root()
    }

    fn check_root(&self) -> KernelResult<()> {
        if self.protected.contains(&self.root) {
            return Err(KernelError::Protected(PROTECTED_MESSAGE.into()));
        }
        Ok(())
    }

    /// Find and check the files for a new environment before anything is
    /// made or moved: in a trial environment below `stage`.
    fn prepare(
        &self,
        new: &Making,
        requirements: Vec<String>,
        source: &Source,
        stage: &Path,
        ctx: &mut OpCtx,
    ) -> KernelResult<Option<ops::Plan>> {
        if requirements.is_empty() {
            return Ok(None);
        }
        let dir = stage.join("trial");
        ctx.phase(Phase::Creating);
        fs::create_dir(&dir).map_err(|e| KernelError::io(&dir, e))?;
        run_venv(new, &dir, ctx)?;
        let trial = Checked {
            name: "trial".into(),
            python: python::interpreter_in(&dir),
            dir,
        };
        let request = Request::Install {
            requirements,
            wheels: vec![],
            upgrade: false,
        };
        let record = EnvRecord::default();
        let mut plan = ops::plan_in(&trial, &record, &request, source, Some(stage), ctx)?;
        ops::fetch_ahead(&mut plan, &stage.join("wheels"), ctx)?;
        Ok(Some(plan))
    }

    /// Make the environment with the packages of `plan`; `lock` is held.
    /// When anything fails, nothing of it is left.
    fn make_with(
        &self,
        name: &str,
        new: &Making,
        requested: &[String],
        plan: Option<ops::Plan>,
        lock: &EnvLock,
        ctx: &mut OpCtx,
    ) -> KernelResult<()> {
        self.make(name, new, ctx)?;
        let dir = self.path(name)?;
        let fill = || -> KernelResult<()> {
            if let Some(mut plan) = plan {
                let env = Checked::check(&self.root, name, &self.protected)?;
                plan.env = name.to_string();
                let record = EnvRecord::read_or_derive(&dir, name, &self.protected);
                ops::apply_in(&env, lock, record, &plan, self.stage(), ctx)?;
            }
            let mut record = EnvRecord::read_or_derive(&dir, name, &self.protected);
            record.requested = requested.to_vec();
            record.write(&dir)
        };
        fill().inspect_err(|_| {
            let _ = fs::remove_dir_all(&dir);
        })
    }

    /// What a new environment is to have, from the packages of an old one.
    fn wanted(record: &EnvRecord, own: &[String], same_versions: bool) -> Vec<String> {
        if !same_versions {
            return record.requested.clone();
        }
        let asked: Vec<String> = record
            .requested
            .iter()
            .map(|r| record::requirement_name(r))
            .collect();
        own.iter()
            .filter(|p| {
                let name = record::requirement_name(p);
                name != "pip" && (!record::is_seed(&name) || asked.contains(&name))
            })
            .cloned()
            .collect()
    }

    fn left_out(&self, name: &str, own: &[String]) -> Vec<String> {
        let now: Vec<String> = packages_on_disk(&self.root.join(name))
            .iter()
            .map(|p| record::requirement_name(p))
            .collect();
        own.iter()
            .filter(|p| {
                let name = record::requirement_name(p);
                !record::is_seed(&name) && !now.contains(&name)
            })
            .cloned()
            .collect()
    }

    /// Make the environment anew, for another Python or because it does not
    /// work any more. The packages are found and checked first; then the
    /// old one is moved to `.deleted`, and comes back when the new one
    /// cannot be made.
    pub fn recreate(
        &self,
        name: &str,
        how: &Rebuild,
        source: &Source,
        ctx: &mut OpCtx,
    ) -> KernelResult<Recreated> {
        let dir = self.path(name)?;
        self.check_root()?;
        // A link, or something that is no folder, holds no environment.
        if !fs::symlink_metadata(&dir).is_ok_and(|m| m.is_dir()) {
            return Err(KernelError::NotFound(format!("environment {name:?}")));
        }
        let (base, info) = self.usable_base(&how.base, how.copy_runtime, ctx)?;
        let _stage = self.use_stage();
        let lock = EnvLock::exclusive(&self.root, name)?;
        let _deleted = self.lock_deleted(false)?;
        let old = EnvRecord::read_or_derive(&dir, name, &self.protected);
        let own = match &old.change {
            Some(change) => change.before.clone(),
            None => packages_on_disk(&dir),
        };
        let stage = ops::private_folder(self.stage())?;
        let new = Making {
            base,
            info,
            inherit: how.inherit,
            note: old.note.clone(),
        };
        let wanted = Self::wanted(&old, &own, how.same_versions);
        let plan = self.prepare(&new, wanted, source, stage.path(), ctx)?;
        ctx.check()?;
        let aside = self.move_aside(name)?;
        if let Err(e) = self.make_with(name, &new, &old.requested, plan, &lock, ctx) {
            fs::rename(&aside, &dir).map_err(|back| {
                KernelError::Python(format!(
                    "{e}. The old environment could not be moved back ({back}): it is in {}, and \
                     can be restored from the deleted environments",
                    aside.display()
                ))
            })?;
            return Err(e);
        }
        drop(lock);
        Ok(Recreated {
            env: self.describe(name),
            replaced: aside.file_name().map(|n| n.to_string_lossy().into_owned()),
            left_out: self.left_out(name, &own),
        })
    }

    /// A new environment `to` with the same Python and the same versions of
    /// the same packages as `from`.
    pub fn duplicate(
        &self,
        from: &str,
        to: &str,
        source: &Source,
        ctx: &mut OpCtx,
    ) -> KernelResult<Recreated> {
        self.check_free(to)?;
        let dir = target::check_files(&self.root, from, &self.protected)?;
        // Kernels may go on using it; nobody changes it meanwhile.
        let _from = EnvLock::shared(&self.root, from)?;
        let old = EnvRecord::read_or_derive(&dir, from, &self.protected);
        if old.change.is_some() {
            return Err(KernelError::Invalid(format!(
                "the last change of {from:?} did not finish: repair or recreate it first"
            )));
        }
        let (base, info) = self.usable_base(&python::interpreter_in(&dir), false, ctx)?;
        let own = packages_on_disk(&dir);
        let _stage = self.use_stage();
        let stage = ops::private_folder(self.stage())?;
        let new = Making {
            base,
            info,
            inherit: old.inherit,
            note: old.note.clone(),
        };
        let wanted = Self::wanted(&old, &own, true);
        let plan = self.prepare(&new, wanted, source, stage.path(), ctx)?;
        let lock = EnvLock::exclusive(&self.root, to)?;
        self.make_with(to, &new, &old.requested, plan, &lock, ctx)?;
        drop(lock);
        Ok(Recreated {
            env: self.describe(to),
            replaced: None,
            left_out: self.left_out(to, &own),
        })
    }

    /// Every package a kernel of the environment sees.
    pub fn packages(&self, name: &str) -> KernelResult<Vec<Package>> {
        let env = self.readable(name)?;
        ops::list_packages(&env.python)
    }

    /// Change the environment's note. Kernels may go on using it.
    pub fn set_note(&self, name: &str, note: &str) -> KernelResult<()> {
        self.change_record(name, |r| r.note = note.trim().to_string())
    }

    /// The person has seen that the base Python was updated
    /// ([`EnvState::BaseChanged`]).
    pub fn accept_base(&self, name: &str) -> KernelResult<()> {
        let dir = target::check_files(&self.root, name, &self.protected)?;
        let interpreter = python::interpreter_in(&dir);
        let version = python::probe(&interpreter)?.version;
        let runtime = self.protected.runtime_of(&interpreter);
        self.change_record(name, |r| {
            r.base.version = version;
            r.base.runtime = runtime.and_then(|d| integrity::id(&d));
        })
    }

    fn change_record(&self, name: &str, edit: impl FnOnce(&mut EnvRecord)) -> KernelResult<()> {
        let dir = target::check_files(&self.root, name, &self.protected)?;
        let _lock = EnvLock::shared(&self.root, name)?;
        let mut record = EnvRecord::read_or_derive(&dir, name, &self.protected);
        edit(&mut record);
        record.write(&dir)
    }

    /// Move the environment to `.deleted/` instead of erasing it. A broken
    /// one, or a link, can be moved away too: only the folder's entry (the
    /// link itself) moves, and nothing inside it changes.
    pub fn retire(&self, name: &str) -> KernelResult<PathBuf> {
        let dir = self.path(name)?;
        if !dir.is_dir() && !dir.is_symlink() {
            return Err(KernelError::NotFound(format!("environment {name:?}")));
        }
        self.check_root()?;
        let _lock = EnvLock::exclusive(&self.root, name)?;
        self.move_aside(name)
    }

    fn move_aside(&self, name: &str) -> KernelResult<PathBuf> {
        let dir = self.path(name)?;
        let bin = self.root.join(DELETED);
        fs::create_dir_all(&bin).map_err(|e| KernelError::io(&bin, e))?;
        let stamp = chrono::Utc::now().format("%Y%m%d-%H%M%S");
        let mut dest = bin.join(format!("{name}-{stamp}"));
        let mut n = 1;
        while fs::symlink_metadata(&dest).is_ok() {
            n += 1;
            dest = bin.join(format!("{name}-{stamp}-{n}"));
        }
        fs::rename(&dir, &dest).map_err(|e| KernelError::io(&dir, e))?;
        Ok(dest)
    }

    /// For what is in `.deleted`: `only` one may restore or erase, while
    /// others count on what they moved there.
    fn lock_deleted(&self, only: bool) -> KernelResult<EnvLock> {
        if only {
            EnvLock::exclusive(&self.root, DELETED)
        } else {
            EnvLock::shared(&self.root, DELETED)
        }
        .map_err(|e| match e {
            KernelError::Busy(_) => KernelError::Busy(
                "the deleted environments are being changed; try again when that has finished."
                    .into(),
            ),
            other => other,
        })
    }

    /// The environments that were moved to `.deleted`, the latest first.
    pub fn deleted(&self) -> KernelResult<Vec<DeletedEnv>> {
        let bin = self.root.join(DELETED);
        let entries = match fs::read_dir(&bin) {
            Ok(e) => e,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(e) => return Err(KernelError::io(&bin, e)),
        };
        let mut out = Vec::new();
        for entry in entries {
            let entry = entry.map_err(|e| KernelError::io(&bin, e))?;
            let id = entry.file_name().to_string_lossy().into_owned();
            // Only what the app put there.
            if let Some((name, removed_at)) = deleted_name(&id) {
                out.push(DeletedEnv {
                    bytes: bytes_below(&entry.path()),
                    id,
                    name,
                    removed_at,
                });
            }
        }
        out.sort_by(|a, b| b.removed_at.cmp(&a.removed_at).then(a.id.cmp(&b.id)));
        Ok(out)
    }

    /// The name and folder of an entry of `.deleted`.
    fn deleted_entry(&self, id: &str) -> KernelResult<(String, PathBuf)> {
        let missing = || KernelError::NotFound(format!("deleted environment {id:?}"));
        // Such a name has no separator and no `..`: it is directly in the
        // folder.
        let (name, _) = deleted_name(id).ok_or_else(missing)?;
        self.check_root()?;
        let bin = self.root.join(DELETED);
        if !fs::symlink_metadata(&bin).is_ok_and(|m| m.is_dir()) {
            return Err(missing());
        }
        let path = bin.join(id);
        fs::symlink_metadata(&path).map_err(|_| missing())?;
        Ok((name, path))
    }

    /// Bring a deleted environment back under its name, at its old place,
    /// where it works as before.
    pub fn restore(&self, id: &str) -> KernelResult<EnvInfo> {
        let (name, path) = self.deleted_entry(id)?;
        let _deleted = self.lock_deleted(true)?;
        let lock = EnvLock::exclusive(&self.root, &name)?;
        let dir = self.path(&name)?;
        if fs::symlink_metadata(&dir).is_ok() {
            return Err(KernelError::Exists(format!("environment {name:?}")));
        }
        fs::rename(&path, &dir).map_err(|e| KernelError::io(&path, e))?;
        drop(lock);
        Ok(self.describe(&name))
    }

    /// Delete one deleted environment for good. `typed_name` is its name as
    /// the person typed it. A link is removed, not what it leads to.
    /// Returns the bytes that are free now.
    pub fn erase(&self, id: &str, typed_name: &str) -> KernelResult<u64> {
        let (name, path) = self.deleted_entry(id)?;
        if typed_name.trim() != name {
            return Err(KernelError::Invalid(format!(
                "type {name:?} to delete it for good"
            )));
        }
        let _deleted = self.lock_deleted(true)?;
        let bytes = bytes_below(&path);
        let is_dir = fs::symlink_metadata(&path).is_ok_and(|m| m.is_dir());
        if is_dir {
            fs::remove_dir_all(&path)
        } else {
            fs::remove_file(&path)
        }
        .map_err(|e| KernelError::io(&path, e))?;
        Ok(bytes)
    }

    /// The private copies of the bundled Python, and which environments
    /// need them.
    pub fn runtime_copies(&self) -> KernelResult<Vec<runtime_copy::RuntimeCopy>> {
        let Some(copies) = self.protected.copies() else {
            return Ok(Vec::new());
        };
        let mut environments = Vec::new();
        for folder in [self.root.clone(), self.root.join(DELETED)] {
            let entries = match fs::read_dir(&folder) {
                Ok(e) => e,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
                // They may need a copy that would look unused.
                Err(e) => return Err(KernelError::io(&folder, e)),
            };
            for e in entries {
                let e = e.map_err(|e| KernelError::io(&folder, e))?;
                environments.push((e.file_name().to_string_lossy().into_owned(), e.path()));
            }
        }
        runtime_copy::list(copies, &environments, &self.protected)
    }

    /// Delete a private copy of the bundled Python that no environment
    /// needs. Returns the bytes that are free now.
    pub fn remove_runtime_copy(&self, id: &str) -> KernelResult<u64> {
        let find = || {
            self.runtime_copies()?
                .into_iter()
                .find(|c| c.id == id)
                .ok_or_else(|| KernelError::NotFound(format!("the copy {id:?} of Python")))
        };
        let _lock = runtime_copy::lock_one(&find()?.path)?;
        // Who needs it may have changed before the lock was taken.
        let copy = find()?;
        if !copy.used_by.is_empty() {
            return Err(KernelError::Busy(format!(
                "environments still need this Python: {}",
                copy.used_by.join(", ")
            )));
        }
        runtime_copy::remove(&copy)?;
        Ok(copy.bytes)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn a_runtime_copy_in_use_is_not_removed() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().expect("tempdir");
        let copy = dir.path().join("runtimes/python/0a1b");
        let python = copy.join("bin/python3");
        fs::create_dir_all(copy.join("bin")).expect("bin");
        fs::write(&python, "").expect("python");
        let envs = dir.path().join("python-envs");
        fs::create_dir_all(envs.join("etl")).expect("env");
        let home = format!("home = {}\n", copy.join("bin").display());
        fs::write(envs.join("etl/pyvenv.cfg"), home).expect("cfg");
        let store = EnvStore::new(&envs, Protected::new(None, dir.path()));

        // Who needs it cannot be seen.
        fs::set_permissions(&envs, fs::Permissions::from_mode(0o000)).expect("mode");
        let hidden = store.remove_runtime_copy("0a1b");
        fs::set_permissions(&envs, fs::Permissions::from_mode(0o700)).expect("mode");
        hidden.expect_err("the environments cannot be read");
        assert!(python.is_file());

        // A kernel, or an environment being made, runs on the copy itself.
        fs::remove_dir_all(envs.join("etl")).expect("rm");
        lock::prepare(&dir.path().join("runtimes/python")).expect("locks");
        let lease = lock::for_kernel(&python).expect("lock");
        let e = store.remove_runtime_copy("0a1b").expect_err("in use");
        assert!(matches!(e, KernelError::Busy(_)), "{e:?}");
        assert!(python.is_file());
        drop(lease);
        store.remove_runtime_copy("0a1b").expect("free");
        assert!(!copy.exists());
    }

    #[test]
    fn names_are_plain_folder_names() {
        for ok in ["analysis", "py3.12", "team-env_2"] {
            assert!(validate_name(ok).is_ok(), "{ok}");
        }
        for new in ["con", "NUL.txt", "com1", "lpt9.old", "etl."] {
            assert!(validate_name(new).is_ok(), "{new} may exist already");
            assert!(validate_new_name(new).is_err(), "{new}");
        }
        for ok in ["console", "com", "com10", "etl.v2"] {
            assert!(validate_new_name(ok).is_ok(), "{ok}");
        }
        for bad in [
            "",
            ".",
            "..",
            ".hidden",
            "-x",
            "a/b",
            "a\\b",
            "a b",
            &"x".repeat(65),
        ] {
            assert!(validate_name(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn deleted_folders_say_what_they_were() {
        let name = |id: &str| deleted_name(id).map(|(n, t)| (n, t.to_rfc3339()));
        let at = "2026-12-25T10:11:12+00:00".to_string();
        assert_eq!(
            name("etl-20261225-101112"),
            Some(("etl".into(), at.clone()))
        );
        assert_eq!(name("a-b-20261225-101112-2"), Some(("a-b".into(), at)));
        for other in [
            "etl",
            "etl-2026",
            "-20261225-101112",
            "a/b-20261225-101112",
            "..",
            "é",
        ] {
            assert_eq!(name(other), None, "{other}");
        }
    }

    #[test]
    fn listing_a_missing_root_is_empty() {
        let dir = tempfile::tempdir().expect("tempdir");
        let s = EnvStore::new(dir.path().join("none"), Protected::default());
        assert!(s.list().expect("list").is_empty());
        assert!(s.interpreter("x").is_err());
        assert!(s.retire("x").is_err());
    }

    /// Security review (F17, archive names): pip resolves local paths
    /// against its working folder, so it never runs in the app's own
    /// (a project folder, or the home folder), but in an empty private one.
    #[cfg(unix)]
    #[test]
    fn pip_runs_in_an_empty_private_folder() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().expect("tempdir");
        let store = EnvStore::new(dir.path().join("envs"), Protected::default());
        let env = dir.path().join("envs").join("work");
        let bin = env.join("bin");
        fs::create_dir_all(&bin).expect("bin");
        fs::write(env.join("pyvenv.cfg"), "home = /usr/bin\n").expect("cfg");
        // A stand-in interpreter that says it is the environment's own, that
        // it has no packages, that no wheel is refused, and that nothing is
        // to be installed. As pip
        // it records where it was started (GNU stat, or the one of macOS).
        let record = dir.path().join("record");
        let places = serde_json::json!({
            "prefix": env,
            "base_prefix": "/usr",
            "installs": [env.join("lib"), env.join("bin"), env],
        });
        let fake = bin.join("python3");
        fs::write(
            &fake,
            format!(
                "#!/bin/sh\ncase \"$*\" in *' -m pip '*) ;; \
                 *'# hds: scan'*) echo '{{\"refused\":[],\"left_out\":[]}}' > \"$6\"; exit;; \
                 *'# hds: '*) echo '[]'; exit;; \
                 *) echo '{places}'; exit;; esac\n\
                 {{ pwd -P; ls -A; stat -c %a . 2>/dev/null || stat -f %Lp .; }} > '{}'\necho done\n",
                record.display()
            ),
        )
        .expect("fake");
        fs::set_permissions(&fake, fs::Permissions::from_mode(0o755)).expect("chmod");
        let req = dir.path().join("requirements.txt");
        fs::write(&req, "pandas==2.2.3\n").expect("req");
        store
            .install_offline("work", &[], Some(&req), &[])
            .expect("install");
        let seen = fs::read_to_string(&record).expect("record");
        let mut lines = seen.lines();
        let cwd = PathBuf::from(lines.next().expect("pwd"));
        let app_cwd = std::env::current_dir()
            .and_then(|d| d.canonicalize())
            .expect("cwd");
        assert_ne!(cwd, app_cwd, "pip ran in the app's working folder");
        assert_eq!(
            lines.next(),
            Some("700"),
            "not an empty private folder: {seen}"
        );
        assert_eq!(lines.next(), None, "not empty: {seen}");
        assert!(!cwd.exists(), "the folder is removed after pip");
    }
}

#[cfg(test)]
mod requirement_tests {
    use super::check_requirements;

    /// Security review 2026-12-20 (HDS-072): a requirements file from a
    /// shared project must not make an "offline" install fetch or build.
    #[test]
    fn requirements_name_packages_only() {
        let ok = "# data stack\n\
                  pandas==2.2.3\n\
                  pyarrow >= 15, < 20  # columnar\n\
                  requests[socks]~=2.32 ; python_version >= \"3.9\"\n\
                  numpy==2.1.0 --hash=sha256:0123abcd\n\
                  scipy \\\n  ==1.14\n\n";
        check_requirements(ok).expect("plain requirements");
        for bad in [
            "--find-links https://example.com/wheels\npandas",
            "-r https://example.com/more.txt",
            "-e git+https://example.com/x.git#egg=x",
            "--index-url https://pypi.example/simple",
            "--extra-index-url https://pypi.example/simple",
            "--no-binary :all:\npandas",
            "pkg @ https://example.com/pkg-1.0.whl",
            "pkg@file:///tmp/pkg.whl",
            "https://example.com/pkg-1.0.tar.gz",
            "./local/pkg",
            "/abs/path/pkg-1.0-py3-none-any.whl",
            "pkg-1.0-py3-none-any.whl",
            "pandas --trusted-host example.com",
            "pandas==1.0 --hash=sha256:zz",
        ] {
            assert!(check_requirements(bad).is_err(), "accepted {bad:?}");
        }
    }

    /// Security scan 2026-12-22 (F17): pip splits, joins and strips lines
    /// differently from a naive reader, so options were smuggled past the
    /// check into the file pip was given.
    #[test]
    fn requirements_are_read_the_way_pip_reads_them() {
        for bad in [
            // pip does not join a comment line that ends in a backslash.
            "# deps \\\n--find-links vendor\npandas==2.2.3",
            "  # deps \\\n-r more.txt",
            // A comment continued on the next line is refused: pip and a
            // reader could disagree on where it ends.
            "pandas==2.2.3  # pinned \\\nnumpy",
            // pip splits lines with str.splitlines().
            "pandas==2.2.3  # pinned\x0c--find-links vendor",
            "pandas==2.2.3  # pinned\r--find-links vendor",
            "pandas==2.2.3  # pinned\x0b--find-links vendor",
            "pandas==2.2.3  # pinned\x1c--find-links vendor",
            "pandas==2.2.3  # pinned\x1d-r more.txt",
            "pandas==2.2.3  # pinned\x1e-e .",
            "pandas==2.2.3  # pinned\u{85}--find-links vendor",
            "pandas==2.2.3  # pinned\u{2028}--find-links vendor",
            "pandas==2.2.3  # pinned\u{2029}--find-links vendor",
            // Short options after a requirement are options to pip.
            "pandas -r more.txt",
            "pandas -c constraints.txt",
            "pandas -e .",
            "pandas\t--find-links vendor",
            "pandas==2.2 --hash=sha256:00 -r more.txt",
            // Any other option, even ones that look harmless.
            "pandas --config-settings=x=y",
            "pandas --global-option=x",
            "--pre\npandas",
            "--only-binary :all:\npandas",
            "--prefer-binary\npandas",
            "--require-hashes\npandas",
            // Environment variables are expanded by pip.
            "pandas==${VERSION}",
            "${PIP_REQ}",
            // NUL and other control characters.
            "pandas\0",
            "pandas==2.2 # x\x07",
        ] {
            assert!(check_requirements(bad).is_err(), "accepted {bad:?}");
        }
    }

    /// Security review (F17, archive names): pip reads a requirement whose
    /// name ends in any of its archive suffixes as a local file and builds
    /// it, so every one of them is refused, whatever the letter case and
    /// with extras, markers or trailing dots (Windows drops those).
    #[test]
    fn requirements_named_like_archives_are_refused() {
        for bad in [
            "evil.tar",
            "evil.tar.bz2",
            "evil.tbz",
            "evil.tar.xz",
            "evil.txz",
            "evil.tlz",
            "evil.tar.lz",
            "evil.tar.lzma",
            "evil.tar.gz",
            "evil.tgz",
            "evil.zip",
            "evil.whl",
            "EVIL.TAR.BZ2",
            "evil.Tar",
            "evil.tar[extra]",
            "evil.tar.bz2 [a,b]",
            "evil.tar ; python_version >= \"3\"",
            "evil.tar;python_version>=\"3\"",
            "evil.tar.",
            "evil.tar. .",
            "evil.tar[x].",
            "evil.tar.bz2 --hash=sha256:00",
        ] {
            assert!(check_requirements(bad).is_err(), "accepted {bad:?}");
        }
        // Real package names that only look a little like archives.
        for ok in [
            "backports.tarfile==1.2.0",
            "tarsafe",
            "tar==1.0",
            "py-tar",
            "zipp>=3.20",
            "vendor",
            "tlz",
        ] {
            check_requirements(ok).unwrap_or_else(|e| panic!("refused {ok:?}: {e}"));
        }
    }

    /// What pip is given is a fresh file of the checked requirements only:
    /// comments, continuations and spacing are gone, `--hash` is kept.
    #[test]
    fn pip_is_given_only_the_checked_requirements() {
        let text = "\u{feff}# data stack\r\n\
                    pandas==2.2.3   # pinned\n\
                    numpy \\\n  ==2.1.0 \\\n  --hash=sha256:0123abcd \\\n  --hash sha256:ef01\n\
                    \n\
                    requests[socks]~=2.32 ; python_version >= \"3.9\"\n";
        assert_eq!(
            super::normalise_requirements(text).expect("normalise"),
            "pandas==2.2.3\n\
             numpy   ==2.1.0 --hash=sha256:0123abcd --hash=sha256:ef01\n\
             requests[socks]~=2.32 ; python_version >= \"3.9\"\n"
        );
    }
}
