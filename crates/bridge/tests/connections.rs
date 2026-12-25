//! Connection sessions through the bridge, with a real app state: changed
//! settings are never left unapplied on an open session, and a saved password
//! is only tested against the server it was saved for. (A separate test
//! binary, so the app state is this test's alone.)

use hds_bridge::api::app;
use hds_bridge::api::connections::{
    self as conns, ConnectionSettingsDto, FieldKindDto, OptionDto, PasswordAction,
    SaveConnectionRequest, SupportLevelDto, TlsModeDto,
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
