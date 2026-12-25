# ADR-0064: Databases are descriptors

- **Status:** Accepted
- **Date:** 2026-12-25

## Context

What the app knew about each database was spread over `match` statements in many crates and in the interface. Adding one meant finding all of them, and a forgotten one failed silently.

## Decision

- **One descriptor per database.** `EngineDescriptor` (`crates/connectors/src/registry.rs`, one file each in `src/engines/`) holds the form fields, sign-in methods, TLS modes, capabilities, SQL rules, modeling support, how strong read-only is, and which versions were tested. An `Adapter` (`src/adapters/`) speaks a protocol, and databases can share one.
- **`Driver` is a handle to a descriptor.** Code asks it for facts. `crates/connectors/tests/no_scattered_driver_matches.rs` limits which files may name a database.
- **The interface is drawn from it.** The list of database types, the connection form, and SQL Studio's lexer, quotes, plans and routine arguments come from the engine. A lexer the app does not know is read with the general rules, and the engine's own check for changes still applies.
- **Stored settings stay as 0.2.1 wrote them.** Sign-in method and options are written only when they differ from the default. Secrets are never form fields.
- **`credential_scope` is the only rule for using a saved password again**, for saving as well as testing. It covers server, port, sign-in and TLS. A changed user name or database counts as the same place. Saving with "keep password" and another scope is refused by the engine, not only by the form.
- **A session keeps the settings it was opened with.** Settings are compared again before a session is kept or a password stored. SQL Studio binds checked statements to the session, not only to the connection.
- **"Tested" names a run.** A descriptor may say so only for versions in TEST_REPORT.md.
- **Pipeline review** always checks a fixed set of five databases plus the connection's own, so that a new database does not make reviewed pipelines ask again. SQL on a connection of an unknown type asks for approval.

## Consequences

- No database was added by this change: PostgreSQL, MySQL, MariaDB, SQLite and DuckDB.
- Not tested: MySQL and MariaDB over TLS, and PostgreSQL sign-in with a client certificate. The app says so in the list of types.
- One connection of an unknown type still makes a whole export file unreadable.
