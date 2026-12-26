//! Notebooks: `.ipynb` files in the project's `notebooks/` folder with
//! trust (D13), Jupyter kernels, cell runs streamed to the UI, SQL cells run
//! in a warehouse, and the requests of the `hds` Python SDK. The kernel work
//! is `hds_kernel`; interpreters and environments are in `python.rs`.

use std::collections::HashMap;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, ensure, Context, Result};
use hds_file_engine::sql_refs::{read_refs, Relation, SqlDialect, SqlRefs};
use hds_governance::catalog::keys;
use hds_governance::lineage::Direction;
use hds_kernel::sdk::{self, SdkRequest};
use hds_kernel::{
    python, CellType, ExecStatus, ExecuteHandler, Kernel, KernelError, KernelSpec, Notebook,
    Output, OutputCollector, TrustStore,
};
use hds_warehouse::{ExportSource, FileFormat, LoadMode, LoadRequest, LoadSource};
use parking_lot::Mutex;
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};

use crate::api::lineage;
use crate::api::warehouse::open_warehouse;
use crate::frb_generated::StreamSink;
use crate::state;

const NOTEBOOKS: &str = "notebooks";
const HISTORY: &str = ".history";
/// Rows of a SQL cell kept in the notebook.
const SQL_CELL_ROWS: usize = 1000;
/// Rows of a SQL cell shown as text.
const SQL_TEXT_ROWS: usize = 50;
/// Outputs are sent to the UI at most this often while a cell runs.
const EMIT_EVERY: Duration = Duration::from_millis(100);

// ---- DTOs -------------------------------------------------------------------------------

pub struct NotebookSummaryDto {
    /// Relative to the project, e.g. `notebooks/clean.ipynb`.
    pub path: String,
    pub name: String,
    pub cells: u32,
    pub modified: String,
    /// The environment its kernel uses, as in the file.
    pub environment: Option<String>,
    pub error: Option<String>,
}

pub struct NotebookCellDto {
    pub id: String,
    /// `code`, `sql`, `markdown` or `raw`.
    pub cell_type: String,
    pub source: String,
    pub execution_count: Option<i64>,
    /// The nbformat outputs, as a JSON array.
    pub outputs_json: String,
    /// The cell's metadata, as a JSON object, kept as it was.
    pub metadata_json: String,
    /// Whether the source differs from what last ran: compared with the
    /// hash in the cell's metadata (`hds.run.source_sha256`, which the
    /// editor writes from [`CellEventDto::source_hash`]) or in a SQL cell's
    /// result. `None` when there is none, as after a run in Jupyter. Ignored
    /// when saving.
    pub edited_since_run: Option<bool>,
}

pub struct NotebookDocDto {
    pub path: String,
    pub cells: Vec<NotebookCellDto>,
    /// The notebook's metadata, as a JSON object.
    pub metadata_json: String,
    /// The code may run: the app made it, or the user trusted it after review.
    pub trusted: bool,
    /// The warehouse SQL cells and `hds` calls use (`metadata.hds.warehouse`).
    pub warehouse: Option<String>,
    /// The environment its kernel uses (`metadata.hds.environment`).
    pub environment: Option<String>,
    /// The code fingerprint of the notebook as the app last read or wrote
    /// it for this editor (open, create, import, save). The editor sends it
    /// back with each save: a save keeps trust only when it is the trusted
    /// file's fingerprint (F16), so content the editor holds from an
    /// untrusted version is never trusted by saving it.
    pub fingerprint: String,
}

/// What a save did.
pub struct NotebookSavedDto {
    /// The saved notebook may run.
    pub trusted: bool,
    /// The saved notebook's code fingerprint: the editor's
    /// [`NotebookDocDto::fingerprint`] from now on.
    pub fingerprint: String,
    /// Nothing was saved: the file is not the version the editor started
    /// from (a Git pull, Jupyter). The other fields are the editor's own,
    /// unchanged. Open it again, or save with `overwrite`.
    pub conflict: bool,
}

pub struct KernelDto {
    pub id: i64,
    pub notebook: String,
    pub environment: Option<String>,
    pub python: String,
    pub python_version: String,
    pub pid: i64,
}

pub struct CellEventDto {
    /// `outputs` (the cell's outputs so far), `input` (the cell waits for
    /// `kernel_input_reply`) or `done`.
    pub kind: String,
    pub outputs_json: Option<String>,
    pub prompt: Option<String>,
    pub password: bool,
    /// For `done`: `ok`, `error` or `aborted`.
    pub status: Option<String>,
    pub execution_count: Option<i64>,
    pub elapsed_ms: Option<i64>,
    /// For `done`: values recorded with `hds.output`, as a JSON object.
    pub run_outputs_json: Option<String>,
    /// For `done`: why the run stopped, when the kernel failed.
    pub message: Option<String>,
    /// For `done`: the SHA-256 of the source that ran, for the cell's
    /// metadata (see [`NotebookCellDto::edited_since_run`]).
    pub source_hash: Option<String>,
}

pub struct SqlCellResultDto {
    pub outputs_json: String,
    pub ok: bool,
    pub elapsed_ms: i64,
}

// ---- notebook files -----------------------------------------------------------------------

pub(crate) fn project_root() -> Result<PathBuf> {
    let st = state::get()?;
    let guard = st.project.lock();
    let p = guard
        .as_ref()
        .context("open or create a project to keep notebooks")?;
    Ok(p.root().to_path_buf())
}

fn trust_store() -> Result<TrustStore> {
    Ok(TrustStore::new(
        state::get()?.paths.trusted_notebooks_file(),
    ))
}

