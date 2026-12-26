//! Connection sessions through the bridge, with a real app state: changed
//! settings are never left unapplied on an open session, and a saved password
//! is only kept for, and tested against, the server it was saved for. (A
//! separate test binary, so the app state is this test's alone.)

use hds_bridge::api::app;
use hds_bridge::api::connections::{
    self as conns, ConnectionProfileDto, ConnectionSettingsDto, FieldKindDto, OptionDto,
    PasswordAction, SaveConnectionRequest, SupportLevelDto, TlsModeDto,
};

fn settings(file: &str, read_only: bool) -> ConnectionSettingsDto {
    ConnectionSettingsDto {
        driver: "sqlite".into(),
        host: String::new(),
        port: 0,
        database: String::new(),
        username: String::new(),
        file_path: file.into(),
        tls_mode: TlsModeDto::Disable,
        ca_cert_path: String::new(),
        client_cert_path: String::new(),
        client_key_path: String::new(),
        read_only,
        connect_timeout_secs: 15,
        query_timeout_secs: 0,
        auth: String::new(),
        options: vec![],
    }
}

fn save(id: Option<String>, settings: ConnectionSettingsDto) -> String {
    conns::save_connection(SaveConnectionRequest {
        id,
        name: "Shop".into(),
        folder_id: None,
        settings,
        color: None,
        favorite: false,
        tags: vec![],
        description: String::new(),
        password_action: PasswordAction::Keep,
        password: None,
        password_store: "os".into(),
    })
    .expect("save connection")
    .id
}

fn open_ids() -> Vec<String> {
    conns::open_sessions()
        .expect("sessions")
        .into_iter()
        .map(|s| s.profile_id)
        .collect()
}

/// Saves `settings` for the profile `id`, with its password in the file vault.
fn save_as(
    id: Option<&str>,
    name: &str,
    settings: ConnectionSettingsDto,
    action: PasswordAction,
) -> anyhow::Result<ConnectionProfileDto> {
    let password = matches!(action, PasswordAction::Save).then(|| "s3cret".to_string());
    conns::save_connection(SaveConnectionRequest {
        id: id.map(Into::into),
        name: name.into(),
        folder_id: None,
        settings,
        color: Some(format!("#{:06}", name.len())),
        favorite: false,
        tags: vec![],
        description: String::new(),
        password_action: action,
        password,
        password_store: "file".into(),
    })
}

