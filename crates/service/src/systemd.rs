//! Starting the background runtime with the OS: a **systemd user unit**
//! on Linux (`~/.config/systemd/user/hds-runtime.service`).
//!
//! The unit starts the runtime when the user logs in and restarts it if it
//! fails. It runs after boot without a login only if the user has turned on
//! *lingering* (`loginctl enable-linger`), which needs an administrator;
//! the app reports which of the two applies and never changes it.
//!
//! Installing writes the unit file and runs `systemctl --user daemon-reload`
//! and `systemctl --user enable --now`. Removing runs `disable --now` and
//! deletes the file, but only a file this module wrote (it carries
//! [`MARKER`]). Nothing here needs administrator rights.
//!
//! Windows (service or Task Scheduler) and macOS (launchd) adapters are not
//! built yet.

use std::path::{Path, PathBuf};
use std::process::Command;

use hds_core::AppPaths;

/// The unit's name.
pub const UNIT: &str = "hds-runtime.service";
/// The first line of a unit this module wrote.
pub const MARKER: &str = "# Written by handuFORGE";

/// The marker written before the product was renamed (ADR-0055): units with
/// it are ours too, and are rewritten with [`MARKER`].
pub const LEGACY_MARKER: &str = "# Written by handu Data Studio";

fn is_ours(text: &str) -> bool {
    text.starts_with(MARKER) || text.starts_with(LEGACY_MARKER)
}

/// Exit status of a runtime stopped by `SIGTERM` after draining. When
/// systemd stops the unit itself the stop is clean (`SuccessExitStatus`);
/// when someone else sent the signal, as a package upgrade does, systemd
/// starts the runtime again (`RestartForceExitStatus`), on the new binary.
pub const EXIT_TERMINATED: u8 = 75;

/// How the runtime starts, as the OS reports it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StartMode {
    /// No unit is installed.
    NotInstalled,
    /// Installed but not enabled: it does not start by itself.
    Manual,
    /// Starts when the user logs in.
    AtLogin,
    /// Starts at boot, before the user logs in (lingering is on).
    AtBoot,
}

impl StartMode {
    pub fn token(self) -> &'static str {
        match self {
            StartMode::NotInstalled => "not_installed",
            StartMode::Manual => "manual",
            StartMode::AtLogin => "at_login",
            StartMode::AtBoot => "at_boot",
        }
    }
}

/// What the OS says about the unit.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServiceStatus {
    pub mode: StartMode,
    /// The unit file exists.
    pub installed: bool,
    /// systemd reports the unit running.
    pub active: bool,
    /// The unit file was written by the app (it may be removed from the app).
    pub ours: bool,
    pub unit_path: PathBuf,
    /// Why the state could not be read in full (for example: no user
    /// session of systemd is reachable).
    pub problem: Option<String>,
}

/// The start-up entry before the app changes it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UnitState {
    /// There is no unit.
    Absent,
    /// The app did not write it; it is left as it is.
    Foreign,
    Ours {
        /// It starts by itself.
        enabled: bool,
        /// It runs, or systemd is about to start it (again).
        active: bool,
    },
}

#[derive(Debug, thiserror::Error)]
pub enum ServiceError {
    #[error("{0}")]
    Io(String),
    #[error("systemctl {args} failed: {message}")]
    Command { args: String, message: String },
    #[error("{0}")]
    Refused(String),
}

/// What a command printed.
struct Answer {
    success: bool,
    stdout: String,
    stderr: String,
}

/// The systemd user-unit adapter. Paths and commands can be replaced for
/// tests.
#[derive(Debug, Clone)]
pub struct SystemdUser {
    pub unit_dir: PathBuf,
    pub systemctl: PathBuf,
    pub loginctl: PathBuf,
    /// The user name for the lingering check.
    pub user: Option<String>,
}

impl SystemdUser {
    /// The adapter for the current user (`$XDG_CONFIG_HOME/systemd/user`,
    /// or `~/.config/systemd/user`). None when no config folder is known.
    pub fn for_current_user() -> Option<Self> {
        let base = directories::BaseDirs::new()?;
        Some(Self {
            unit_dir: base.config_dir().join("systemd").join("user"),
            systemctl: PathBuf::from("systemctl"),
            loginctl: PathBuf::from("loginctl"),
            user: std::env::var("USER").ok().filter(|u| !u.is_empty()),
        })
    }

    pub fn unit_path(&self) -> PathBuf {
        self.unit_dir.join(UNIT)
    }

    fn output(&self, program: &Path, args: &[&str]) -> Result<Answer, ServiceError> {
        let out = Command::new(program)
            .args(args)
            .output()
            .map_err(|e| ServiceError::Command {
                args: args.join(" "),
                message: e.to_string(),
            })?;
        let text = |b: &[u8]| String::from_utf8_lossy(b).trim().to_string();
        Ok(Answer {
            success: out.status.success(),
            stdout: text(&out.stdout),
            stderr: text(&out.stderr),
        })
    }