/// A project-relative notebook path, checked to stay inside `notebooks/`.
/// No component below the project folder may be a symbolic link (or
/// junction): a linked `notebooks/` would have creates, saves and imports
/// write outside the project (C79), and a linked notebook would run in the
/// link's folder with the trust of its target (F29).
fn resolve(rel: &str) -> Result<PathBuf> {
    let p = Path::new(rel);
    let ok = p.extension().is_some_and(|e| e == "ipynb")
        && p.components().next() == Some(Component::Normal(NOTEBOOKS.as_ref()))
        && p.components().all(|c| matches!(c, Component::Normal(_)))
        && !p.components().any(|c| c.as_os_str() == HISTORY);
    ensure!(ok, "{rel:?} is not a notebook in this project");
    let root = project_root()?;
    let path = root.join(p);
    hds_core::fs_guard::check_within(&root, &path).map_err(|e| anyhow!("{rel}: {e}"))?;
    Ok(path)
}

fn relative(root: &Path, p: &Path) -> String {
    p.strip_prefix(root)
        .unwrap_or(p)
        .components()
        .map(|c| c.as_os_str().to_string_lossy().into_owned())
        .collect::<Vec<_>>()
        .join("/")
}

fn validate_notebook_name(name: &str) -> Result<()> {
    let ok = !name.is_empty()
        && name.chars().count() <= 100
        && !name.starts_with(['.', '-', ' '])
        && name
            .chars()
            .all(|c| c.is_alphanumeric() || " -_.".contains(c));
    ensure!(
        ok,
        "{name:?} is not a valid notebook name: use letters, digits, spaces, '-', '_' or '.'"
    );
    Ok(())
}

pub fn notebooks_list() -> Result<Vec<NotebookSummaryDto>> {
    let root = project_root()?;
    let dir = root.join(NOTEBOOKS);
    let mut out = Vec::new();
    let entries = match std::fs::read_dir(&dir) {
        Ok(e) => e,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(out),
        Err(e) => return Err(e).with_context(|| dir.display().to_string()),
    };
    for entry in entries.flatten() {
        let path = entry.path();
        // Links are not followed: a notebook is a file of the project.
        let is_file = entry.file_type().is_ok_and(|t| t.is_file());
        if path.extension().is_none_or(|e| e != "ipynb") || !is_file {
            continue;
        }
        let modified = entry
            .metadata()
            .and_then(|m| m.modified())
            .map(|t| chrono::DateTime::<chrono::Utc>::from(t).to_rfc3339())
            .unwrap_or_default();
        let (cells, environment, error) = match Notebook::read(&path) {
            Ok(nb) => (
                u32::try_from(nb.cells.len()).unwrap_or(u32::MAX),
                hds_meta(&nb, "environment"),
                None,
            ),
            Err(e) => (0, None, Some(e.to_string())),
        };
        out.push(NotebookSummaryDto {
            name: path
                .file_stem()
                .map(|s| s.to_string_lossy().into_owned())
                .unwrap_or_default(),
            path: relative(&root, &path),
            cells,
            modified,
            environment,
            error,
        });
    }
    out.sort_by_key(|n| n.name.to_lowercase());
    Ok(out)
}

fn hds_meta(nb: &Notebook, key: &str) -> Option<String> {
    nb.metadata
        .get("hds")
        .and_then(|h| h.get(key))
        .and_then(Value::as_str)
        .map(str::to_string)
}

fn sha256_hex(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

/// See [`NotebookCellDto::edited_since_run`].
fn edited_since_run(c: &hds_kernel::Cell) -> Option<bool> {
    // A SQL cell's result carries the hash itself (`notebook_run_sql`).
    let of_result = || c.outputs.first()?.pointer("/metadata/hds/source_sha256");
    let ran = c
        .metadata
        .get("hds")
        .and_then(|h| h.pointer("/run/source_sha256"))
        .or_else(of_result)?
        .as_str()?;
    c.cell_type
        .runs()
        .then(|| ran != sha256_hex(c.source.as_bytes()))
}

/// The SHA-256 of each notebook file as the app last read it for the editor
/// or wrote it: how a save sees that something else wrote the file since,
/// also when only outputs or text changed, which the code fingerprint does
/// not cover.
fn seen() -> &'static Mutex<HashMap<PathBuf, String>> {
    static SEEN: OnceLock<Mutex<HashMap<PathBuf, String>>> = OnceLock::new();
    SEEN.get_or_init(Default::default)
}

/// The file's bytes, `None` when there is no file.
fn read_file(path: &Path) -> Result<Option<Vec<u8>>> {
    use hds_kernel::notebook::MAX_FILE_BYTES;
    match hds_core::fs_guard::read_regular_bounded(path, MAX_FILE_BYTES) {
        Ok(Some(bytes)) => Ok(Some(bytes)),
        Ok(None) => bail!(
            "{} is larger than {} MB",
            path.display(),
            MAX_FILE_BYTES / 1024 / 1024
        ),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e).with_context(|| format!("could not read {}", path.display())),
    }
}

fn parse_notebook(bytes: &[u8]) -> Result<Notebook> {
    let text = std::str::from_utf8(bytes).context("the file is not UTF-8 text")?;
    Ok(Notebook::parse(text)?)
}

/// Read a notebook for the editor.
fn read_for_editor(path: &Path) -> Result<Notebook> {
    let bytes = read_file(path)?.with_context(|| format!("{} was not found", path.display()))?;
    let nb = parse_notebook(&bytes)?;
    seen().lock().insert(path.into(), sha256_hex(&bytes));
    Ok(nb)
}

/// Write what the editor holds.
fn write_for_editor(path: &Path, nb: &Notebook) -> Result<()> {
    let text = nb.to_file_text()?;
    nb.write(path)?;
    seen()
        .lock()
        .insert(path.into(), sha256_hex(text.as_bytes()));
    Ok(())
}

/// `notebooks/.history/`, made if needed. A linked one is refused, not
/// followed (F47).
fn history_dir(root: &Path) -> Result<PathBuf> {
    let hist = root.join(NOTEBOOKS).join(HISTORY);
    hds_core::fs_guard::create_dir_all_within(root, &hist).map_err(|e| anyhow!(e))?;
    Ok(hist)
}

