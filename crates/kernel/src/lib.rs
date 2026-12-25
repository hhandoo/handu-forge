//! Python for notebooks (ADR-0025): interpreter discovery, offline
//! virtual environments with planned changes, locks and repair, the
//! protection of the bundled Python (ADR-0065),
//! Jupyter kernels over ZeroMQ (private Unix
//! sockets, or loopback TCP on Windows) with
//! signed messages, cell outputs, `.ipynb` files, notebook trust, the
//! `hds` Python SDK, and the bundled JRE and Spark (ADR-0053).

pub mod bundle;
pub mod discover;
pub mod env;
pub mod error;
pub mod integrity;
pub mod kernel;
mod lock;
pub mod notebook;
pub mod ops;
pub mod output;
mod process;
pub mod python;
mod record;
pub mod relocate;
pub mod runtime_copy;
pub mod sdk;
pub mod spark;
pub mod target;
pub mod trust;
pub mod wire;

pub use env::{DeletedEnv, EnvInfo, EnvState, EnvStore, NewEnv, Package, Rebuild, Recreated};
pub use error::{KernelError, KernelResult};
pub use integrity::{Damage, Integrity};
pub use kernel::{
    ExecStatus, ExecuteHandler, ExecuteOutcome, Kernel, KernelLimits, KernelSpec, LIMITS_ENFORCED,
    NETWORK_BLOCK_AVAILABLE, create_private_dir,
};
pub use notebook::{Cell, CellType, Notebook};
pub use ops::{Applied, OpCtx, Phase, Plan, PlanItem, Progress, Request, Source};
pub use output::{Output, OutputCollector};
pub use process::CancelToken;
pub use python::PythonInfo;
pub use record::{Base, BaseKind, Change, EnvRecord};
pub use sdk::SdkRequest;
pub use spark::SparkRuntime;
pub use target::{EnvTarget, Protected};
pub use trust::TrustStore;
