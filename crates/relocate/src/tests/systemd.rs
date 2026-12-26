//! The real adapter for the runtime: its socket, and a stand-in for
//! `systemctl`.

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use hds_core::AppPaths;
use hds_service::ipc::{Handler, RpcError, Server};
use hds_service::{RuntimeDir, SystemdUser, systemd};
use serde_json::{Value, json};

use super::runtime::ON;
use super::{World, limits};
use crate::fail;
use crate::state::UnitResult;
use crate::{RuntimeControl, SystemRuntime};

/// A program that notes what it is asked for, and never reaches the
/// systemd of the person who runs the tests.
fn stand_in(dir: &Path, name: &str) -> PathBuf {
    let path = dir.join(name);
    let script = format!(
        "#!/bin/sh\n[ -n \"$HDS_PROBE\" ] && exit 0\necho \"$@\" >> '{log}'\n\
         [ -e '{dir}/silent' ] && exit 1\n\
         case \"$2\" in\n  is-enabled) cat '{dir}/enabled' || echo enabled;;\n\
           is-active) echo active;;\n\
           enable) echo enabled > '{dir}/enabled';;\n\
           disable) echo disabled > '{dir}/enabled';;\n\
           daemon-reload) [ -e '{dir}/broken' ] && exit 1;;\nesac\nexit 0\n",
        log = dir.join(format!("{name}.log")).display(),
        dir = dir.display()
    );
    std::fs::write(&path, script).expect("write");
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    // Another thread may have it open for writing in a child for a moment.
    for _ in 0..200 {
        let run = std::process::Command::new(&path)
            .env("HDS_PROBE", "1")
            .output();
        match run {
            Err(e) if e.raw_os_error() == Some(26) => {
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            _ => break,
        }
    }
    path
}

struct Runtime {
    stop: Arc<AtomicBool>,
}

impl Handler for Runtime {
    fn call(&self, method: &str, params: &Value) -> Result<Value, RpcError> {
        match method {
            "status" => Ok(json!({ "running": 0, "pid": 77 })),
            "shutdown" => {
                assert_eq!(params["drain"], json!(true));
                self.stop.store(true, Ordering::SeqCst);
                Ok(json!({}))
            }
            other => panic!("{other}"),
        }
    }
}

/// The real adapter, with a runtime that answers on its socket and a
/// stand-in for `systemctl`.
#[test]
fn over_the_socket_and_systemd() {
    let w = World::new();
    let (old, to) = w.paths();
    let bin = w.home.join("bin");
    std::fs::create_dir(&bin).expect("bin");
    let systemd = SystemdUser {
        unit_dir: w.home.join("units"),
        systemctl: stand_in(&bin, "systemctl"),
        loginctl: stand_in(&bin, "loginctl"),
        user: None,
    };
    let unit = systemd.unit_path();
    let text = systemd::unit_text(Path::new("/opt/old/hds-runtime"), &old).expect("unit");
    std::fs::create_dir(&systemd.unit_dir).expect("units");
    std::fs::write(&unit, &text).expect("unit");
    let host = SystemRuntime {
        systemd: Some(systemd),
        program: |_: &AppPaths| Ok(PathBuf::from("/opt/new/hds-runtime")),
    };
    let log = || std::fs::read_to_string(bin.join("systemctl.log")).unwrap_or_default();
    assert_eq!(host.running(&old), Ok(None));
    assert_eq!(host.entry(), Ok(ON));

    let server = Server::bind(&RuntimeDir::new(&old.data_dir)).expect("bind");
    let stop = Arc::new(AtomicBool::new(false));
    let thread = std::thread::spawn({
        let stop = Arc::clone(&stop);
        move || server.serve(Arc::new(Runtime { stop: stop.clone() }), stop)
    });
    let running = host.running(&old).expect("ask").expect("runs");
    assert_eq!((running.pid, running.runs), (Some(77), 0));
    std::fs::write(bin.join("systemctl.log"), "").expect("log");
    let mut limits = limits();
    limits.stop = std::time::Duration::from_secs(20);
    let receipt = w.run_with(&host, &limits).expect("move");
    thread.join().expect("the runtime ended");
    assert_eq!(receipt.unit, UnitResult::Done);
    let now = std::fs::read_to_string(&unit).expect("unit");
    assert!(now.contains("/opt/new/hds-runtime"));
    assert!(now.contains(&to.data_dir.display().to_string()), "{now}");
    assert!(!now.contains(&super::old_name()), "{now}");
    assert!(log().contains("restart hds-runtime.service"), "{}", log());

    // The entry cannot be written: the runtime on the old folder goes off.
    let host = SystemRuntime {
        program: |_: &AppPaths| Err("the disk is full".to_string()),
        systemd: host.systemd,
    };
    std::fs::write(&unit, &text).expect("the old one");
    std::fs::write(bin.join("systemctl.log"), "").expect("log");
    assert_eq!(host.rewrite_entry(&to, ON), Err("the disk is full".into()));
    assert!(
        log().contains("disable --now hds-runtime.service"),
        "{}",
        log()
    );
    assert_eq!(std::fs::read_to_string(&unit).expect("unit"), text);

    // Written, but systemd does not read it: it is not turned off.
    let host = SystemRuntime {
        program: |_: &AppPaths| Ok(PathBuf::from("/opt/new/hds-runtime")),
        systemd: host.systemd,
    };
    std::fs::write(bin.join("broken"), "").expect("broken");
    std::fs::write(bin.join("systemctl.log"), "").expect("log");
    assert!(host.rewrite_entry(&to, ON).is_err());
    assert!(!log().contains("disable"), "{}", log());
    host.start_entry().expect("start");
    assert!(log().contains("--user start hds-runtime.service"));
}

/// systemd does not answer while the runtime is stopped, so it is not known
/// that the entry is on, and then the entry cannot be written at once. It is
/// on in the end all the same.
#[test]
fn an_entry_that_was_on_is_on_again() {
    // When systemd answers again: before the entry is written, or only
    // while it is.
    for answers_before in [true, false] {
        let w = World::new();
        let (old, to) = w.paths();
        let bin = w.home.join("bin");
        std::fs::create_dir(&bin).expect("bin");
        let systemd = SystemdUser {
            unit_dir: w.home.join("units"),
            systemctl: stand_in(&bin, "systemctl"),
            loginctl: stand_in(&bin, "loginctl"),
            user: None,
        };
        let text = systemd::unit_text(Path::new("/opt/old/hds-runtime"), &old).expect("unit");
        std::fs::create_dir(&systemd.unit_dir).expect("units");
        std::fs::write(systemd.unit_path(), text).expect("unit");
        let silent = bin.join("silent");
        std::fs::write(&silent, "").expect("silent");
        let full = AtomicBool::new(true);
        let host = SystemRuntime {
            systemd: Some(systemd),
            program: |_: &AppPaths| {
                let _ = std::fs::remove_file(&silent);
                match full.load(Ordering::Relaxed) {
                    true => Err("the disk is full".to_string()),
                    false => Ok(PathBuf::from("/opt/new/hds-runtime")),
                }
            },
        };
        let hook = fail::on({
            let silent = silent.clone();
            move |place| {
                if place == "switched" && answers_before {
                    std::fs::remove_file(&silent).expect("answers");
                }
                Ok(())
            }
        });
        let receipt = w.run_with(&host, &limits()).expect("move");
        drop(hook);
        assert_eq!(receipt.unit, UnitResult::Pending);
        let log = std::fs::read_to_string(bin.join("systemctl.log")).expect("log");
        let off = match answers_before {
            true => "--user disable --now hds-runtime.service",
            false => "--user stop hds-runtime.service",
        };
        assert!(log.contains(off), "the old folder is not used: {log}");

        full.store(false, Ordering::Relaxed);
        let done = crate::finish(&to, &host).expect("finish").expect("left");
        assert_eq!(done.unit, UnitResult::Done);
        assert_eq!(
            host.entry(),
            Ok(ON),
            "{}",
            std::fs::read_to_string(bin.join("systemctl.log")).expect("log")
        );
        let log = std::fs::read_to_string(bin.join("systemctl.log")).expect("log");
        assert!(log.contains("--user restart hds-runtime.service"), "{log}");
    }
}