/// `<name>-<time>.ipynb`, with a number from the second try on.
fn history_name(notebook: &Path, attempt: u32) -> String {
    let stem = notebook
        .file_stem()
        .map(|s| s.to_string_lossy().into_owned())
        .unwrap_or_default();
    let stamp = chrono::Utc::now().format("%Y%m%d-%H%M%S");
    match attempt {
        0 => format!("{stem}-{stamp}.ipynb"),
        n => format!("{stem}-{stamp}-{}.ipynb", n + 1),
    }
}

/// Keep `bytes`, the version of `notebook` that is about to be replaced, in
/// the history. An earlier copy is never replaced.
fn keep_version(notebook: &Path, bytes: &[u8]) -> Result<()> {
    use std::io::Write;
    let hist = history_dir(&project_root()?)?;
    let failed = || {
        format!(
            "the version on disk could not be copied to {}, so it was not replaced",
            hist.display()
        )
    };
    let mut tmp = tempfile::NamedTempFile::new_in(&hist).with_context(failed)?;
    tmp.write_all(bytes)
        .and_then(|()| tmp.as_file().sync_all())
        .with_context(failed)?;
    for attempt in 0..100 {
        match tmp.persist_noclobber(hist.join(history_name(notebook, attempt))) {
            Ok(_) => return Ok(()),
            Err(e) if e.error.kind() == std::io::ErrorKind::AlreadyExists => tmp = e.file,
            Err(e) => return Err(e.error).with_context(failed),
        }
    }
    Err(anyhow!(failed()))
}

fn doc(rel: &str, nb: &Notebook, trusted: bool) -> NotebookDocDto {
    NotebookDocDto {
        path: rel.to_string(),
        cells: nb
            .cells
            .iter()
            .map(|c| NotebookCellDto {
                id: c.id.clone(),
                cell_type: c.cell_type.as_str().into(),
                source: c.source.clone(),
                execution_count: c.execution_count,
                outputs_json: Value::Array(c.outputs.clone()).to_string(),
                metadata_json: Value::Object(c.metadata.clone()).to_string(),
                edited_since_run: edited_since_run(c),
            })
            .collect(),
        metadata_json: Value::Object(nb.metadata.clone()).to_string(),
        trusted,
        warehouse: hds_meta(nb, "warehouse"),
        environment: hds_meta(nb, "environment"),
        fingerprint: nb.code_fingerprint(),
    }
}

fn parse_object(json: &str, what: &str) -> Result<Map<String, Value>> {
    match serde_json::from_str(json) {
        Ok(Value::Object(m)) => Ok(m),
        _ => bail!("{what} is not a JSON object"),
    }
}

fn from_doc(d: &NotebookDocDto) -> Result<Notebook> {
    let mut metadata = parse_object(&d.metadata_json, "the notebook metadata")?;
    let mut hds = metadata
        .get("hds")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    for (key, value) in [("warehouse", &d.warehouse), ("environment", &d.environment)] {
        match value {
            Some(v) => hds.insert(key.into(), json!(v)),
            None => hds.remove(key),
        };
    }
    if hds.is_empty() {
        metadata.remove("hds");
    } else {
        metadata.insert("hds".into(), Value::Object(hds));
    }
    let mut cells = Vec::with_capacity(d.cells.len());
    for c in &d.cells {
        let cell_type = CellType::parse(&c.cell_type)?;
        let mut meta = parse_object(&c.metadata_json, "cell metadata")?;
        let mut hds = meta
            .get("hds")
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default();
        if cell_type == CellType::Sql {
            hds.insert("language".into(), json!("sql"));
        } else {
            hds.remove("language");
        }
        if hds.is_empty() {
            meta.remove("hds");
        } else {
            meta.insert("hds".into(), Value::Object(hds));
        }
        let outputs = match serde_json::from_str(&c.outputs_json) {
            Ok(Value::Array(a)) => a,
            _ => bail!("the outputs of a cell are not a JSON array"),
        };
        cells.push(hds_kernel::Cell {
            id: c.id.clone(),
            cell_type,
            source: c.source.clone(),
            metadata: meta,
            execution_count: c.execution_count,
            outputs,
            attachments: None,
        });
    }
    // Attachments of markdown cells are kept from the file.
    let mut nb = Notebook { cells, metadata };
    if let Ok(old) = Notebook::read(&resolve(&d.path)?) {
        for c in nb.cells.iter_mut() {
            if let Some(o) = old.cell(&c.id) {
                c.attachments = o.attachments.clone();
            }
        }
    }
    Ok(nb)
}

/// A new notebook in `notebooks/`, trusted because the app made it.
pub fn notebook_create(name: String) -> Result<NotebookDocDto> {
    let name = name.trim();
    validate_notebook_name(name)?;
    let rel = format!("{NOTEBOOKS}/{name}.ipynb");
    let path = resolve(&rel)?;
    ensure!(!path.exists(), "a notebook named {name:?} already exists");
    let nb = Notebook::new();
    write_for_editor(&path, &nb)?;
    trust_store()?.trust(&path, &nb)?;
    Ok(doc(&rel, &nb, true))
}

pub fn notebook_open(path: String) -> Result<NotebookDocDto> {
    let p = resolve(&path)?;
    let nb = read_for_editor(&p)?;
    let trusted = trust_store()?.is_trusted(&p, &nb)?;
    Ok(doc(&path, &nb, trusted))
}

