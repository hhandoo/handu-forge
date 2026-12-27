//! Starting the engine: a failure is recorded, written to the local log and
//! can be tried again; the settings of other versions survive. (A separate
//! test binary, so the app state is this test's alone.)

use hds_bridge::api::app;

#[test]
fn a_failed_start_is_logged_and_can_be_repeated() {
    let dir = tempfile::tempdir().expect("tmp");
    let root = dir.path().join("root");
    let override_dir = || Some(root.display().to_string());
    assert_eq!(app::startup_progress().stage, "idle");
    let paths = app::startup_paths(override_dir()).expect("paths");
    assert_eq!(paths.data_dir, root.join("data").display().to_string());
    assert!(!paths.logging);

    // Finding the folders belongs to the start: it is shown and timed, and a
    // failure there is one too.
    let e = hds_bridge::state::init(|| {
        assert_eq!(app::startup_progress().stage, "folders");
        std::thread::sleep(std::time::Duration::from_millis(20));
        anyhow::bail!("no home folder")
    })
    .err()
    .expect("no folders");
    assert!(e.to_string().contains("no home folder"), "{e}");
    let p = app::startup_progress();
    assert_eq!(p.stage, "failed");
    assert!(p.elapsed_ms >= 20, "{}", p.elapsed_ms);

    // A file where the data folder should be; the log folder is fine.
    std::fs::create_dir(&root).expect("root");
    std::fs::write(root.join("data"), "in the way").expect("file");
    let e = app::init_engine(override_dir())
        .err()
        .expect("no data folder");
    assert!(e.to_string().contains("director"), "{e}");
    assert_eq!(app::startup_progress().stage, "failed");
    assert!(app::startup_paths(override_dir()).expect("paths").logging);
    let logged = || -> String {
        std::fs::read_dir(root.join("logs"))
            .expect("logs")
            .map(|f| std::fs::read_to_string(f.expect("entry").path()).expect("log"))
            .collect()
    };
    // The log is written by its own thread.
    let until = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while !logged().contains("the engine could not start") {
        assert!(
            std::time::Instant::now() < until,
            "not logged: {}",
            logged()
        );
        std::thread::sleep(std::time::Duration::from_millis(20));
    }

    // The next attempt starts the record again.
    std::fs::remove_file(root.join("data")).expect("remove");
    std::fs::create_dir(root.join("data")).expect("data");
    let settings_of_a_newer_version = r#"{"offline_mode":false,"block_database_connections":true,"mirror":"https://pypi.example"}"#;
    {
        let (store, _) =
            hds_metadata::AppStore::open(&root.join("data/app.sqlite"), &root.join("data/backups"))
                .expect("store");
        let v: serde_json::Value = serde_json::from_str(settings_of_a_newer_version).expect("json");
        store.set_pref("network", &v).expect("pref");
    }
    let status = app::init_engine(override_dir()).expect("second attempt");
    assert_eq!(app::startup_progress().stage, "ready");
    let names: Vec<&str> = status
        .startup_stages
        .iter()
        .map(|s| s.name.as_str())
        .collect();
    assert_eq!(names, ["folders", "logging", "metadata", "settings"]);
    assert!(status.startup_stages.iter().all(|s| s.micros >= 0));

    // Changing a setting keeps what this version does not know.
    let mut net = app::get_network_settings().expect("settings");
    assert!(net.block_database_connections && net.update_checks_enabled);
    net.offline_mode = true;
    net.block_database_connections = false;
    app::set_network_settings(net).expect("change");
    let store = hds_bridge::state::get().expect("state").store.lock();
    let saved: serde_json::Value = store.get_pref("network").expect("read").expect("saved");
    assert_eq!(
        saved,
        serde_json::json!({
            "offline_mode": true, "block_database_connections": false,
            "update_checks_enabled": true, "mirror": "https://pypi.example"
        })
    );
}