    fn run(&self, program: &Path, args: &[&str]) -> Result<String, ServiceError> {
        let a = self.output(program, args)?;
        if a.success {
            Ok(a.stdout)
        } else {
            Err(ServiceError::Command {
                args: args.join(" "),
                message: if a.stderr.is_empty() {
                    a.stdout
                } else {
                    a.stderr
                },
            })
        }
    }

    fn systemctl(&self, args: &[&str]) -> Result<String, ServiceError> {
        let mut all = vec!["--user"];
        all.extend_from_slice(args);
        self.run(&self.systemctl, &all)
    }

    /// Ask `is-enabled` or `is-active`. Both exit non-zero for "disabled"
    /// and "inactive": what counts is the word they print. Without one,
    /// systemd could not be asked.
    fn ask(&self, what: &str) -> Result<String, ServiceError> {
        let args = ["--user", what, UNIT];
        let a = self.output(&self.systemctl, &args)?;
        match a.stdout.lines().next() {
            Some(word) => Ok(word.to_string()),
            None => Err(ServiceError::Command {
                args: args.join(" "),
                message: a.stderr,
            }),
        }
    }

    /// What the OS says now.
    pub fn status(&self) -> ServiceStatus {
        let path = self.unit_path();
        let text = std::fs::read_to_string(&path).ok();
        let installed = text.is_some();
        let ours = text.as_deref().is_some_and(is_ours);
        let mut problem = None;
        let mut active = false;
        let mut mode = if installed {
            StartMode::Manual
        } else {
            StartMode::NotInstalled
        };
        if installed {
            match (self.ask("is-enabled"), self.ask("is-active")) {
                (Ok(enabled), Ok(state)) => {
                    active = state == "active";
                    if enabled == "enabled" {
                        mode = if self.lingering() {
                            StartMode::AtBoot
                        } else {
                            StartMode::AtLogin
                        };
                    }
                }
                (Err(e), _) | (_, Err(e)) => {
                    problem = Some(format!(
                        "the user session of systemd could not be asked: {e}"
                    ));
                }
            }
        }
        ServiceStatus {
            mode,
            installed,
            active,
            ours,
            unit_path: path,
            problem,
        }
    }

    /// Whether lingering is on for the user (systemd starts their units at
    /// boot). False when it cannot be told.
    fn lingering(&self) -> bool {
        let Some(user) = &self.user else {
            return false;
        };
        self.run(
            &self.loginctl,
            &["show-user", user, "--property=Linger", "--value"],
        )
        .is_ok_and(|s| s.trim() == "yes")
    }

    /// Write the unit for `binary` and `paths`, then enable and start it.
    /// Refuses to replace a unit the app did not write.
    pub fn install(&self, binary: &Path, paths: &AppPaths) -> Result<ServiceStatus, ServiceError> {
        if let Ok(existing) = std::fs::read_to_string(self.unit_path())
            && !is_ours(&existing)
        {
            return Err(self.not_ours());
        }
        self.write_unit(binary, paths)?;
        self.systemctl(&["daemon-reload"])?;
        self.systemctl(&["enable", "--now", UNIT])?;
        Ok(self.status())
    }

    fn not_ours(&self) -> ServiceError {
        ServiceError::Refused(format!(
            "{} was not written by handuFORGE; it was left as it is",
            self.unit_path().display()
        ))
    }

    /// Put the unit file for `binary` and `paths` in place.
    fn write_unit(&self, binary: &Path, paths: &AppPaths) -> Result<(), ServiceError> {
        let path = self.unit_path();
        let text = unit_text(binary, paths)?;
        std::fs::create_dir_all(&self.unit_dir)
            .map_err(|e| ServiceError::Io(format!("{}: {e}", self.unit_dir.display())))?;
        let tmp = self.unit_dir.join(format!("{UNIT}.new"));
        std::fs::write(&tmp, text)
            .and_then(|_| std::fs::rename(&tmp, &path))
            .map_err(|e| ServiceError::Io(format!("{}: {e}", path.display())))
    }

    /// Whose the unit is, whether it starts by itself and whether it runs,
    /// to give to [`Self::rewrite_unit`]. Fails when the user session of
    /// systemd cannot be asked.
    pub fn unit_state(&self) -> Result<UnitState, ServiceError> {
        let path = self.unit_path();
        let text = match std::fs::read_to_string(&path) {
            Ok(t) => t,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(UnitState::Absent),
            Err(e) if e.kind() == std::io::ErrorKind::InvalidData => return Ok(UnitState::Foreign),
            Err(e) => return Err(ServiceError::Io(format!("{}: {e}", path.display()))),
        };
        if !is_ours(&text) {
            return Ok(UnitState::Foreign);
        }
        Ok(UnitState::Ours {
            enabled: self.ask("is-enabled")? == "enabled",
            active: matches!(
                self.ask("is-active")?.as_str(),
                "active" | "activating" | "reloading"
            ),
        })
    }