/// Save the notebook. It stays trusted only if what the editor started
/// from is the trusted file it replaces: the file on disk is trusted, the
/// editor showed it as trusted, and the editor's
/// [`NotebookDocDto::fingerprint`] is that file's (F16). Editing an
/// untrusted notebook, or content the editor still holds from a version
/// that was not trusted (say, before a branch switch), does not make it
/// trusted; the person reviews it and chooses Trust.
///
/// A file that something else wrote since the app last read or wrote it is
/// not replaced ([`NotebookSavedDto::conflict`]) unless `overwrite` is set;
/// then that version is first copied to `notebooks/.history/` (HDS-153).
pub fn notebook_save(notebook: NotebookDocDto, overwrite: bool) -> Result<NotebookSavedDto> {
    let path = resolve(&notebook.path)?;
    let trust = trust_store()?;
    let mut keeps = false;
    if let Some(bytes) = read_file(&path)? {
        // A file that is no notebook any more (merge markers) was changed.
        let old = parse_notebook(&bytes).ok();
        let same_code = old
            .as_ref()
            .is_some_and(|o| o.code_fingerprint() == notebook.fingerprint);
        let same_file = seen()
            .lock()
            .get(&path)
            .is_none_or(|h| *h == sha256_hex(&bytes));
        if !(same_code && same_file) {
            if !overwrite {
                return Ok(NotebookSavedDto {
                    trusted: notebook.trusted,
                    fingerprint: notebook.fingerprint,
                    conflict: true,
                });
            }
            keep_version(&path, &bytes)?;
        }
        if let Some(old) = &old {
            keeps = keeps_trust(&notebook, old, trust.is_trusted(&path, old)?);
        }
    }
    let nb = from_doc(&notebook)?;
    write_for_editor(&path, &nb)?;
    if keeps {
        if let Err(e) = trust.trust(&path, &nb) {
            // The notebook is saved; it only has to be reviewed again.
            tracing::warn!(error = %e, "a saved notebook's trust was not recorded");
            keeps = false;
        }
    }
    Ok(NotebookSavedDto {
        trusted: keeps,
        fingerprint: nb.code_fingerprint(),
        conflict: false,
    })
}

/// Whether a save of `editor` over `on_disk` keeps trust (F16).
fn keeps_trust(editor: &NotebookDocDto, on_disk: &Notebook, disk_trusted: bool) -> bool {
    disk_trusted && editor.trusted && editor.fingerprint == on_disk.code_fingerprint()
}

/// The user reviewed the notebook's code and allows it to run. `notebook`
/// is what was shown to them: the file on disk is trusted only if its code
/// and parameters are the same, so a change that arrived meanwhile (a Git
/// pull, another editor) is not trusted unseen.
pub fn notebook_trust(notebook: NotebookDocDto) -> Result<()> {
    let target = notebook.path.clone();
    crate::audit_log::record(
        "notebooks",
        "trusted a notebook",
        &target,
        "",
        notebook_trust_unaudited(notebook),
    )
}

fn notebook_trust_unaudited(notebook: NotebookDocDto) -> Result<()> {
    let p = resolve(&notebook.path)?;
    let shown = from_doc(&notebook)?;
    let on_disk = Notebook::read(&p)?;
    if shown.code_fingerprint() != on_disk.code_fingerprint() {
        bail!(
            "the notebook changed on disk since it was shown: reopen it and review it again \
             before trusting it"
        );
    }
    trust_store()?.trust(&p, &on_disk)?;
    Ok(())
}

/// Copy an `.ipynb` file into the project. It is not trusted until reviewed.
pub fn notebook_import(source: String) -> Result<NotebookDocDto> {
    let target = crate::audit_log::file_name(&source);
    crate::audit_log::record(
        "notebooks",
        "imported a notebook",
        &target,
        "",
        notebook_import_unaudited(source),
    )
}

fn notebook_import_unaudited(source: String) -> Result<NotebookDocDto> {
    let src = PathBuf::from(&source);
    let nb = Notebook::read(&src)?;
    let stem = src
        .file_stem()
        .map(|s| s.to_string_lossy().into_owned())
        .unwrap_or_else(|| "notebook".into());
    let clean: String = stem
        .chars()
        .map(|c| {
            if c.is_alphanumeric() || " -_.".contains(c) {
                c
            } else {
                '_'
            }
        })
        .collect();
    let clean = clean.trim_start_matches(['.', '-', ' ']).to_string();
    let base = if clean.is_empty() {
        "notebook".into()
    } else {
        clean
    };
    let mut name = base.clone();
    let mut n = 1;
    while resolve(&format!("{NOTEBOOKS}/{name}.ipynb"))?.exists() {
        n += 1;
        name = format!("{base} {n}");
    }
    let rel = format!("{NOTEBOOKS}/{name}.ipynb");
    let dest = resolve(&rel)?;
    write_for_editor(&dest, &nb)?;
    trust_store()?.forget(&dest)?;
    Ok(doc(&rel, &nb, false))
}

/// Move the notebook to `notebooks/.history/`; nothing is erased.
pub fn notebook_delete(path: String) -> Result<String> {
    let target = path.clone();
    crate::audit_log::record(
        "notebooks",
        "deleted a notebook",
        &target,
        "",
        notebook_delete_unaudited(path),
    )
}

fn notebook_delete_unaudited(path: String) -> Result<String> {
    let p = resolve(&path)?;
    ensure!(p.is_file(), "{path} was not found");
    let root = project_root()?;
    let hist = history_dir(&root)?;
    let dest = (0..100)
        .map(|n| hist.join(history_name(&p, n)))
        .find(|d| !d.exists())
        .context("the notebook's history has no free name; try again")?;
    // Forgotten while the file is still there: the trust store keys files
    // by their canonical path, which a moved file no longer has (on macOS
    // and Windows it differs from the path as written).
    trust_store()?.forget(&p)?;
    hds_core::fs_guard::rename_within(&root, &p, &dest)?;
    seen().lock().remove(&p);
    Ok(relative(&root, &dest))
}

// ---- kernels -----------------------------------------------------------------------------

