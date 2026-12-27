//! The background runtime and its start-up entry.

use hds_core::AppPaths;
use hds_service::{Client, IpcError, RuntimeDir, UnitState};
use serde_json::{Value, json};

/// A runtime that answers.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Running {
    pub pid: Option<u32>,
    /// Runs in progress.
    pub runs: u32,
}

/// The background runtime and its start-up entry (another one in tests).
pub trait RuntimeControl {
    /// The runtime that uses the data of `legacy`; `None` when none runs.
    fn running(&self, legacy: &AppPaths) -> Result<Option<Running>, String>;
    /// Ask it to stop once its runs have ended.
    fn drain(&self, legacy: &AppPaths) -> Result<(), String>;
    /// The start-up entry as it is. An error is not "off".
    fn entry(&self) -> Result<UnitState, String>;
    /// Start the entry as it is, after a move that did not work.
    fn start_entry(&self) -> Result<(), String>;
    /// Write the entry for the folders `to`, and leave it on and running as
    /// it `was`. After an error it may be off: it is to be called again
    /// with the same `was`.
    fn rewrite_entry(&self, to: &AppPaths, was: UnitState) -> Result<(), String>;
}

/// [`RuntimeControl`] over the runtime's local socket and systemd. What
/// systemd does is reached only through the given adapter.
pub struct SystemRuntime<F> {
    /// None where the app has no start-up entry (Windows, macOS).
    pub systemd: Option<hds_service::SystemdUser>,
    /// The program the entry for the given folders starts. It may have to
    /// copy it into them first.
    pub program: F,
}

impl<F> RuntimeControl for SystemRuntime<F>
where
    F: Fn(&AppPaths) -> Result<std::path::PathBuf, String>,
{
    fn running(&self, legacy: &AppPaths) -> Result<Option<Running>, String> {
        let client = Client::new(RuntimeDir::new(&legacy.data_dir));
        match client.call("status", Value::Null) {
            Ok(status) => {
                let number = |key: &str| {
                    status
                        .get(key)
                        .and_then(Value::as_u64)
                        .and_then(|n| u32::try_from(n).ok())
                };
                Ok(Some(Running {
                    pid: number("pid"),
                    runs: number("running")
                        .ok_or("the background runtime did not say whether it is busy")?,
                }))
            }
            Err(IpcError::NotRunning | IpcError::Unsupported) => Ok(None),
            Err(e) => Err(e.to_string()),
        }
    }

    fn drain(&self, legacy: &AppPaths) -> Result<(), String> {
        let client = Client::new(RuntimeDir::new(&legacy.data_dir));
        match client.call("shutdown", json!({ "drain": true })) {
            Ok(_) | Err(IpcError::NotRunning) => Ok(()),
            Err(e) => Err(e.to_string()),
        }
    }

    fn entry(&self) -> Result<UnitState, String> {
        match &self.systemd {
            Some(s) => s.unit_state().map_err(|e| e.to_string()),
            None => Ok(UnitState::Absent),
        }
    }

    fn start_entry(&self) -> Result<(), String> {
        self.systemctl(&["start", hds_service::systemd::UNIT])
    }

    fn rewrite_entry(&self, to: &AppPaths, was: UnitState) -> Result<(), String> {
        let Some(systemd) = &self.systemd else {
            return Ok(());
        };
        let done = (self.program)(to).and_then(|program| {
            systemd
                .rewrite_unit(&program, to, was)
                .map_err(|e| e.to_string())
        });
        if done.is_err() && self.names_other_folders(to) {
            // The entry would start a runtime on the old folder, beside the
            // app on the new one, and both would run the schedules.
            let known_on = matches!(was, UnitState::Ours { enabled: true, .. });
            let how: &[&str] = match systemd.unit_state() {
                // The caller does not know that it was on, and would leave
                // it off for good: it is only stopped.
                Ok(UnitState::Ours { enabled: true, .. }) if !known_on => &["stop"],
                Ok(UnitState::Ours { .. }) => &["disable", "--now"],
                _ => &[],
            };
            if !how.is_empty() {
                let _ = self.systemctl(&[how, &[hds_service::systemd::UNIT]].concat());
            }
        }
        done
    }
}

impl<F> SystemRuntime<F> {
    fn systemctl(&self, args: &[&str]) -> Result<(), String> {
        let Some(systemd) = &self.systemd else {
            return Ok(());
        };
        let out = std::process::Command::new(&systemd.systemctl)
            .arg("--user")
            .args(args)
            .output()
            .map_err(|e| format!("systemctl: {e}"))?;
        if out.status.success() {
            Ok(())
        } else {
            Err(format!(
                "systemctl {}: {}",
                args.join(" "),
                String::from_utf8_lossy(&out.stderr).trim()
            ))
        }
    }

    /// Whether the entry's file is still the one from before the move.
    fn names_other_folders(&self, to: &AppPaths) -> bool {
        let Some(systemd) = &self.systemd else {
            return false;
        };
        let wanted = hds_service::systemd::unit_text(std::path::Path::new("x"), to);
        let folders = |text: &str| {
            text.split_once("--data-dir")
                .and_then(|(_, rest)| rest.lines().next())
                .map(str::to_string)
        };
        let written = std::fs::read_to_string(systemd.unit_path()).ok();
        match (wanted, written) {
            (Ok(wanted), Some(written)) => folders(&wanted) != folders(&written),
            _ => true,
        }
    }
}