/// "Keep the password" with another server, sign-in or TLS setting would
/// send it there on the next connect. The engine refuses, whatever the form
/// did.
fn a_saved_password_is_kept_only_for_its_server() {
    conns::create_credential_file("a long passphrase".into()).expect("vault");
    let server = || ConnectionSettingsDto {
        driver: "postgres".into(),
        host: "127.0.0.1".into(),
        port: 1,
        username: "me".into(),
        tls_mode: TlsModeDto::VerifyFull,
        ..settings("", false)
    };
    let id = save_as(None, "Shop", server(), PasswordAction::Save)
        .expect("save")
        .id;
    let stored = || {
        conns::connection_tree()
            .expect("tree")
            .connections
            .into_iter()
            .find(|c| c.id == id)
            .expect("profile")
    };

    type Change = (&'static str, fn(&mut ConnectionSettingsDto));
    let changes: [Change; 7] = [
        ("host", |s| s.host = "elsewhere.example".into()),
        ("port", |s| s.port = 2),
        ("TLS mode", |s| s.tls_mode = TlsModeDto::Require),
        ("CA file", |s| s.ca_cert_path = "/tmp/ca.pem".into()),
        ("client certificate", |s| {
            s.client_cert_path = "/tmp/c.pem".into();
            s.client_key_path = "/tmp/k.pem".into();
        }),
        ("engine", |s| {
            s.driver = "mysql".into();
        }),
        ("sign-in", |s| s.auth = "token".into()),
    ];
    for (what, change) in changes {
        let mut moved = server();
        change(&mut moved);
        let e = save_as(Some(&id), "Moved", moved, PasswordAction::Keep)
            .err()
            .unwrap_or_else(|| panic!("another {what} kept the password"))
            .to_string();
        // Another way to sign in is refused earlier: no engine has two yet.
        let reason = match what {
            "sign-in" => "sign-in method",
            _ => "type the password again",
        };
        assert!(e.contains(reason), "{what}: {e}");
        assert!(!e.contains("s3cret"), "{what}");
        let now = stored();
        assert_eq!(now.name, "Shop", "{what}: nothing was saved");
        assert_eq!(now.settings.expect("settings").host, "127.0.0.1", "{what}");
        assert_eq!(now.password_storage, "file", "{what}");
    }

    // The same place under another name, colour or database.
    let other_database = ConnectionSettingsDto {
        database: "archive".into(),
        ..server()
    };
    let kept = save_as(
        Some(&id),
        "Shop archive",
        other_database,
        PasswordAction::Keep,
    )
    .expect("the same server");
    assert_eq!(
        (kept.name.as_str(), kept.password_storage.as_str()),
        ("Shop archive", "file")
    );
    let used = conns::test_connection(server(), None, Some(id.clone())).expect("same server");
    assert_eq!(used.error_kind.as_deref(), Some("connect"));

    // Another server is fine with the password typed again, or without one.
    let moved = || ConnectionSettingsDto {
        port: 2,
        ..server()
    };
    let typed = save_as(Some(&id), "Shop", moved(), PasswordAction::Save).expect("typed again");
    assert_eq!(typed.password_storage, "file");
    let copy = conns::duplicate_connection(id.clone()).expect("copy");
    assert_eq!(copy.password_storage, "file");
    let without = save_as(Some(&id), "Shop", server(), PasswordAction::Clear).expect("without");
    assert_eq!(without.password_storage, "none");
    // Nothing saved, nothing to protect.
    save_as(Some(&id), "Shop", moved(), PasswordAction::Keep).expect("no password");
}

#[test]
fn changed_settings_are_never_left_unapplied_and_saved_passwords_stay_with_their_server() {
    let dir = tempfile::tempdir().expect("tempdir");
    app::init_engine(Some(dir.path().join("data").display().to_string())).expect("engine");
    let db = dir.path().join("shop.sqlite");
    rusqlite::Connection::open(&db)
        .and_then(|c| c.execute_batch("CREATE TABLE t(a INTEGER); INSERT INTO t VALUES (1);"))
        .expect("sqlite");
    let file = db.display().to_string();

    // A writable session; saving the same settings again keeps it open.
    let id = save(None, settings(&file, false));
    conns::connect(id.clone(), None, false, "os".into()).expect("connect");
    save(Some(id.clone()), settings(&file, false));
    assert_eq!(open_ids(), vec![id.clone()]);

    // Saving it as read-only closes the writable session: nothing can keep
    // writing through it until it is opened again with the new settings.
    save(Some(id.clone()), settings(&file, true));
    assert!(open_ids().is_empty(), "the writable session was left open");
    conns::connect(id.clone(), None, false, "os".into()).expect("connect");
    let e = conns::execute_on_connection(id.clone(), None, "INSERT INTO t VALUES (2)".into(), 100)
        .err()
        .expect("a read-only session refuses writes");
    assert!(e.to_string().to_lowercase().contains("read-only"), "{e}");

    conns::reconnect(id.clone()).expect("reconnect with the same settings");

    // A server, not a file: testing with the saved password is refused once
    // the server changes. Nothing listens on the port, so a test that is
    // allowed fails to connect.
    let server = || ConnectionSettingsDto {
        driver: "postgres".into(),
        host: "127.0.0.1".into(),
        port: 1,
        username: "me".into(),
        ..settings("", true)
    };
    let id = save(None, server());
    let mut moved = server();
    moved.host = "elsewhere.example".into();
    assert!(!conns::same_credential_endpoint(
        server(),
        ConnectionSettingsDto {
            host: moved.host.clone(),
            ..server()
        }
    ));
    let e = conns::test_connection(moved, None, Some(id.clone()))
        .err()
        .expect("the saved password must not go to another server");
    assert!(e.to_string().contains("type the password"), "{e}");
    let mut weaker = server();
    weaker.tls_mode = TlsModeDto::Require;
    assert!(
        conns::test_connection(weaker, None, Some(id.clone())).is_err(),
        "a TLS change needs the password typed again"
    );
    // Another database of the same server is the same place.
    let same = || ConnectionSettingsDto {
        host: " 127.0.0.1".into(),
        database: "other".into(),
        ..server()
    };
    assert!(conns::same_credential_endpoint(server(), same()));
    let tried = conns::test_connection(same(), None, Some(id.clone())).expect("same server");
    assert!(!tried.ok);
    assert_eq!(tried.error_kind.as_deref(), Some("connect"));

    let ok = conns::test_connection(settings(&file, true), None, None).expect("file");
    assert!(ok.ok, "{:?}", ok.message);

    // Settings this version does not know are refused, not dropped.
    let with = |auth: &str, options: &[&str]| ConnectionSettingsDto {
        auth: auth.into(),
        options: options
            .iter()
            .map(|k| OptionDto {
                key: k.to_string(),
                value: "x".into(),
            })
            .collect(),
        ..settings(&file, true)
    };
    let refused = |s| match conns::test_connection(s, None, None) {
        Ok(r) => r.message.expect("a reason"),
        Err(e) => e.to_string(),
    };
    assert!(refused(with("kerberos", &[])).contains("kerberos"));
    assert!(refused(with("", &["account"])).contains("account"));
    assert!(refused(with("", &["account", "account"])).contains("twice"));
    // Settings that cannot be read are never the same place.
    let unknown = || ConnectionSettingsDto {
        driver: "nosuch".into(),
        ..settings("", true)
    };
    assert!(!conns::same_credential_endpoint(unknown(), unknown()));

    a_saved_password_is_kept_only_for_its_server();
    for id in open_ids() {
        conns::disconnect(id).expect("disconnect");
    }
    settings_saved_while_connecting_win(&file);
}

/// The settings are saved again, or the profile is deleted, while a connect
/// with the old ones still waits for the database: nothing stays open with
/// the old settings, and they are not written back.
fn settings_saved_while_connecting_win(file: &str) {
    // Connecting reads the file, which waits up to five seconds for the lock.
    let while_connecting = |id: &str, password: Option<&str>, act: &dyn Fn()| {
        let lock = rusqlite::Connection::open(file).expect("sqlite");
        lock.execute_batch("BEGIN EXCLUSIVE").expect("lock");
        let (id, password) = (id.to_string(), password.map(String::from));
        let save = password.is_some();
        let run = std::thread::spawn(move || conns::connect(id, password, save, "file".into()));
        std::thread::sleep(std::time::Duration::from_millis(500));
        act();
        assert!(!run.is_finished(), "the connect did not wait for the file");
        lock.execute_batch("COMMIT").expect("unlock");
        run.join().expect("no panic")
    };
    let stored = |id: &str| {
        let tree = conns::connection_tree().expect("tree");
        tree.connections.into_iter().find(|c| c.id == id)
    };
    for password in [None, Some("typed")] {
        let id = save(None, settings(file, false));
        let r = while_connecting(&id, password, &|| {
            save(Some(id.clone()), settings(file, true));
        });
        assert!(open_ids().is_empty(), "a session with the old settings");
        let r = r.expect("an answer");
        assert!(r.session.is_none());
        let why = r.message.expect("a reason");
        assert!(why.contains("settings changed"), "{why}");
        let now = stored(&id).expect("profile");
        assert!(now.settings.expect("settings").read_only, "written back");
        assert_eq!(now.password_storage, "none", "{password:?}");
        conns::delete_connection(id).expect("delete");

        let id = save(None, settings(file, false));
        let r = while_connecting(&id, password, &|| {
            conns::delete_connection(id.clone()).expect("delete");
        });
        assert!(open_ids().is_empty(), "a session of a deleted connection");
        assert!(r.is_err() || r.is_ok_and(|r| r.session.is_none()));
        assert!(stored(&id).is_none(), "the profile came back");
    }

    // Another name is no other setting; it is kept with the new password.
    let id = save(None, settings(file, false));
    let r = while_connecting(&id, Some("typed"), &|| {
        save_as(
            Some(&id),
            "Renamed",
            settings(file, false),
            PasswordAction::Keep,
        )
        .expect("name");
    });
    assert!(r.expect("connect").session.is_some());
    let now = stored(&id).expect("profile");
    assert_eq!(
        (now.name.as_str(), now.password_storage.as_str()),
        ("Renamed", "file")
    );
    conns::delete_connection(id).expect("delete");
}

/// The app shows what the registry says; it has no list of its own.
#[test]
fn drivers_are_described_in_full() {
    let drivers = conns::list_drivers();
    let tokens: Vec<_> = drivers.iter().map(|d| d.token.as_str()).collect();
    assert_eq!(tokens, ["postgres", "mysql", "mariadb", "sqlite", "duckdb"]);
    for d in &drivers {
        assert!(!d.fields.is_empty() && !d.summary.is_empty(), "{}", d.token);
        assert_eq!(d.auth_methods.is_empty(), d.file_based, "{}", d.token);
        assert_eq!(d.tls_modes.is_empty(), !d.capabilities.tls, "{}", d.token);
        assert!(matches!(d.support.level, SupportLevelDto::Tested));
        assert!(!d.support.versions.is_empty(), "{}", d.token);
    }
    let pg = &drivers[0];
    let port = pg.fields.iter().find(|f| f.key == "port").expect("port");
    assert!(matches!(port.kind, FieldKindDto::Number));
    assert_eq!((port.min, port.max), (Some(1), Some(65_535)));
    assert_eq!(port.default_value, "5432");
    assert!(port.endpoint && port.required);
    assert_eq!(pg.auth_methods[0].secret_label.as_deref(), Some("Password"));
    assert!(pg.sql.explain && pg.sql.routine_arguments);
    let my = &drivers[1].sql;
    assert_eq!((my.lexer.as_str(), my.ident_open.as_str()), ("mysql", "`"));
}

/// Connections of engines this version does not know are left out, and the
/// person is told: before the import, and by its result.
#[test]
fn an_import_says_which_connections_it_leaves_out() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("export.json");
    std::fs::write(
        &path,
        serde_json::json!({
            "format": "handu-connections", "version": 2,
            "exported_at": "2026-01-01T00:00:00Z", "folders": [], "secrets": null,
            "connections": [{ "id": "x", "name": "Lake", "config": { "driver": "no_such_engine" } }],
        })
        .to_string(),
    )
    .expect("write");
    let s = conns::inspect_connections_file(path.display().to_string()).expect("inspect");
    assert_eq!((s.connections, s.skipped.len()), (0, 1));
    assert_eq!(s.skipped[0].name, "Lake");
    assert!(s.skipped[0].reason.contains("no_such_engine"));
}
