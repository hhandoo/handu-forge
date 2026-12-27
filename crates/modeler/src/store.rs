//! Model files in a project: `models/<id>.hdm.json`, written atomically.
//!
//! Version history lives in `models/.history/<id>/`: an explicit "save
//! version" writes a labelled snapshot there, and deleting a model moves its
//! file there instead of removing it, so a delete can be undone by hand. The
//! first save that needs format 2 keeps an exact copy of the older file there.
//! A file that cannot be read as a model stays beside the one that replaces
//! it, as `<id>.unreadable-<time>.json`.

use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

use chrono::Utc;
use hds_core::fs_guard;
use hds_file_engine::export::Target;
use serde::{Deserialize, Serialize};

use crate::model::{DataModel, Dialect, MODEL_FORMAT_VERSION};

pub const EXTENSION: &str = ".hdm.json";
/// Larger files are refused rather than parsed into memory, and never
/// written.
pub const MAX_FILE_BYTES: u64 = 128 * 1024 * 1024;
const HISTORY: &str = ".history";
const BEFORE_FORMAT_2: &str = "before-format-2-";
const STAMP: &str = "%Y%m%dT%H%M%S%.3fZ";

#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    #[error("{0}")]
    Io(#[from] std::io::Error),
    #[error("{0}")]
    Export(#[from] hds_file_engine::FileEngineError),
    #[error("not a valid model file: {0}")]
    Format(String),
    #[error(
        "this model was saved by a newer version of handuFORGE (format {0}); update the app to open it"
    )]
    TooNew(u32),
    #[error(
        "this model targets {0:?}, a database this version of handuFORGE does not know; update the app to open it"
    )]
    UnknownDialect(String),
    #[error("model file is larger than {} MB", MAX_FILE_BYTES / 1024 / 1024)]
    TooLarge,
    #[error("invalid model id {0:?}")]
    BadId(String),
    #[error("no model with id {0:?}")]
    NotFound(String),
}