struct KernelEntry {
    notebook: String,
    environment: Option<String>,
    kernel: Mutex<Arc<Kernel>>,
    /// How often the person restarted or shut down the kernel. Changed under
    /// the lock of `kernel`, before its process is stopped, so a cell whose
    /// run ends that way is not reported as a crash.
    stops: AtomicU64,
    /// Where the running cell waits for the answer to `input()`.
    pending_input: Mutex<Option<mpsc::Sender<String>>>,
    stage: PathBuf,
}

impl KernelEntry {
    /// Stop the process because the person asked for it.
    fn stop(&self) {
        let kernel = self.kernel.lock();
        self.stops.fetch_add(1, Ordering::Relaxed);
        self.pending_input.lock().take();
        kernel.shutdown(Duration::from_secs(5));
    }
}

fn kernels() -> &'static Mutex<HashMap<i64, Arc<KernelEntry>>> {
    static KERNELS: OnceLock<Mutex<HashMap<i64, Arc<KernelEntry>>>> = OnceLock::new();
    KERNELS.get_or_init(Default::default)
}

fn entry(id: i64) -> Result<Arc<KernelEntry>> {
    kernels()
        .lock()
        .get(&id)
        .cloned()
        .ok_or_else(|| anyhow!("that kernel is no longer running"))
}

/// Where notebook runs (the editor's kernels and pipeline activities)
/// find Python, the SDK and the trust records.
pub(crate) fn notebook_setup() -> Result<hds_service::NotebookSetup> {
    let st = state::get()?;
    let exe = std::env::current_exe().ok();
    let store = st.store.lock();
    Ok(hds_service::NotebookSetup::from_app_settings(
        &st.paths,
        &store,
        exe.as_deref(),
    ))
}

fn kernel_spec(notebook: &Path, environment: Option<&str>) -> Result<KernelSpec> {
    let setup = notebook_setup()?;
    if environment.is_none() {
        // The base interpreter's own message (none set up, or unusable).
        let base = setup.base_python.as_ref().map_err(|e| anyhow!(e.clone()))?;
        python::probe(base).map_err(|e| anyhow!(e.to_string()))?;
    }
    setup
        .kernel_spec(Some(&project_root()?), notebook, environment)
        .map_err(|e| anyhow!(e))
}

fn kernel_dto(id: i64, e: &KernelEntry) -> KernelDto {
    let k = e.kernel.lock().clone();
    KernelDto {
        id,
        notebook: e.notebook.clone(),
        environment: e.environment.clone(),
        python: k.spec().python.display().to_string(),
        python_version: k
            .info()
            .pointer("/language_info/version")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string(),
        pid: i64::from(k.pid()),
    }
}

fn start_error(e: KernelError) -> anyhow::Error {
    let text = e.to_string();
    if text.contains("No module named ipykernel") {
        anyhow!(
            "ipykernel is not installed in this Python environment, so its notebooks cannot run"
        )
    } else {
        anyhow!(text)
    }
}

/// Start a kernel for the notebook, in `environment` or the base Python.
pub fn kernel_start(notebook: String, environment: Option<String>) -> Result<KernelDto> {
    let path = resolve(&notebook)?;
    // A kernel runs code from the notebook's folder; only for trusted ones.
    notebook_trusted(&notebook)?;
    let spec = kernel_spec(&path, environment.as_deref())?;
    let kernel = Kernel::start(spec).map_err(start_error)?;
    let st = state::get()?;
    let id = st.next_id();
    let stage = st.paths.kernels_dir().join(format!("stage-{id}"));
    hds_kernel::create_private_dir(&stage).map_err(|e| anyhow!(e.to_string()))?;
    let e = Arc::new(KernelEntry {
        notebook,
        environment,
        kernel: Mutex::new(Arc::new(kernel)),
        stops: AtomicU64::new(0),
        pending_input: Mutex::new(None),
        stage,
    });
    let dto = kernel_dto(id, &e);
    kernels().lock().insert(id, e);
    Ok(dto)
}

/// Stop the kernel and start a fresh one; all variables are lost.
pub fn kernel_restart(id: i64) -> Result<KernelDto> {
    let e = entry(id)?;
    let spec = e.kernel.lock().spec().clone();
    e.stop();
    let fresh = Kernel::start(spec).map_err(start_error)?;
    *e.kernel.lock() = Arc::new(fresh);
    Ok(kernel_dto(id, &e))
}

pub fn kernel_interrupt(id: i64) -> Result<()> {
    let e = entry(id)?;
    // A cell waiting for input gets an empty answer after the interrupt.
    let k = e.kernel.lock().clone();
    k.interrupt().map_err(|e| anyhow!(e.to_string()))?;
    e.pending_input.lock().take();
    Ok(())
}

pub fn kernel_shutdown(id: i64) -> Result<()> {
    let Some(e) = kernels().lock().remove(&id) else {
        return Ok(());
    };
    e.stop();
    // The staging folder only holds files handed between the app and this kernel.
    let _ = std::fs::remove_dir_all(&e.stage);
    Ok(())
}

/// Whether the kernel process is still running. A kernel that stopped
/// stays registered until it is restarted or shut down.
pub fn kernel_alive(id: i64) -> Result<bool> {
    let k = entry(id)?.kernel.lock().clone();
    Ok(k.is_alive())
}

/// The answer to the `input()` the running cell waits for.
pub fn kernel_input_reply(id: i64, value: String) -> Result<()> {
    let e = entry(id)?;
    let tx = e
        .pending_input
        .lock()
        .take()
        .context("the cell is not waiting for input")?;
    tx.send(value)
        .map_err(|_| anyhow!("the cell is no longer waiting for input"))
}

fn notebook_trusted(rel: &str) -> Result<()> {
    let p = resolve(rel)?;
    let nb = Notebook::read(&p)?;
    ensure!(
        trust_store()?.is_trusted(&p, &nb)?,
        "this notebook was not made in this app or was changed outside it: review its code and choose Trust before running it"
    );
    Ok(())
}

