//! Saved profiles and export files keep their bytes: the settings JSON that
//! handuFORGE 0.2.1 wrote for each database is read and written unchanged,
//! so a profile saved now opens there too. The names in it (`my_sql`,
//! `maria_db`, `duck_db`) are not the driver tokens (`mysql`, `mariadb`,
//! `duckdb`).

use hds_connectors::{ConnectionConfig, Driver, TlsMode};

/// `(driver, what 0.2.1 wrote)`.
fn golden() -> Vec<(Driver, &'static str)> {
    vec![
        (
            Driver::Postgres,
            r#"{"driver":"postgres","host":"db.internal","port":5433,"database":"sales","username":"app","file_path":"","tls":{"mode":"verify_full","ca_cert_path":"/etc/ssl/ca.pem","client_cert_path":"/home/me/c.pem","client_key_path":"/home/me/k.pem"},"read_only":true,"connect_timeout_secs":20,"query_timeout_secs":60}"#,
        ),
        (
            Driver::MySql,
            r#"{"driver":"my_sql","host":"localhost","port":3306,"database":"","username":"root","file_path":"","tls":{"mode":"require","ca_cert_path":"","client_cert_path":"","client_key_path":""},"read_only":false,"connect_timeout_secs":15,"query_timeout_secs":0}"#,
        ),
        (
            Driver::MariaDb,
            r#"{"driver":"maria_db","host":"10.0.0.7","port":3307,"database":"shop","username":"app","file_path":"","tls":{"mode":"disable","ca_cert_path":"","client_cert_path":"","client_key_path":""},"read_only":false,"connect_timeout_secs":15,"query_timeout_secs":0}"#,
        ),
        (
            Driver::Sqlite,
            r#"{"driver":"sqlite","host":"","port":0,"database":"","username":"","file_path":"/data/app.db","tls":{"mode":"verify_full","ca_cert_path":"","client_cert_path":"","client_key_path":""},"read_only":true,"connect_timeout_secs":15,"query_timeout_secs":0}"#,
        ),
        (
            Driver::DuckDb,
            r#"{"driver":"duck_db","host":"","port":0,"database":"","username":"","file_path":"/data/facts.duckdb","tls":{"mode":"verify_full","ca_cert_path":"","client_cert_path":"","client_key_path":""},"read_only":false,"connect_timeout_secs":15,"query_timeout_secs":0}"#,
        ),
    ]
}

#[test]
fn settings_written_by_0_2_1_round_trip_byte_for_byte() {
    for (driver, json) in golden() {
        let cfg: ConnectionConfig = serde_json::from_str(json).expect(json);
        assert_eq!(cfg.driver, driver);
        assert_eq!(serde_json::to_string(&cfg).expect("write"), json);
        // Profiles are stored as a JSON value.
        let value = serde_json::to_value(&cfg).expect("value");
        assert_eq!(
            value,
            serde_json::from_str::<serde_json::Value>(json).expect(json)
        );
        let again: ConnectionConfig = serde_json::from_value(value).expect("read");
        assert_eq!(again, cfg);
        cfg.validate().expect("complete settings");
    }
}

#[test]
fn new_settings_are_written_as_0_2_1_wrote_them() {
    let mut pg = ConnectionConfig::new(Driver::Postgres);
    assert_eq!(pg.tls.mode, TlsMode::VerifyFull);
    pg.username = "app".into();
    assert_eq!(
        serde_json::to_string(&pg).expect("write"),
        r#"{"driver":"postgres","host":"localhost","port":5432,"database":"","username":"app","file_path":"","tls":{"mode":"verify_full","ca_cert_path":"","client_cert_path":"","client_key_path":""},"read_only":false,"connect_timeout_secs":15,"query_timeout_secs":0}"#
    );
    assert_eq!(
        serde_json::to_string(&ConnectionConfig::new(Driver::MariaDb)).expect("write"),
        r#"{"driver":"maria_db","host":"localhost","port":3306,"database":"","username":"","file_path":"","tls":{"mode":"verify_full","ca_cert_path":"","client_cert_path":"","client_key_path":""},"read_only":false,"connect_timeout_secs":15,"query_timeout_secs":0}"#
    );
}