pub type StoreResult<T> = Result<T, StoreError>;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ModelSummary {
    pub id: String,
    pub name: String,
    pub path: String,
    pub entities: usize,
    pub relationships: usize,
    pub modified: String,
    /// Set when the file could not be read; the other fields are then partial.
    pub error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct VersionFile {
    pub label: String,
    pub saved_at: String,
    pub model: DataModel,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct VersionSummary {
    pub path: String,
    pub label: String,
    pub saved_at: String,
}

/// Ids become file names, so only a conservative character set is allowed.
pub fn is_safe_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

fn check_id(id: &str) -> StoreResult<()> {
    if is_safe_id(id) {
        Ok(())
    } else {
        Err(StoreError::BadId(id.into()))
    }
}

pub fn model_path(dir: &Path, id: &str) -> StoreResult<PathBuf> {
    check_id(id)?;
    Ok(dir.join(format!("{id}{EXTENSION}")))
}

/// Only a regular file is read, and at most [`MAX_FILE_BYTES`] of it: a
/// link to a device or a pipe in a shared project is refused (F44).
fn read_bytes(path: &Path) -> StoreResult<Vec<u8>> {
    fs_guard::read_regular_bounded(path, MAX_FILE_BYTES)?.ok_or(StoreError::TooLarge)
}

fn parse<T: for<'de> Deserialize<'de>>(bytes: &[u8]) -> StoreResult<T> {
    serde_json::from_slice(bytes).map_err(|e| StoreError::Format(e.to_string()))
}

/// The parts of a file that say whether this version can read the rest.
#[derive(Deserialize)]
struct Probe {
    #[serde(default)]
    format_version: u32,
    #[serde(default)]
    dialect: serde_json::Value,
    /// Set in a [`VersionFile`].
    #[serde(default)]
    model: Option<Box<Probe>>,
}

impl Probe {
    fn check(&self) -> StoreResult<()> {
        if self.format_version > MODEL_FORMAT_VERSION {
            return Err(StoreError::TooNew(self.format_version));
        }
        match self.dialect.as_str() {
            Some(d) if serde_json::from_value::<Dialect>(self.dialect.clone()).is_err() => {
                Err(StoreError::UnknownDialect(d.into()))
            }
            _ => Ok(()),
        }
    }
}

fn parse_model(bytes: &[u8]) -> StoreResult<DataModel> {
    parse::<Probe>(bytes)?.check()?;
    parse(bytes)
}

/// A file of the history: a snapshot with its label, or the plain copy of an
/// older model file.
fn parse_version(path: &Path, bytes: &[u8]) -> StoreResult<VersionFile> {
    let probe: Probe = parse(bytes)?;
    if let Some(model) = &probe.model {
        model.check()?;
        return parse(bytes);
    }
    let name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or_default();
    let name = name.strip_suffix(EXTENSION).unwrap_or(name);
    let (label, stamp) = match name.strip_prefix(BEFORE_FORMAT_2) {
        Some(stamp) => ("Before format 2", stamp),
        None => (name, name),
    };
    let saved_at = chrono::NaiveDateTime::parse_from_str(stamp, STAMP);
    Ok(VersionFile {
        label: label.into(),
        saved_at: saved_at.map_or(String::new(), |t| t.and_utc().to_rfc3339()),
        model: parse_model(bytes)?,
    })
}

/// The folder a models folder is checked against: its parent, the project
/// root. The models folder, `.history` and everything below them must be
/// real folders, never links out of the project (F34, F58, F65, F66).
fn base_of(dir: &Path) -> &Path {
    dir.parent().unwrap_or(dir)
}

pub fn load_model(path: &Path) -> StoreResult<DataModel> {
    let model = parse_model(&read_bytes(path)?)?;
    check_id(&model.id)?;
    Ok(model)
}

fn to_bytes<T: Serialize>(value: &T) -> StoreResult<Vec<u8>> {
    let mut bytes =
        serde_json::to_vec_pretty(value).map_err(|e| StoreError::Format(e.to_string()))?;
    bytes.push(b'\n');
    // It could not be opened again.
    if bytes.len() as u64 > MAX_FILE_BYTES {
        return Err(StoreError::TooLarge);
    }
    Ok(bytes)
}

/// `model` in the lowest format version that holds it, so that older
/// versions of the app open it when they can.
fn in_required_version(model: &DataModel) -> DataModel {
    DataModel {
        format_version: model.required_version(),
        ..model.clone()
    }
}

/// Write `bytes` to `path` via a temporary file in the same directory, so a
/// crash leaves either the old or the new file, never a partial one. The
/// folders from `base` down to `path` are created and checked without
/// following links.
fn write_atomic(base: &Path, path: &Path, bytes: &[u8]) -> StoreResult<()> {
    let dir = path
        .parent()
        .ok_or_else(|| StoreError::Format("no parent directory".into()))?;
    fs_guard::create_dir_all_within(base, dir)?;
    fs_guard::check_within(base, path)?;
    temporary(dir, bytes)?
        .persist(path)
        .map_err(|e| StoreError::Io(e.error))?;
    Ok(())
}

fn temporary(dir: &Path, bytes: &[u8]) -> StoreResult<tempfile::NamedTempFile> {
    let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
    tmp.write_all(bytes)?;
    tmp.as_file().sync_all()?;
    Ok(tmp)
}

/// Write an export where the user chose, whole or not at all. An existing
/// file is refused unless `overwrite` says that the user agreed.
pub(crate) fn write_export(dest: &Path, bytes: &[u8], overwrite: bool) -> StoreResult<()> {
    let target = Target::prepare(dest, overwrite)?.ok_or_else(|| {
        std::io::Error::new(std::io::ErrorKind::AlreadyExists, "the file already exists")
    })?;
    let mut out = target.writer()?;
    out.write_all(bytes)?;
    out.flush()?;
    // As safe as the disk allows: macOS refuses this on some mounts, where
    // the export must work too.
    let _ = out.get_ref().sync_all();
    target.commit()?;
    Ok(())
}

/// Keep `old`, the bytes of a file that is about to be replaced, as `copy`.
fn keep_copy(base: &Path, copy: &Path, old: &[u8]) -> StoreResult<()> {
    write_atomic(base, copy, old)?;
    if read_bytes(copy)? != old {
        return Err(StoreError::Format(
            "the copy of the older model file differs from it; nothing was saved".into(),
        ));
    }
    Ok(())
}

/// Save `model` in the lowest format that holds it. When that replaces a
/// file of an older format, the file is first copied to the history as it
/// is, and one that cannot be read as a model (it may hold the marks of a
/// Git conflict) or is another model to a file beside it; nothing is saved
/// unless that copy is there and equal. A file of a newer format is never
/// replaced.
pub fn save_model(dir: &Path, model: &DataModel) -> StoreResult<PathBuf> {
    let path = model_path(dir, &model.id)?;
    let base = base_of(dir);
    let model = in_required_version(model);
    let bytes = to_bytes(&model)?;
    fs_guard::check_within(base, &path)?;
    if fs::symlink_metadata(&path).is_ok() {
        let old = read_bytes(&path)?;
        match parse_model(&old) {
            Err(e @ StoreError::TooNew(_)) => return Err(e),
            Ok(m) if m.id == model.id => {
                if m.format_version < 2 && model.format_version >= 2 {
                    let name = format!("{BEFORE_FORMAT_2}{}{EXTENSION}", stamp());
                    keep_copy(base, &history_dir(dir, &model.id)?.join(name), &old)?;
                }
            }
            // Unreadable, or another model under this name (its id may not
            // be allowed, or differ only in case where the system ignores
            // that). The copy has no name that is listed as a model.
            _ => {
                let name = format!("{}.unreadable-{}.json", model.id, stamp());
                keep_copy(base, &dir.join(name), &old)?;
            }
        }
    }
    write_atomic(base, &path, &bytes)?;
    Ok(path)
}

pub fn list_models(dir: &Path) -> StoreResult<Vec<ModelSummary>> {
    let mut out = Vec::new();
    let entries = match fs::read_dir(dir) {
        Ok(e) => e,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(out),
        Err(e) => return Err(e.into()),
    };
    for entry in entries {
        let entry = entry?;
        let path = entry.path();
        let Some(file) = path.file_name().and_then(|f| f.to_str()) else {
            continue;
        };
        let Some(stem) = file.strip_suffix(EXTENSION) else {
            continue;
        };
        let modified = entry
            .metadata()
            .and_then(|m| m.modified())
            .map(|t| chrono::DateTime::<Utc>::from(t).to_rfc3339())
            .unwrap_or_default();
        let summary = match load_model(&path) {
            Ok(m) => ModelSummary {
                id: m.id,
                name: m.name,
                path: path.display().to_string(),
                entities: m.entities.len(),
                relationships: m.relationships.len(),
                modified,
                error: None,
            },
            Err(e) => ModelSummary {
                id: stem.to_string(),
                name: stem.to_string(),
                path: path.display().to_string(),
                entities: 0,
                relationships: 0,
                modified,
                error: Some(e.to_string()),
            },
        };
        out.push(summary);
    }
    out.sort_by(|a, b| {
        a.name
            .to_lowercase()
            .cmp(&b.name.to_lowercase())
            .then(a.id.cmp(&b.id))
    });
    Ok(out)
}

fn history_dir(dir: &Path, id: &str) -> StoreResult<PathBuf> {
    check_id(id)?;
    Ok(dir.join(HISTORY).join(id))
}

fn stamp() -> String {
    Utc::now().format(STAMP).to_string()
}

/// Write a labelled snapshot of `model` to its history.
pub fn save_version(dir: &Path, model: &DataModel, label: &str) -> StoreResult<PathBuf> {
    let path = history_dir(dir, &model.id)?.join(format!("{}{EXTENSION}", stamp()));
    let file = VersionFile {
        label: label.trim().to_string(),
        saved_at: Utc::now().to_rfc3339(),
        model: in_required_version(model),
    };
    write_atomic(base_of(dir), &path, &to_bytes(&file)?)?;
    Ok(path)
}

/// Snapshots of model `id`, newest first.
pub fn list_versions(dir: &Path, id: &str) -> StoreResult<Vec<VersionSummary>> {
    let hdir = history_dir(dir, id)?;
    let mut out = Vec::new();
    fs_guard::check_within(base_of(dir), &hdir)?;
    let entries = match fs::read_dir(&hdir) {
        Ok(e) => e,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(out),
        Err(e) => return Err(e.into()),
    };
    for entry in entries {
        let path = entry?.path();
        if !path.to_string_lossy().ends_with(EXTENSION) {
            continue;
        }
        let version = read_bytes(&path).and_then(|b| parse_version(&path, &b));
        if let Ok(v) = version {
            out.push(VersionSummary {
                path: path.display().to_string(),
                label: v.label,
                saved_at: v.saved_at,
            });
        }
    }
    let time = |v: &VersionSummary| chrono::DateTime::parse_from_rfc3339(&v.saved_at).ok();
    out.sort_by(|a, b| time(b).cmp(&time(a)).then_with(|| b.path.cmp(&a.path)));
    Ok(out)
}

/// The model stored in a history snapshot. Only paths inside `dir`'s
/// history are accepted.
pub fn load_version(dir: &Path, path: &Path) -> StoreResult<DataModel> {
    // A linked models/ or .history would move the boundary along with it.
    fs_guard::check_within(base_of(dir), &dir.join(HISTORY))?;
    let history = dir.join(HISTORY).canonicalize()?;
    let real = path.canonicalize()?;
    if !real.starts_with(&history) {
        return Err(StoreError::Format(
            "not a version of a model in this project".into(),
        ));
    }
    Ok(parse_version(&real, &read_bytes(&real)?)?.model)
}

/// Move model `id` into its history instead of deleting it.
pub fn delete_model(dir: &Path, id: &str) -> StoreResult<PathBuf> {
    let path = model_path(dir, id)?;
    if !path.exists() {
        return Err(StoreError::NotFound(id.into()));
    }
    let base = base_of(dir);
    fs_guard::check_within(base, &path)?;
    let hdir = history_dir(dir, id)?;
    fs_guard::create_dir_all_within(base, &hdir)?;
    let dest = hdir.join(format!("deleted-{}{EXTENSION}", stamp()));
    let model = load_model(&path).ok();
    match model {
        Some(m) => {
            let file = VersionFile {
                label: "Deleted".into(),
                saved_at: Utc::now().to_rfc3339(),
                model: m,
            };
            write_atomic(base, &dest, &to_bytes(&file)?)?;
            fs::remove_file(&path)?;
        }
        // Unreadable files are moved as they are, never destroyed.
        None => fs_guard::rename_within(base, &path, &dest)?,
    }
    Ok(dest)
}

/// Copy a model file from anywhere into the project. A model whose id is
/// already taken gets a new id (`<id>-2`, …).
pub fn import_model(dir: &Path, source: &Path) -> StoreResult<DataModel> {
    let mut model = load_model(source)?;
    let base = model.id.clone();
    let mut n = 2;
    while model_path(dir, &model.id)?.exists() {
        model.id = format!("{}-{n}", &base[..base.len().min(56)]);
        n += 1;
    }
    save_model(dir, &model)?;
    Ok(model)
}

/// Write the model to `dest` (an export). An existing file is refused unless
/// `overwrite` says that the user agreed.
pub fn export_model(model: &DataModel, dest: &Path, overwrite: bool) -> StoreResult<()> {
    write_export(dest, &to_bytes(&in_required_version(model))?, overwrite)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tests_support::shop;

    #[test]
    fn save_list_load_round_trip() {
        let dir = tempfile::tempdir().expect("tmp");
        let m = shop();
        save_model(dir.path(), &m).expect("save");
        fs::write(dir.path().join("broken.hdm.json"), "{").expect("write");
        let list = list_models(dir.path()).expect("list");
        assert_eq!(list.len(), 2);
        let shop_entry = list.iter().find(|s| s.id == "m1").expect("listed");
        assert_eq!((shop_entry.entities, shop_entry.relationships), (2, 1));
        assert!(
            list.iter()
                .find(|s| s.id == "broken")
                .expect("broken")
                .error
                .is_some()
        );
        assert_eq!(
            load_model(&model_path(dir.path(), "m1").expect("path")).expect("load"),
            m
        );
    }

    #[test]
    fn newer_formats_and_unsafe_ids_are_refused() {
        let dir = tempfile::tempdir().expect("tmp");
        let mut m = shop();
        m.id = "../escape".into();
        assert!(matches!(
            save_model(dir.path(), &m),
            Err(StoreError::BadId(_))
        ));
        m.id = "ok".into();
        let path = save_model(dir.path(), &m).expect("save");
        let text = fs::read_to_string(&path)
            .expect("read")
            .replace("\"format_version\": 1", "\"format_version\": 99");
        fs::write(&path, text).expect("write");
        assert!(matches!(load_model(&path), Err(StoreError::TooNew(99))));
    }

    #[test]
    fn versions_and_recoverable_delete() {
        let dir = tempfile::tempdir().expect("tmp");
        let mut m = shop();
        save_model(dir.path(), &m).expect("save");
        save_version(dir.path(), &m, "first").expect("v1");
        std::thread::sleep(std::time::Duration::from_millis(5));
        m.name = "Shop v2".into();
        save_version(dir.path(), &m, "second").expect("v2");
        let versions = list_versions(dir.path(), "m1").expect("versions");
        assert_eq!(
            versions
                .iter()
                .map(|v| v.label.as_str())
                .collect::<Vec<_>>(),
            ["second", "first"]
        );
        let old = load_version(dir.path(), Path::new(&versions[1].path)).expect("load");
        assert_eq!(old.name, "Shop");

        let outside = dir.path().join("x.hdm.json");
        fs::write(&outside, "{}").expect("write");
        assert!(
            load_version(dir.path(), &outside).is_err(),
            "only history files are loaded"
        );

        delete_model(dir.path(), "m1").expect("delete");
        assert!(
            list_models(dir.path())
                .expect("list")
                .iter()
                .all(|s| s.id != "m1")
        );
        assert!(
            list_versions(dir.path(), "m1")
                .expect("versions")
                .iter()
                .any(|v| v.label == "Deleted")
        );
    }

    /// A FIFO with no writer would block a plain read for ever; run `f`
    /// on a thread and fail if it does not return in time.
    #[cfg(unix)]
    fn returns_in_time<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> T {
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let _ = tx.send(f());
        });
        rx.recv_timeout(std::time::Duration::from_secs(5))
            .expect("the read blocked instead of refusing a non-regular file")
    }

    #[cfg(unix)]
    fn mkfifo(path: &Path) {
        let ok = std::process::Command::new("mkfifo")
            .arg(path)
            .status()
            .expect("mkfifo");
        assert!(ok.success());
    }

    /// F44: a model file that is a link to a device or a pipe is refused,
    /// not read without end.
    #[cfg(unix)]
    #[test]
    fn model_files_that_are_not_regular_files_are_refused() {
        let dir = tempfile::tempdir().expect("tmp");
        let models = dir.path().join("models");
        fs::create_dir_all(models.join(".history").join("m1")).expect("mkdir");
        let fifo = models.join("pipe.hdm.json");
        mkfifo(&fifo);
        let p = fifo.clone();
        assert!(returns_in_time(move || load_model(&p).is_err()));
        mkfifo(&models.join(".history").join("m1").join("v.hdm.json"));
        let m = models.clone();
        let versions = returns_in_time(move || list_versions(&m, "m1")).expect("versions");
        assert!(versions.is_empty());
        let zero = models.join("zero.hdm.json");
        std::os::unix::fs::symlink("/dev/zero", &zero).expect("link");
        assert!(returns_in_time(move || load_model(&zero).is_err()));
        // The list reports both, without hanging.
        let m = models.clone();
        let list = returns_in_time(move || list_models(&m)).expect("list");
        assert_eq!(list.len(), 2);
        assert!(list.iter().all(|s| s.error.is_some()));
    }

    /// F34, F58, F65, F66: a symlinked `models/`, `models/.history` or
    /// `models/.history/<id>` from a shared project never receives a save,
    /// a version or a deleted model; nothing lands outside the project.
    #[cfg(unix)]
    #[test]
    fn writes_never_follow_links_out_of_the_project() {
        use std::os::unix::fs::symlink;
        let tmp = tempfile::tempdir().expect("tmp");
        let outside = tmp.path().join("outside");
        fs::create_dir(&outside).expect("mkdir");
        let empty = |what: &str| {
            assert_eq!(
                fs::read_dir(&outside).expect("ls").count(),
                0,
                "{what} wrote outside the project"
            );
        };
        let m = shop();

        // models/.history/<id> is a link.
        let root = tmp.path().join("a.hdw");
        let models = root.join("models");
        save_model(&models, &m).expect("save");
        fs::create_dir_all(models.join(".history")).expect("mkdir");
        symlink(&outside, models.join(".history").join("m1")).expect("link");
        assert!(save_version(&models, &m, "v").is_err());
        empty("save_version");
        assert!(delete_model(&models, "m1").is_err());
        empty("delete_model");
        assert!(models.join("m1.hdm.json").is_file(), "the model stays");
        // An unreadable model is moved as it is: not through the link either.
        fs::write(models.join("m1.hdm.json"), "not json").expect("write");
        assert!(delete_model(&models, "m1").is_err());
        empty("delete_model (raw)");
        assert!(models.join("m1.hdm.json").is_file(), "the file stays");

        // models/.history is a link.
        let root = tmp.path().join("b.hdw");
        let models = root.join("models");
        save_model(&models, &m).expect("save");
        symlink(&outside, models.join(".history")).expect("link");
        assert!(save_version(&models, &m, "v").is_err());
        assert!(delete_model(&models, "m1").is_err());
        empty("history link");
        // A version planted behind the link is not loaded as one.
        fs::create_dir_all(outside.join("m1")).expect("mkdir");
        let planted = outside.join("m1").join("v.hdm.json");
        let file = VersionFile {
            label: "x".into(),
            saved_at: String::new(),
            model: m.clone(),
        };
        fs::write(&planted, serde_json::to_vec(&file).expect("json")).expect("write");
        assert!(
            load_version(
                &models,
                &models.join(".history").join("m1").join("v.hdm.json")
            )
            .is_err()
        );
        fs::remove_dir_all(outside.join("m1")).expect("clean");

        // models/ itself is a link.
        let root = tmp.path().join("c.hdw");
        fs::create_dir(&root).expect("mkdir");
        symlink(&outside, root.join("models")).expect("link");
        assert!(save_model(&root.join("models"), &m).is_err());
        empty("save_model");
    }

    #[test]
    fn import_renames_on_collision_and_export_overwrites_only_when_asked() {
        let dir = tempfile::tempdir().expect("tmp");
        let m = shop();
        let external = dir.path().join("out.hdm.json");
        fs::write(&external, "something else").expect("write");
        let refused = export_model(&m, &external, false).expect_err("exists");
        assert!(refused.to_string().contains("already exists"), "{refused}");
        assert_eq!(
            fs::read_to_string(&external).expect("read"),
            "something else"
        );
        export_model(&m, &external, true).expect("agreed to");
        assert_eq!(load_model(&external).expect("load"), m);
        assert_eq!(fs::read_dir(dir.path()).expect("ls").count(), 1);
        let project = dir.path().join("models");
        assert_eq!(import_model(&project, &external).expect("import").id, "m1");
        assert_eq!(
            import_model(&project, &external).expect("import").id,
            "m1-2"
        );
    }

    /// A file as version 1 of the format wrote it, by the code of that time.
    const VERSION_1: &[u8] = include_bytes!("../tests/data/version1.hdm.json");

    /// `dir/models` with the version 1 file in it.
    fn project_with_version_1(dir: &Path) -> (PathBuf, PathBuf) {
        let models = dir.join("models");
        fs::create_dir(&models).expect("mkdir");
        let path = models.join("m1.hdm.json");
        fs::write(&path, VERSION_1).expect("write");
        (models, path)
    }

    #[test]
    fn version_1_files_stay_as_they_are_until_format_2_is_needed() {
        let dir = tempfile::tempdir().expect("tmp");
        let (models, path) = project_with_version_1(dir.path());
        let mut m = load_model(&path).expect("load");
        assert_eq!(m.required_version(), 1);
        save_model(&models, &m).expect("save");
        assert_eq!(fs::read(&path).expect("read"), VERSION_1);
        assert!(list_versions(&models, "m1").expect("list").is_empty());

        m.entities[0].notes.push("From the import".into());
        save_model(&models, &m).expect("save format 2");
        assert_eq!(load_model(&path).expect("load").format_version, 2);
        let versions = list_versions(&models, "m1").expect("list");
        assert_eq!(versions.len(), 1);
        assert_eq!(versions[0].label, "Before format 2");
        let copy = Path::new(&versions[0].path);
        assert_eq!(fs::read(copy).expect("read"), VERSION_1, "the exact bytes");
        let old = load_version(&models, copy).expect("restore");
        assert!(old.entities[0].notes.is_empty());

        // Once per change of format; later versions come first.
        save_model(&models, &m).expect("save again");
        std::thread::sleep(std::time::Duration::from_millis(5));
        save_version(&models, &m, "later").expect("version");
        let labels: Vec<String> = list_versions(&models, "m1")
            .expect("list")
            .into_iter()
            .map(|v| v.label)
            .collect();
        assert_eq!(labels, ["later", "Before format 2"]);

        // Without the new properties the older format is enough again.
        save_model(&models, &old).expect("save the restored model");
        assert_eq!(fs::read(&path).expect("read"), VERSION_1);
    }

    /// A file that cannot be read as a model, say with the marks of a Git
    /// conflict, may hold work: it stays beside the one that replaces it.
    #[test]
    fn an_unreadable_file_is_kept_beside_the_new_one() {
        let dir = tempfile::tempdir().expect("tmp");
        let (models, path) = project_with_version_1(dir.path());
        let m = load_model(&path).expect("load");
        let text = String::from_utf8(VERSION_1.to_vec()).expect("text");
        let conflict = format!("<<<<<<< HEAD\n{text}=======\n{text}>>>>>>> theirs\n");
        let other = |id: &str| {
            let of_other = DataModel {
                id: id.into(),
                ..m.clone()
            };
            serde_json::to_vec(&of_other).expect("json")
        };
        let kept = || -> Vec<Vec<u8>> {
            let files = fs::read_dir(&models).expect("ls").flatten();
            files
                .filter(|e| e.file_name().to_string_lossy().contains("unreadable"))
                .map(|e| fs::read(e.path()).expect("read"))
                .collect()
        };
        for (n, old) in [
            conflict.into_bytes(),
            b"{\"format_version\": 1}".to_vec(),
            text.replace("\"sqlite\"", "\"later\"").into_bytes(),
            vec![0xff, 0xfe, 0],
            // Readable, but of another model, or refused for its id.
            other("m2"),
            other("../m1"),
        ]
        .into_iter()
        .enumerate()
        {
            fs::write(&path, &old).expect("write");
            save_model(&models, &m).expect("save");
            assert_eq!(load_model(&path).expect("load"), m);
            assert_eq!(kept().len(), n + 1, "one copy each");
            assert!(kept().contains(&old), "the exact bytes");
            save_model(&models, &m).expect("save again");
            assert_eq!(kept().len(), n + 1, "a readable file needs no copy");
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        let list = list_models(&models).expect("list");
        assert_eq!(list.len(), 1, "the copies are not listed as models");
        assert!(list_versions(&models, "m1").expect("versions").is_empty());
    }

    /// Without the copy there is no save.
    #[test]
    fn a_failed_copy_fails_the_save() {
        let dir = tempfile::tempdir().expect("tmp");
        let (models, path) = project_with_version_1(dir.path());
        fs::write(models.join(HISTORY), "in the way").expect("write");
        let mut m = load_model(&path).expect("load");
        save_model(&models, &m).expect("format 1 needs no copy");
        m.entities[0].notes.push("n".into());
        assert!(save_model(&models, &m).is_err());
        assert_eq!(fs::read(&path).expect("read"), VERSION_1);
    }

    #[test]
    fn newer_files_and_unknown_dialects_are_told_apart_and_not_replaced() {
        let dir = tempfile::tempdir().expect("tmp");
        let (models, path) = project_with_version_1(dir.path());
        let m = load_model(&path).expect("load");
        let text = String::from_utf8(VERSION_1.to_vec()).expect("text");
        let newer = text
            .replace("\"format_version\": 1", "\"format_version\": 3")
            .replace("\"sqlite\"", "\"later\"");
        fs::write(&path, &newer).expect("write");
        assert!(matches!(load_model(&path), Err(StoreError::TooNew(3))));
        assert!(matches!(
            save_model(&models, &m),
            Err(StoreError::TooNew(3))
        ));
        assert_eq!(fs::read_to_string(&path).expect("read"), newer);
        fs::write(&path, text.replace("\"sqlite\"", "\"later\"")).expect("write");
        let error = load_model(&path).expect_err("unknown dialect");
        assert!(matches!(&error, StoreError::UnknownDialect(d) if d == "later"));
        assert!(error.to_string().contains("\"later\""), "{error}");
        assert!(import_model(&dir.path().join("other"), &path).is_err());
        assert!(!dir.path().join("other").exists());
    }

    /// A model that could not be opened again is not written.
    #[test]
    fn models_over_the_limit_are_not_saved() {
        let dir = tempfile::tempdir().expect("tmp");
        let (models, path) = project_with_version_1(dir.path());
        let mut m = load_model(&path).expect("load");
        m.description = "x".repeat(MAX_FILE_BYTES as usize);
        assert!(matches!(save_model(&models, &m), Err(StoreError::TooLarge)));
        assert_eq!(fs::read(&path).expect("read"), VERSION_1);
    }
}