    /// Write the unit again for `binary` and `paths`, for data that moved,
    /// and leave it enabled and running as it `was`: unlike
    /// [`Self::install`], one that was off stays off. A unit that is not
    /// there is not made, and one the app did not write is refused.
    ///
    /// The file is in place before systemd is asked for anything, so after
    /// an error from `systemctl` the next start of the unit uses the new
    /// folders, and calling this again completes the rest.
    pub fn rewrite_unit(
        &self,
        binary: &Path,
        paths: &AppPaths,
        was: UnitState,
    ) -> Result<(), ServiceError> {
        let path = self.unit_path();
        match std::fs::read_to_string(&path) {
            Ok(t) if is_ours(&t) => {}
            Ok(_) => return Err(self.not_ours()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::InvalidData => return Err(self.not_ours()),
            Err(e) => return Err(ServiceError::Io(format!("{}: {e}", path.display()))),
        }
        self.write_unit(binary, paths)?;
        self.systemctl(&["daemon-reload"])?;
        if let UnitState::Ours { enabled, active } = was {
            if enabled {
                self.systemctl(&["enable", UNIT])?;
            }
            if active {
                // One that runs with the old folders has to start again.
                self.systemctl(&["restart", UNIT])?;
            }
        }
        Ok(())
    }

    /// Stop and disable the unit and delete its file (only a file the app
    /// wrote). Removing a unit that is not there does nothing.
    pub fn remove(&self) -> Result<ServiceStatus, ServiceError> {
        let path = self.unit_path();
        let Ok(existing) = std::fs::read_to_string(&path) else {
            return Ok(self.status());
        };
        if !is_ours(&existing) {
            return Err(self.not_ours());
        }
        self.systemctl(&["disable", "--now", UNIT])?;
        std::fs::remove_file(&path)
            .map_err(|e| ServiceError::Io(format!("{}: {e}", path.display())))?;
        self.systemctl(&["daemon-reload"])?;
        Ok(self.status())
    }
}

/// One `ExecStart` argument, quoted for systemd: `\` and `"` escaped, and
/// `%` and `$` doubled so they are not expanded.
fn quote(arg: &str) -> Result<String, ServiceError> {
    if arg.chars().any(|c| c.is_control()) {
        return Err(ServiceError::Refused(format!(
            "the path {arg:?} cannot be written into a unit file"
        )));
    }
    let mut out = String::from("\"");
    for c in arg.chars() {
        match c {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '%' => out.push_str("%%"),
            '$' => out.push_str("$$"),
            c => out.push(c),
        }
    }
    out.push('"');
    Ok(out)
}

fn path_arg(p: &Path) -> Result<String, ServiceError> {
    let s = p.to_str().ok_or_else(|| {
        ServiceError::Refused(format!("the path {} is not valid UTF-8", p.display()))
    })?;
    quote(s)
}

/// The unit file's text.
pub fn unit_text(binary: &Path, paths: &AppPaths) -> Result<String, ServiceError> {
    let exec = [
        path_arg(binary)?,
        "run".into(),
        "--data-dir".into(),
        path_arg(&paths.data_dir)?,
        "--log-dir".into(),
        path_arg(&paths.log_dir)?,
        "--cache-dir".into(),
        path_arg(&paths.cache_dir)?,
        "--state-dir".into(),
        path_arg(&paths.state_dir)?,
    ]
    .join(" ");
    Ok(format!(
        "{MARKER}. Remove it in the app: Settings, Background runtime.\n\
         [Unit]\n\
         Description=handuFORGE background runtime (schedules and triggers)\n\
         \n\
         [Service]\n\
         Type=simple\n\
         ExecStart={exec}\n\
         Restart=on-failure\n\
         RestartSec=10\n\
         SuccessExitStatus={EXIT_TERMINATED}\n\
         RestartForceExitStatus={EXIT_TERMINATED}\n\
         TimeoutStopSec=90\n\
         \n\
         [Install]\n\
         WantedBy=default.target\n"
    ))
}

#[cfg(test)]
mod rename_tests {
    use super::*;

    #[test]
    fn units_written_before_the_rename_are_still_ours() {
        assert!(is_ours("# Written by handuFORGE. Remove it in the app"));
        assert!(is_ours(
            "# Written by handu Data Studio. Remove it in the app"
        ));
        assert!(!is_ours("[Unit]\nDescription=someone else's unit"));
    }
}
