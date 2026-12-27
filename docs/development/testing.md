# Testing

| Layer | Where | Run |
| --- | --- | --- |
| Rust unit/integration | `crates/*/src/**` `#[cfg(test)]` | `cargo test --workspace` |
| Dart packages | `packages/*/test` | `flutter test` in each package |
| App widget tests (FakeEngine) | `apps/desktop/test` | `cd apps/desktop && flutter test` |
| End-to-end through the real Rust engine | `apps/desktop/integration_test` | `xvfb-run flutter test integration_test -d linux` |
| Connectors against real servers | `crates/connectors` (`#[ignore]`d tests) | see below |
| Fixtures | generated in tests into temp dirs | — |

## What is covered

- **core**: path resolution, network policy matrix (offline / update checks / DB block), redaction.
- **metadata**: fresh migration, upgrade with pre-migration backup and row preservation, failed migration rollback leaves the original intact, newer schema refused, preferences and recent projects.
- **relocate**: a whole move from a made-up old folder, each way it can be refused, interrupted or killed, and the old folder compared byte for byte.
- **code_editor** (Dart package): editing rules, undo history, line numbers, Python colors.
- **project**: create/open/rename, refuse overwrite, missing folder recovery, integrity issues, Save As copy (WAL-safe), saved queries and history, newer format refused.
- **credentials** (11 tests): session vault, secret redaction, reference format; sealing round trip, wrong passphrase, tampering, fresh nonces/salts, hostile KDF parameters refused; encrypted credential file create/lock/unlock/delete, 0600 permissions, no plaintext in the file, passphrase change re-encrypts, swapped entries refused.
- **metadata** connections: profile CRUD, credential-store validation, unique copy names, nested folders, cycle refusal, folder deletion keeps connections.
- **connectors** (19 tests, 3 need servers): read-only guard, settings validation, network policy refusing remote but not file drivers, TLS config building; SQLite and DuckDB metadata, describe, preview, limits, read-only and missing files; import/export with and without sealed passwords, invalid files written nothing, duplicate naming. With servers: PostgreSQL and MySQL/MariaDB end to end (metadata, limits with cancellation, scripts, errors, auth failure, read-only, query timeout, cancellation from another thread), PostgreSQL TLS require and verify-full refusing a self-signed certificate.
- **updater** (35 tests): semver/channel selection, drafts and malformed tags skipped, artifact name parsing for every package kind, platform matching, signed-manifest verification (valid, tampered manifest, wrong key, bad encodings, duplicate/path entries), download verification with mock HTTP (hash mismatch deletes file, size limit, untrusted host refused, offline refused, no key refused, cancellation), schedule/skip/remind logic, AppImage replacement keeps `.previous`.
- **file_engine** (26 tests): detection by magic bytes, CSV/TSV/Parquet/JSON/JSONL paging, sort, search, filters, profile, Unicode, 1,500-column CSV, corrupted Parquet error, sort-column injection rejected, interrupt cancels a long query, `httpfs` cannot be auto-installed, spreadsheet header modes/types/formulas/errors, text paging with long lines.
- **data_grid**: page cache, de-duplicated loads, LRU eviction, reset generation, errors.
- **sql_editor**: tokenizer (strings, comments, dollar quotes, numbers, keywords).
- **connections UI** (6 widget tests): empty state, editor test (failure and success) and save with vault password, password prompt on connect, navigator database → schema → groups → objects, details with data preview and columns, delete confirmation, folders and tag/favorite filters, duplicate, status bar session count. End-to-end: SQLite profile through the real engine, metadata, read-only refusal, export never overwriting, import, encrypted credential file.
- **app**: startup, CSV opened in paged grid with sort and close releasing native handles, unsupported files explained, SQL console success and error, offline switch, update prompt offering all four choices without installing.

## The interface

- **Golden pictures** (`apps/desktop/test/golden_test.dart`, `packages/design_system/test`): Linux only. `flutter test --update-goldens test/golden_test.dart` writes them; look at each one before you commit it.
- **Design guard** (`apps/desktop/test/style_literals_test.dart`): no colours, sizes, weights, fonts, corners or capitals written in the app's own code. Its allow-list gives a reason for each exception.
- **Smallest window** (`minimum_window_test.dart`): every workspace at 800 x 560, also with window buttons and a long project name.
- **Python page** (`integration_test/python_ui_test.dart`): environments and packages with the real engine. It is skipped without `HDS_TEST_PYTHON`, also in CI.
- **UI tour** (`integration_test/ui_tour_test.dart`): every workspace with the real engine. `--dart-define=HDS_SHOTS=<folder>` keeps the pictures. `--dart-define=HDS_TOUR_DIR=<empty folder>` keeps its sample project, which the app opens with `HDS_DATA_DIR=<folder>/data`.
- The notebook parts need `HDS_TEST_PYTHON=/path/to/python` (3.11 or newer, with `ipykernel`).

## The Linux window

```bash
scripts/dev/window-harness.sh <bundle> [--session wayland|x11|both] [--scale 1.5] [--out DIR] [scenario ...]
```

It starts a release bundle under a KWin of its own in a virtual display, with its own session bus and folders, uses it with real pointer events and asks KWin what it sees. Nothing opens on your screen. `--scale` needs `--session wayland`. The scenarios are listed in `scripts/dev/window_harness.py`.

`HDS_STARTUP_TRACE=1` prints two lines on stderr, in microseconds since the process began: `hf-native` (window, splash, view, first frame) and `hf-dart` (Dart marks and engine stages). The second is always written to the local log.

## Database servers

Server-dependent connector tests are `#[ignore]`d and skip politely without configuration:

```
HDS_TEST_PG="host=127.0.0.1 port=5432 user=hds password=… dbname=hds_test" \
HDS_TEST_MYSQL="host=127.0.0.1 port=3306 user=hds password=… dbname=hds_test" \
cargo test -p hds-connectors -- --include-ignored
```

The TLS test expects PostgreSQL with `ssl=on` and a certificate not trusted by the system. The MySQL user needs `PROCESS` to cancel queries. CI (`connectors-servers` job) runs them against PostgreSQL 16 (TLS), MySQL 8.4 and MariaDB 11.4 containers. They were verified locally against PostgreSQL 16 and MariaDB 10.11.

## Performance tests

`tests/performance` is reserved for repeatable benchmarks (large CSV/Parquet paging latency, grid frame times). Not yet automated; see DEVELOPMENT_STATUS.md.