struct CellRun<'a> {
    emit: &'a mut dyn FnMut(CellEventDto),
    entry: &'a KernelEntry,
    warehouse: Option<String>,
    params: Value,
    collector: OutputCollector,
    last_emit: Instant,
    dirty: bool,
    run_outputs: Map<String, Value>,
}

impl CellRun<'_> {
    fn emit_outputs(&mut self) {
        (self.emit)(CellEventDto {
            kind: "outputs".into(),
            outputs_json: Some(Value::Array(self.collector.outputs().to_vec()).to_string()),
            prompt: None,
            password: false,
            status: None,
            execution_count: None,
            elapsed_ms: None,
            run_outputs_json: None,
            message: None,
            source_hash: None,
        });
        self.last_emit = Instant::now();
        self.dirty = false;
    }

    fn warehouse(&self, asked: Option<String>) -> Result<String> {
        asked.or_else(|| self.warehouse.clone()).context(
            "this notebook has no warehouse: choose one in the notebook toolbar or pass warehouse=",
        )
    }

    fn handle(&mut self, req: SdkRequest) -> Result<Value> {
        match req {
            SdkRequest::Table {
                name,
                warehouse,
                limit,
            } => {
                let (schema, table) = split_name(&name);
                let wh = self.warehouse(warehouse)?;
                let w = open_warehouse(&wh)?;
                let dest = self.stage_file();
                w.warehouse.lock().export_parquet(
                    &ExportSource::Table {
                        schema: schema.clone(),
                        name: table.clone(),
                        limit,
                    },
                    &dest,
                )?;
                lineage::observe(
                    &self.entry.notebook,
                    Direction::Read,
                    &keys::warehouse(&wh, &schema, &table),
                    "hds.table",
                );
                Ok(json!(dest.display().to_string()))
            }
            SdkRequest::Sql { sql, warehouse } => {
                let wh = self.warehouse(warehouse)?;
                let w = open_warehouse(&wh)?;
                let dest = self.stage_file();
                // What the query reads, from its text; the text itself is
                // not kept.
                let refs = read_refs(&sql, SqlDialect::Duckdb);
                w.warehouse
                    .lock()
                    .export_parquet(&ExportSource::Query(sql), &dest)?;
                observe_sql(&self.entry.notebook, &wh, &refs, "hds.sql");
                Ok(json!(dest.display().to_string()))
            }
            SdkRequest::Stage => Ok(json!(self.stage_file().display().to_string())),
            SdkRequest::Write {
                path,
                table,
                warehouse,
                mode,
            } => {
                let file = PathBuf::from(&path);
                let inside = file.parent() == Some(self.entry.stage.as_path()) && file.is_file();
                ensure!(inside, "hds.write can only load files it staged itself");
                let mode = match mode.as_str() {
                    "replace" => LoadMode::Replace,
                    "append" => LoadMode::Append,
                    other => bail!("unknown write mode {other:?}"),
                };
                let (schema, name) = split_name(&table);
                let wh = self.warehouse(warehouse)?;
                let w = open_warehouse(&wh)?;
                let mode_label = match mode {
                    LoadMode::Replace => "replace",
                    _ => "append",
                };
                let report = w.warehouse.lock().load(&LoadRequest {
                    schema: schema.clone(),
                    table: name.clone(),
                    source: LoadSource::File {
                        path: path.clone(),
                        format: FileFormat::Parquet,
                    },
                    mode,
                    create_if_missing: true,
                });
                // The staged copy is not needed once loaded (or refused).
                let _ = std::fs::remove_file(&file);
                let rows = report?.rows_inserted;
                lineage::observe(
                    &self.entry.notebook,
                    Direction::Write,
                    &keys::warehouse(&wh, &schema, &name),
                    &format!("hds.write ({mode_label})"),
                );
                Ok(json!(rows))
            }
            SdkRequest::Params => Ok(self.params.clone()),
            SdkRequest::Emit { event } => {
                let source = format!("from notebook {}", self.entry.notebook);
                Ok(json!(crate::api::scheduler::raise_event_from(
                    &event, &source
                )?))
            }
            SdkRequest::Output { values } => {
                let Value::Object(m) = values else {
                    bail!("hds.output takes named values");
                };
                self.run_outputs.extend(m);
                Ok(Value::Null)
            }
        }
    }

    fn stage_file(&self) -> PathBuf {
        self.entry
            .stage
            .join(format!("{}.parquet", uuid::Uuid::new_v4().simple()))
    }
}

fn split_name(name: &str) -> (String, String) {
    match name.split_once('.') {
        Some((s, t)) => (s.to_string(), t.to_string()),
        None => ("main".to_string(), name.to_string()),
    }
}

impl ExecuteHandler for CellRun<'_> {
    fn output(&mut self, o: Output) {
        if self.collector.apply(o) {
            self.dirty = true;
        }
        if self.dirty && self.last_emit.elapsed() >= EMIT_EVERY {
            self.emit_outputs();
        }
    }

    fn input(&mut self, prompt: &str, password: bool) -> String {
        if let Some(req) = sdk::parse_prompt(prompt) {
            return match req
                .map_err(anyhow::Error::from)
                .and_then(|r| self.handle(r))
            {
                Ok(v) => sdk::reply_ok(v),
                Err(e) => sdk::reply_err(&e.to_string()),
            };
        }
        if self.dirty {
            self.emit_outputs();
        }
        let (tx, rx) = mpsc::channel();
        *self.entry.pending_input.lock() = Some(tx);
        (self.emit)(CellEventDto {
            kind: "input".into(),
            outputs_json: None,
            prompt: Some(prompt.to_string()),
            password,
            status: None,
            execution_count: None,
            elapsed_ms: None,
            run_outputs_json: None,
            message: None,
            source_hash: None,
        });
        // Interrupt and shutdown drop the sender: the answer is then empty,
        // and the interrupt stops the cell.
        rx.recv().unwrap_or_default()
    }
}

