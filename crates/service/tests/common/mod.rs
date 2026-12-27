//! Starting the real `hds-runtime` without touching anything of the person
//! who runs the tests.

use std::path::Path;
use std::process::Command;

/// The runtime program with `home` as its home folder. Its session bus is a
/// socket that does not exist, so it never reaches the keyring or the systemd
/// of the desktop session, and no folder comes from the environment.
pub fn hds_runtime(home: &Path) -> Command {
    let mut c = Command::new(env!("CARGO_BIN_EXE_hds-runtime"));
    c.env("HOME", home)
        .env(
            "DBUS_SESSION_BUS_ADDRESS",
            format!("unix:path={}", home.join("no-session-bus").display()),
        )
        .env("XDG_RUNTIME_DIR", home);
    for name in [
        "HDS_DATA_DIR",
        "HDS_PYTHON",
        "XDG_CONFIG_HOME",
        "XDG_DATA_HOME",
        "XDG_STATE_HOME",
        "XDG_CACHE_HOME",
    ] {
        c.env_remove(name);
    }
    c
}
