use std::path::{Path, PathBuf};

use crate::files::plain;

/// Why the data cannot be moved at the moment. Nothing was changed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Blocked {
    /// A window of the app (or of an earlier version) uses the old folder.
    AppOpen {
        pid: Option<u32>,
    },
    /// Another window is moving the data.
    BeingMoved,
    /// The background runtime has runs in progress, which are not cut short.
    RunsInProgress {
        count: u32,
    },
    RuntimeWontStop {
        pid: Option<u32>,
    },
    NoSpace {
        folder: PathBuf,
        needed: u64,
        free: u64,
    },
    NotWritable {
        folder: PathBuf,
        why: String,
    },
}

impl Blocked {
    /// A fixed word for each kind, for the app's texts.
    pub fn kind(&self) -> &'static str {
        match self {
            Self::AppOpen { .. } => "app_open",
            Self::BeingMoved => "being_moved",
            Self::RunsInProgress { .. } => "runs_in_progress",
            Self::RuntimeWontStop { .. } => "runtime_wont_stop",
            Self::NoSpace { .. } => "no_space",
            Self::NotWritable { .. } => "not_writable",
        }
    }
}

/// A size as people read it.
fn megabytes(bytes: u64) -> String {
    format!("{} MB", bytes.div_ceil(1_000_000))
}

impl std::fmt::Display for Blocked {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let process = |pid: &Option<u32>| pid.map_or(String::new(), |p| format!(" (process {p})"));
        match self {
            Self::AppOpen { pid } => write!(
                f,
                "handuFORGE is open in another window{}. Close it first",
                process(pid)
            ),
            Self::BeingMoved => write!(f, "another handuFORGE window is moving your data"),
            Self::RunsInProgress { count: 1 } => {
                write!(f, "a background run has not finished yet")
            }
            Self::RunsInProgress { count } => {
                write!(f, "{count} background runs have not finished yet")
            }
            Self::RuntimeWontStop { pid } => {
                write!(f, "the background runtime{} does not stop", process(pid))
            }
            Self::NoSpace {
                folder,
                needed,
                free,
            } => write!(
                f,
                "there is not enough space at {}: {} are needed, {} are free",
                folder.display(),
                megabytes(*needed),
                megabytes(*free)
            ),
            Self::NotWritable { folder, why } => {
                write!(f, "{} cannot be written to: {why}", folder.display())
            }
        }
    }
}

/// Why the data was not moved. The old folder is as it was, and in use.
#[derive(Debug, thiserror::Error)]
pub enum RelocateError {
    #[error("{0}")]
    Blocked(Blocked),
    #[error("cancelled")]
    Cancelled,
    #[error("{}: {source}", path.display())]
    Io {
        path: PathBuf,
        source: std::io::Error,
    },
    /// Something wrote to the old folder, twice.
    #[error("{} changed while it was being copied", .0.display())]
    Changed(PathBuf),
    #[error("the copy of {} is not the same as the original", .0.display())]
    NotTheSame(PathBuf),
    /// The data is not as it has to be; the text says what.
    #[error("{0}")]
    Refused(String),
}

pub type Result<T> = std::result::Result<T, RelocateError>;

impl RelocateError {
    pub(crate) fn io(path: impl AsRef<Path>, source: std::io::Error) -> Self {
        Self::Io {
            path: plain(path.as_ref()),
            source,
        }
    }

    /// Something about the file or folder `what`.
    pub(crate) fn about(what: impl AsRef<Path>, why: impl std::fmt::Display) -> Self {
        Self::Refused(format!("{}: {why}", plain(what.as_ref()).display()))
    }
}

/// `map_err` for file operations on `path`.
pub(crate) fn at(path: &Path) -> impl FnOnce(std::io::Error) -> RelocateError + '_ {
    move |e| RelocateError::io(path, e)
}