/// Run a code cell, streaming its outputs. The notebook must be trusted.
/// `params_json` is the object `hds.params()` returns.
pub fn kernel_execute(
    id: i64,
    code: String,
    warehouse: Option<String>,
    params_json: String,
    sink: StreamSink<CellEventDto>,
) -> Result<()> {
    let result = kernel_execute_with(id, code, warehouse, params_json, &mut |ev| {
        // The UI may have gone away; the run still completes.
        let _ = sink.add(ev);
    });
    // The reason goes through the stream: an error returned beside a stream
    // reaches no caller in Dart, only its handler for uncaught errors.
    if let Err(e) = result {
        let _ = sink.add_error(e);
    }
    Ok(())
}

/// `kernel_execute` with events passed to `emit` (used by tests).
#[flutter_rust_bridge::frb(ignore)]
pub fn kernel_execute_with(
    id: i64,
    code: String,
    warehouse: Option<String>,
    params_json: String,
    emit: &mut dyn FnMut(CellEventDto),
) -> Result<()> {
    let e = entry(id)?;
    notebook_trusted(&e.notebook)?;
    let params: Value = serde_json::from_str(&params_json).unwrap_or_else(|_| json!({}));
    let (kernel, stops) = {
        let kernel = e.kernel.lock();
        (kernel.clone(), e.stops.load(Ordering::Relaxed))
    };
    let mut run = CellRun {
        emit,
        entry: &e,
        warehouse,
        params,
        collector: OutputCollector::new(),
        last_emit: Instant::now(),
        dirty: false,
        run_outputs: Map::new(),
    };
    let result = kernel.execute(&code, &mut run);
    e.pending_input.lock().take();
    let run_outputs = std::mem::take(&mut run.run_outputs);
    let CellRun {
        emit, collector, ..
    } = run;
    let outputs = collector.into_outputs();
    let (status, count, elapsed, message) = match result {
        Ok(o) => (
            match o.status {
                ExecStatus::Ok => "ok",
                ExecStatus::Error => "error",
                ExecStatus::Aborted => "aborted",
            },
            o.execution_count,
            Some(i64::try_from(o.elapsed.as_millis()).unwrap_or(i64::MAX)),
            None,
        ),
        // Restarted or shut down by the person: nothing went wrong.
        Err(_) if e.stops.load(Ordering::Relaxed) != stops => ("aborted", None, None, None),
        Err(err) => ("error", None, None, Some(err.to_string())),
    };
    emit(CellEventDto {
        kind: "done".into(),
        outputs_json: Some(Value::Array(outputs).to_string()),
        prompt: None,
        password: false,
        status: Some(status.into()),
        execution_count: count,
        elapsed_ms: elapsed,
        run_outputs_json: Some(Value::Object(run_outputs).to_string()),
        message,
        source_hash: Some(sha256_hex(code.as_bytes())),
    });
    Ok(())
}

// ---- SQL cells ---------------------------------------------------------------------------

fn table_text(columns: &[String], rows: &[Vec<Option<String>>], total: usize) -> String {
    let shown = &rows[..rows.len().min(SQL_TEXT_ROWS)];
    let cell = |v: &Option<String>| v.clone().unwrap_or_else(|| "NULL".into());
    let mut widths: Vec<usize> = columns.iter().map(|c| c.chars().count()).collect();
    for r in shown {
        for (i, v) in r.iter().enumerate() {
            if let Some(w) = widths.get_mut(i) {
                *w = (*w).max(cell(v).chars().count().min(40));
            }
        }
    }
    let fmt_row = |vals: Vec<String>| -> String {
        vals.iter()
            .zip(&widths)
            .map(|(v, w)| {
                let v: String = v.chars().take(40).collect();
                format!("{v:<w$}", w = *w)
            })
            .collect::<Vec<_>>()
            .join("  ")
            .trim_end()
            .to_string()
    };
    let mut out = vec![fmt_row(columns.to_vec())];
    out.push(fmt_row(widths.iter().map(|w| "-".repeat(*w)).collect()));
    for r in shown {
        out.push(fmt_row(r.iter().map(cell).collect()));
    }
    if total > shown.len() {
        out.push(format!("… {} rows in all", total));
    }
    out.join("\n")
}

/// Records for lineage the warehouse tables and files that SQL run by
/// `notebook` on warehouse `wh` read and wrote, as read from its text.
fn observe_sql(notebook: &str, wh: &str, refs: &SqlRefs, detail: &str) {
    let key = |rel: &Relation| match rel.parts.as_slice() {
        [name] => Some(keys::warehouse(wh, "main", name)),
        [.., schema, name] => Some(keys::warehouse(wh, schema, name)),
        [] => None,
    };
    for (rels, direction) in [
        (refs.reads(), Direction::Read),
        (refs.writes(), Direction::Write),
    ] {
        for k in rels.iter().filter_map(key) {
            lineage::observe(notebook, direction, &k, detail);
        }
    }
    if let Ok(root) = project_root() {
        for (files, direction) in [
            (refs.files_read(), Direction::Read),
            (refs.files_written(), Direction::Write),
        ] {
            for f in files {
                let k = hds_governance::lineage::file_key(&root, &f);
                lineage::observe(notebook, direction, &k, detail);
            }
        }
    }
}

