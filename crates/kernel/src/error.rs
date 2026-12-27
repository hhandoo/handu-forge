use std::path::{Path, PathBuf};

#[derive(Debug, thiserror::Error)]
pub enum KernelError {
    #[error("{0}")]
    Invalid(String),
    #[error("{0}")]
    NoPython(String),
    /// A Python command failed; the message holds the end of its error output.
    #[error("{0}")]
    Python(String),
    #[error("the kernel did not start: {0}")]
    Start(String),
    #[error("the kernel stopped unexpectedly ({0}); restart it to continue")]
    Died(String),
    #[error("the kernel is not running; start or restart it")]
    NotRunning,
    #[error("timed out {0}")]
    Timeout(String),
    #[error("kernel protocol error: {0}")]
    Protocol(String),
    #[error("not a valid notebook: {0}")]
    Notebook(String),
    #[error("{0}")]
    Unsupported(String),
    /// The operation would change the Python that came with the app, or a
    /// folder that is not one of the app's environments.
    #[error("{0}")]
    Protected(String),
    /// Someone else works on or with the environment.
    #[error("{0}")]
    Busy(String),
    /// The environment is no longer as it was when a change was planned.
    #[error("{0}")]
    Stale(String),
    /// The app runs from an AppImage, whose Python is gone when the app
    /// closes: an environment needs a private copy of it, and the person has
    /// to agree to that.
    #[error(
        "environments need a copy of the bundled Python that stays when the app is closed ({} MB)",
        bytes.div_ceil(1_000_000)
    )]
    RuntimeCopyNeeded { bytes: u64 },
    #[error("cancelled")]
    Cancelled,
    #[error("{0} already exists")]
    Exists(String),
    #[error("{0} was not found")]
    NotFound(String),
    #[error("{}: {source}", path.display())]
    Io {
        path: PathBuf,
        source: std::io::Error,
    },
}

impl KernelError {
    pub fn io(path: impl AsRef<Path>, source: std::io::Error) -> Self {
        Self::Io {
            path: path.as_ref().to_path_buf(),
            source,
        }
    }
}

impl From<zeromq::ZmqError> for KernelError {
    fn from(e: zeromq::ZmqError) -> Self {
        Self::Protocol(e.to_string())
    }
}

pub type KernelResult<T> = Result<T, KernelError>;