/// Run a SQL cell in the notebook's warehouse. Results are kept as a
/// table (up to 1,000 rows) and as text. The notebook must be trusted.
pub fn notebook_run_sql(
    notebook: String,
    warehouse: Option<String>,
    sql: String,
) -> Result<SqlCellResultDto> {
    notebook_trusted(&notebook)?;
    let name = warehouse.context(
        "this notebook has no warehouse: choose one in the notebook toolbar to run SQL cells",
    )?;
    let started = Instant::now();
    let w = open_warehouse(&name)?;
    // What the cell reads and writes, from its text (not kept).
    let refs = read_refs(&sql, SqlDialect::Duckdb);
    let result = w.warehouse.lock().query(&sql, SQL_CELL_ROWS);
    if result.is_ok() {
        observe_sql(&notebook, &name, &refs, "SQL cell");
    }
    let elapsed_ms = i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX);
    let outputs = match result {
        Ok(q) => {
            let columns: Vec<String> = q.result.columns.iter().map(|c| c.name.clone()).collect();
            let fields: Vec<Value> = q
                .result
                .columns
                .iter()
                .map(|c| json!({"name": c.name, "type": "string", "hds_type": c.data_type}))
                .collect();
            let data: Vec<Value> = q
                .result
                .rows
                .iter()
                .map(|r| {
                    Value::Object(
                        columns
                            .iter()
                            .zip(r)
                            .map(|(c, v)| (c.clone(), v.clone().map_or(Value::Null, Value::String)))
                            .collect(),
                    )
                })
                .collect();
            let n = q.result.rows.len();
            let mut text = table_text(&columns, &q.result.rows, n);
            if q.truncated {
                text.push_str(&format!("\n(first {SQL_CELL_ROWS} rows kept)"));
            }
            if columns.is_empty() {
                text = match q.statements_executed {
                    1 => "1 statement run".to_string(),
                    n => format!("{n} statements run"),
                };
            }
            vec![json!({
                "output_type": "execute_result",
                "execution_count": null,
                "data": {
                    "text/plain": text,
                    "application/vnd.dataresource+json": {"schema": {"fields": fields}, "data": data},
                },
                "metadata": {"hds": {
                    "truncated": q.truncated,
                    "rows": n,
                    "source_sha256": sha256_hex(sql.as_bytes()),
                }},
            })]
        }
        Err(e) => vec![json!({
            "output_type": "error",
            "ename": "SQL error",
            "evalue": e.to_string(),
            "traceback": [],
        })],
    };
    let ok = outputs[0]["output_type"] != "error";
    Ok(SqlCellResultDto {
        outputs_json: Value::Array(outputs).to_string(),
        ok,
        elapsed_ms,
    })
}

/// Stop the SQL cell that runs in `warehouse`; it ends with an error that
/// says so. Nothing happens when none runs. Like
/// [`crate::api::warehouse::warehouse_cancel`], it stops whatever the
/// warehouse is doing.
pub fn notebook_cancel_sql(warehouse: String) -> Result<()> {
    crate::api::warehouse::warehouse_cancel(warehouse)
}

/// A Python script of the project, for the Python script activity.
pub struct ScriptSummaryDto {
    /// Relative to the project, e.g. `scripts/clean.py`.
    pub path: String,
    pub size: u64,
}

/// A script's text as it is on disk, and whether it may run.
pub struct ScriptDocDto {
    pub path: String,
    pub text: String,
    pub trusted: bool,
}

/// The project's Python scripts (`scripts/…/*.py`), hidden folders left out.
pub fn scripts_list() -> Result<Vec<ScriptSummaryDto>> {
    let root = project_root()?;
    let mut out = Vec::new();
    let mut todo = vec![(root.join("scripts"), 0usize)];
    while let Some((dir, depth)) = todo.pop() {
        let entries = match std::fs::read_dir(&dir) {
            Ok(e) => e,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(e) => return Err(e).with_context(|| dir.display().to_string()),
        };
        for entry in entries.flatten() {
            let name = entry.file_name();
            if name.to_string_lossy().starts_with('.') {
                continue;
            }
            // Links are not followed: a script is a file of the project.
            let Ok(kind) = entry.file_type() else {
                continue;
            };
            let path = entry.path();
            if kind.is_dir() && depth < 8 {
                todo.push((path, depth + 1));
            } else if kind.is_file() && path.extension().is_some_and(|e| e == "py") {
                let rel = relative(&root, &path);
                if hds_runtime::script_path_ok(&rel) {
                    let size = entry.metadata().map(|m| m.len()).unwrap_or_default();
                    out.push(ScriptSummaryDto { path: rel, size });
                }
            }
            if out.len() >= 2000 {
                break;
            }
        }
    }
    out.sort_by_key(|s| s.path.to_lowercase());
    Ok(out)
}

/// The script's text for review.
pub fn script_open(path: String) -> Result<ScriptDocDto> {
    let root = project_root()?;
    let (file, text) = hds_service::notebook::read_script(&root, &path).map_err(|e| anyhow!(e))?;
    let trusted =
        trust_store()?.is_trusted(&file, &hds_service::notebook::script_notebook(&text))?;
    Ok(ScriptDocDto {
        path,
        text,
        trusted,
    })
}

/// The user reviewed `shown` and allows the script to run. The file is
/// trusted only if it still holds exactly that text.
pub fn script_trust(path: String, shown: String) -> Result<()> {
    let target = path.clone();
    crate::audit_log::record(
        "notebooks",
        "trusted a Python script",
        &target,
        "",
        script_trust_unaudited(path, shown),
    )
}

fn script_trust_unaudited(path: String, shown: String) -> Result<()> {
    let root = project_root()?;
    let (file, text) = hds_service::notebook::read_script(&root, &path).map_err(|e| anyhow!(e))?;
    if text != shown {
        bail!(
            "the script changed on disk since it was shown: open it again and review it before \
             trusting it"
        );
    }
    trust_store()?.trust(&file, &hds_service::notebook::script_notebook(&text))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_sql_result_knows_the_text_it_came_from() {
        let mut c = hds_kernel::Cell::new(CellType::Sql, "SELECT 1");
        assert_eq!(edited_since_run(&c), None);
        c.outputs = vec![
            json!({"output_type": "execute_result", "metadata": {"hds": {
                "source_sha256": sha256_hex(b"SELECT 1"),
            }}}),
        ];
        assert_eq!(edited_since_run(&c), Some(false));
        c.source = "SELECT 2".into();
        assert_eq!(edited_since_run(&c), Some(true));
    }
}
