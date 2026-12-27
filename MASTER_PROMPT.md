# Master prompt: handover to a new Claude session

_Updated 2026-12-27. **Version 0.3.0 (rounds A and B) is published: read "0.3.0: round B" and "0.3.0: round A" in [DEVELOPMENT_STATUS.md](DEVELOPMENT_STATUS.md) for what is in it. Round C was postponed by the owner; start it only when they ask.** This file is for a new Claude Code session, also on a new machine. It records what was done, what is left, how the owner wants work done, and how to test locally. Everything that was pushed is in the repository on GitHub. Commits on `dev` that were not pushed are only on the computer where they were made: compare `git log origin/dev..dev` there before you change machines. Check the live state before acting on anything that may have moved._

---

## 1. Paste this into the new session

First, on the new machine:

```bash
git clone -b dev https://github.com/hhandoo/handu-forge.git
```

Then start Claude Code in that folder and paste:

> You are continuing development of handuFORGE in this repository, on a new machine. Read, in order: CLAUDE.md, MASTER_PROMPT.md (all of it), and the "Starting a new session", "0.3.0: round B", "0.3.0: round A" and "Next steps" sections at the top of DEVELOPMENT_STATUS.md. Then check the live state: `git log --oneline -15`, the latest release (0.3.0 when this was written), and whether a dev → main pull request is open. Check which tools from MASTER_PROMPT.md section 8 are missing here and ask me before installing any. Report what you find in a few lines, then continue with the first unfinished item in section 5 of MASTER_PROMPT.md. Work and test locally first. Do not push, open or merge pull requests, or publish anything without asking me. Follow CLAUDE.md's rules exactly: never fabricate, never claim a test passed that you did not see pass.

---

## 2. The product

**handuFORGE** (formerly "handu Data Studio") is a local-first desktop data workbench, licensed Apache-2.0: a Flutter UI over a Rust engine, using flutter_rust_bridge 2.13.0 and DuckDB. It has no accounts, no telemetry and no cloud. Network use is limited to user-configured databases, update checks against GitHub Releases, and Git sync the user starts. See README.md for the workspaces and docs/architecture/network-policy.md for the network rules.

- **Repository:** https://github.com/hhandoo/handu-forge. It was renamed from `handu-data-studio`, so an old clone's `origin` may still point at the old name: `git remote set-url origin https://github.com/hhandoo/handu-forge`.
- **Layout:**
  - `crates/*`: Rust domain crates. `crates/bridge` is the only FFI surface.
  - `apps/desktop`: the Flutter app. Widgets render controller state; controllers call the abstract `Engine`; tests use `test/fake_engine.dart`.
  - `packages/*`: Dart packages (design_system, data_grid, code_editor, sql_editor).
- **Crates:** core, relocate (move of old data), metadata, project, credentials, updater, file_engine, connectors, modeler, prep, scheduler, runtime, service (`hds-runtime` binary), kernel (Jupyter), warehouse, git, governance (catalogue, lineage, quality), bridge.
- **Workspaces, all built:** Data Explorer, Connections (PostgreSQL, MySQL/MariaDB, SQLite, DuckDB), SQL Studio, Notebooks, Python, Data Preparation, Data Modeler, Pipelines, Schedules (plus a background runtime on Linux), Source Control, Warehouse, Catalogue.
  - Python 3.12 with ipykernel, pandas and pyarrow, a Temurin 17 JRE and Spark 4.2.1 are bundled in the Linux packages.
- **Settings > About > Components** (new in 0.2.0) lists the real version of every technology. `handu_forge --print-components` prints the same list.

## 3. Releases and where things stand

| Version | Date | Platforms | Notes |
| --- | --- | --- | --- |
| 0.1.0-alpha.1/.3/.4 | 2026-12-15 to 18 | Linux, Windows, macOS (arm64 and x64) | Old name "handu Data Studio". These users cannot update in-app and must reinstall. |
| 0.2.0-alpha.1/.2 | 2026-12-22 | Linux | Rebrand to handuFORGE; Linux-only pipeline (ADR-0056) |
| 0.2.0-alpha.3 | 2026-12-24 | Linux | Security-scan fixes F4–F66 and C3–C106, licence items L3 and L5 (ADR-0059) |
| **0.2.0** (first stable) | 2026-12-24 | Linux | Pull request #25, merged as `68c1e5b`. Includes the Components list (planned as alpha.4 and folded in), the HDS-141 CI database tests, and a release-notes fix. |
| **0.2.1** | 2026-12-25 | Linux, Windows x64, macOS arm64 | Pull request #26, merged as `41edcc1`. Its CHANGELOG section is dated 2026-12-24. |
| **0.3.0** | 2026-12-27 | Linux, Windows x64, macOS arm64 | Pull requests #28 and #29, merged as `a98887c` and `1d473a2`. |

**0.2.0 is published** and its files were checked (TEST_REPORT.md, "Release 0.2.0").

**0.2.1 is published** (https://github.com/hhandoo/handu-forge/releases/tag/v0.2.1) and its files were checked (TEST_REPORT.md, "Release 0.2.1"). It took three CI runs. Nobody has yet used the Windows or macOS app by hand.

**0.3.0 is published** (https://github.com/hhandoo/handu-forge/releases/tag/v0.3.0) and its files were checked (TEST_REPORT.md, "Release 0.3.0"). The first release run stopped at a wrong check (HDS-263). Nobody has yet used it by hand on Windows or macOS. Round A (one title bar on Linux, the new design, edits that are kept, the driver registry, the sealed Python) was built and tested on Linux on 2026-12-25 and 26; round B (own folders and the move of old data, the Python page, the code editor, the Data Modeler rework) on 2026-12-26; the release review and its fixes on 2026-12-27.

## 4. Done recently, in short

**2026-12-27: release review of 0.3.0** (HDS-243, HDS-245 to 252; TEST_REPORT.md, "Release checks of 0.3.0")

- Rule that new code must keep: whatever writes files of the open project from the app goes through `AppController.changeFiles`, and a page that edits a project file registers an `OpenDocument`.

**2026-12-26: round B of 0.3.0** (CHANGELOG 0.3.0, ADR-0062, 0067, 0070 and 0072, HDS-204 to 244)

- What was built, and what was not tried: DEVELOPMENT_STATUS.md, "0.3.0: round B". The runs: TEST_REPORT.md, "Round B of the next version".
- Rules that new code must keep: ask `AppPaths` for every folder; never offer to delete an old data folder while `old_folder_needed()` is true, and show the notes of the receipt; take the lock of an environment before changing it; a type in a model belongs to a dialect or is portable.
- The owner's real data has not been moved. A private copy was, as a test; the app will offer the move at the first start of the new version.

**2026-12-25 and 26: round A of 0.3.0** (CHANGELOG 0.3.0, ADR-0061 and 0063 to 0065, HDS-148 to 203)

- What was built, and what was not tried: DEVELOPMENT_STATUS.md, "0.3.0: round A". The runs: TEST_REPORT.md, "Round A of the next version".
- Rules that new code must keep: `docs/DESIGN.md` for everything that is drawn, with a test that finds literal colors, sizes and fonts; `DocumentSaver` for every document that saves itself; and nothing that was asked for in one project may happen in the next (`_checkProject` in the modeler, recipe and pipeline controllers).
- New tools: `scripts/dev/window-harness.sh` for the Linux window, and `scripts/dev/verify-local.sh` now also checks former names and icons.

**2026-12-24 and 25: 0.2.1** (ADR-0060, CHANGELOG 0.2.1)

- Windows and macOS CI jobs that test, package, install and check the app; the release publishes those files.
- HDS-123: on Windows, pipeline SQL runs only in a fixed list of checked forms.
- HDS-142: an unused Android library is out of the desktop bundle.
- HDS-144: DuckDB exports never worked on Windows, because the app kept the temporary file open. Fixed in `crates/file_engine/src/export.rs`.
- macOS: no App Sandbox; data of the 0.1.0 alphas is copied once.
- HDS-146: on macOS an export could be led through a link to overwrite another file. DuckDB now writes in a private folder there. Fixed together with a fault in `package-windows.sh` and two tests that could not pass on macOS (TEST_REPORT.md, "Checks on the new machine for 0.2.1").
- `scripts/dev/cross-check.sh` and `scripts/dev/windows-tests.sh` (section 8).

**2026-12-22 to 24: 0.2.0**

Full details are in CHANGELOG.md, TEST_REPORT.md and ISSUE_REGISTER.md.

- **Security scan** (docs/security/scan-2026-12-22.md): findings F4–F66 and candidates C3–C106 fixed or recorded. ADR-0059 covers paths from content others wrote and confined SQL:
  - `hds_core::local_path` and `fs_guard`;
  - `hds_file_engine::confined` and `sql_guard`.

  Open remainders are HDS-123 to HDS-140.
- **Licence review** (docs/legal/licence-review-2026-12-22.md): L3 and L5 done; the others need counsel (section 6).
- **CI** (.github/workflows/ci.yml) runs only on the dev → main pull request, in jobs that run one after the other (`windows` and `macos` follow these two since 0.2.1):
  - `rust`: fmt, clippy, tests, then PostgreSQL 16 (TLS), MySQL 8.4 and MariaDB 11.4. The governance and service database tests run there too (HDS-141). MSRV 1.89.
  - `app`: Dart checks, licences, end-to-end tests under Xvfb, the release build, and a smoke test that includes the components check.
- **Release** (release.yml) packages exactly the bundle CI tested; nothing is rebuilt.
  - Jobs: prepare, package, signing-tool, publish.
  - The release notes now take exactly this version's CHANGELOG section; before, a regex took every 0.2.0-alpha section.
- **Fixes after CI failures:**
  - MySQL 8 binary log: `log_bin_trust_function_creators` set in CI.
  - Scheduler file-arrival test race: the test file is now written whole.
- **Components list:** reviewed twice independently, then seen in a real release build and in the package layout. Screenshots were checked; TEST_REPORT has a section on it.
- **Test counts:** the workspace suite passes 631 tests with 18 ignored (TEST_REPORT, "Test counts explained").

## 5. What is left, in order

1. **Round C** (more databases, code help in notebooks, online package search, final security review), postponed by the owner on 2026-12-26. Start it only when they ask.
2. **Try 0.3.0 by hand on Windows and macOS**, with the move of the data of 0.2.1 first. CI only installs or opens the app and checks that it runs for 15 seconds. Look at the first start with the system's warning, a connection, a query, an export and a notebook with your own Python.
3. **Keep the owner's decisions for 0.2.1**; they are final:
   - No bundled Python, Java or Spark, and no background runtime, on Windows and macOS; they show as "planned".
   - Unsigned Windows installer, ad-hoc signed macOS app.
   - No macOS Intel build.

   For the next release: a full CI run takes about 3 hours. `main` has no rule that enforces green checks, so do not merge before all four jobs pass.
4. **Android** has never been built. It is a porting project, not a release step: notebooks, Spark, the background runtime and the OS credential vault are desktop-only. Plan it separately with the owner.
5. **Open issues** (ISSUE_REGISTER.md; none Critical; those of 0.3.0 are HDS-191 to 195, 210, 221, 227 to 229, 232 to 235, 251, 252 and 260 to 262):
   - **HDS-113 / HDS-114** (window frame and desktop integration): fixed, but not yet seen on a real KDE desktop. The owner can check on their machine.
   - **HDS-117** (release supply chain): partly fixed. Whether to stop using cached builds in release CI is the owner's decision.
   - **Windows-only:** HDS-041 (no cell interrupt) and HDS-125 (unencrypted loopback kernel channel). Not decided yet.
   - **HDS-115:** `cargo audit` warnings, allowed in CI's audit list.
   - **HDS-143:** macOS may ask again for saved passwords after an update, until the app has a Developer ID.
   - **HDS-145:** on Windows a DuckDB file cannot be open in two places at once, such as a connection and a scheduled pipeline.
   - **HDS-147:** on macOS, recipe exports to some network drives may fail.
   - **HDS-124 to HDS-134:** Low or Medium remainders of the security fixes, each with its gap described.
   - **HDS-136 to HDS-140:** behaviour changes, by design.
   - **HDS-141:** the bundle, Spark and old-Python tests still skip silently when their variables are unset.
6. **The owner's own items:**
   - Check that the `HDS_GITHUB_REPOSITORY` Actions variable names `handu-forge`, if it is set.
   - Branch protection on `main` requiring all four checks: Rust, App, Windows and macOS (ADR-0060).
   - Dependabot pull requests #11 to #18 are open against `dev`.

## 6. Decisions only the owner (or counsel) can make

- **Licences:** items L1–L4, L13 and L14 in docs/legal/licence-review-2026-12-22.md.
- **Legal:** export-control classification, the JRE source offer, logo provenance, and a trademark search for "handuFORGE".
- **Signing:** code signing for Windows (Azure Trusted Signing) and macOS (Apple Developer Program) is deferred.
- **Updater key:** an update-signing key. Until `HDS_UPDATE_SIGNING_KEY` is set, releases are not signed for the in-app updater, which then does not offer them.

## 7. How the owner wants work done (keep to this)

- **Branches:**
  - Only `main` (default, releases) and `dev` (development). Do not create other remote branches.
  - Nothing runs on pushes to `dev`. CI runs only on the dev → main pull request, its jobs run one after another, and merging publishes the release.
  - A release needs a version bump: Cargo.toml workspace version, `apps/desktop/pubspec.yaml` (`version: X+N`, N goes up by one each release), `cargo update --workspace`, and a CHANGELOG section. `scripts/check_version.sh` checks them.
- **Local first:** develop and test locally. Run the local check (section 8) before any push that opens or updates the release pull request. The owner is very unhappy about failing CI and wasted CI hours: find root causes, never skip or weaken tests, never push to "see if CI passes".
- **Ask before:** pushing, opening pull requests, merging, publishing, installing system software, elevated operations, deleting user data.
- **CLAUDE.md rules:**
  - Never fabricate features, numbers or test results.
  - Unbuilt features are shown as "planned" or not at all.
  - Docs stay in sync in the same change: DEVELOPMENT_STATUS, ISSUE_REGISTER, TEST_REPORT, CHANGELOG [Unreleased], and an ADR for architectural decisions.
  - No `unwrap` outside tests.
  - Dart is formatted with `dart format -l 140`.
  - Check `mounted` after every `await` in widgets.
  - `#[frb(sync)]` functions must be cheap.
  - Never hand-edit generated bindings. Run `flutter_rust_bridge_codegen generate` in apps/desktop after changing `crates/bridge/src/api`.
- **Security constraints:** no accounts, no telemetry, no cloud services. The only network use is user-configured databases, GitHub Releases update checks and downloads the user approves, and Git sync the user starts. Secrets live only in the OS vault or the encrypted credential file, and are never logged.
- **Disk space is limited on the owner's machine**, and other programs share it. Run one heavy build at a time with a memory limit, delete build output after testing, and check free space first. WSL's disk file grows and does not shrink by itself. Parallel builds without a limit crashed WSL twice. Never stop programs you did not start.
- **The owner prefers** short plain answers, honest time estimates, and being told plainly when something failed.

## 8. Using local compute well (speed and tokens)

- **Toolchain** (match CI exactly):
  - Rust 1.100.1 via rustup, plus the 1.89 toolchain for the MSRV check; Flutter 3.50.3.
  - Docker, xvfb, openssl, python3, `cargo install cargo-audit`.
  - Linux build packages from `scripts/ci/linux-deps.sh`.
  - Optionally a Python 3.11+ with ipykernel, set as `HDS_TEST_PYTHON` so the notebook tests run.
- **GitHub:** `gh auth login` is needed to read CI logs and open pull requests.
- **Limits for a heavy build:** `systemd-run --user --wait --pipe --collect -p MemoryMax=16G -p Nice=10 <script>`, with `CARGO_INCREMENTAL=0` to keep build folders small (debugging data is off in `Cargo.toml`). Delete `target/` and `apps/desktop/build` after large work: they had reached 65 GB on 2026-12-27. Start it from a script that changes to the repository folder itself.
- **One command runs CI's checks locally:** `scripts/dev/verify-local.sh` (all steps), or `quick` (fmt, clippy, Rust tests), `rust` (plus the databases in Docker and MSRV), or `app` (Dart, licences, audit, end-to-end, release build, smoke).
  - Build folders persist, so reruns after small changes are fast.
  - On a fast machine, a full run should take well under CI's hour (an estimate).
  - Run it in the background and read only the `=== RESULT` lines and the failures, not the whole log.
- **While iterating,** run only what the change touches: `cargo test -p <crate> <filter>`, `flutter test test/<file>`. Run the full script once before a push.
- **To spend fewer tokens:**
  - Read the specific doc section or file a task needs instead of exploring broadly.
  - Use `grep`/`rg` with tight patterns.
  - Keep long builds and tests in background shells and look only at summaries.
  - Don't re-derive facts this file or the docs already state.
  - Use subagents or workflows for genuinely parallel work: independent reviews, or a fan-out over many files.
- **Windows and macOS from Linux:**
  - `scripts/dev/cross-check.sh` finds Rust compile errors and lints for both systems.
  - `scripts/dev/windows-tests.sh <crate>...` builds Rust tests for Windows and runs them on the PC's own Windows from WSL. It found and confirmed the fixes for the first failed Windows run. It uses the GNU target, not CI's MSVC build.
  - The Windows app, the installer and everything on macOS need GitHub's runners, or a real machine.

## 9. Where to look

- **CLAUDE.md:** the rules.
- **DEVELOPMENT_STATUS.md:** feature status and next steps.
- **ISSUE_REGISTER.md:** defects, by HDS number.
- **TEST_REPORT.md:** every verified run.
- **CHANGELOG.md:** what each release contains.
- **IMPLEMENTATION_PLAN.md:** the roadmap.
- **docs/adr/:** decisions 0001–0072 (0066 and 0071 are reserved, 0068 and 0069 not used). The most relevant now:
  - 0056: how a release is made (its Linux-only part is replaced by 0060);
  - 0061: one title bar and the start on Linux (replaces parts of 0033 and 0057);
  - 0062: separate folders and the move of old data;
  - 0067: finding Python, environments in projects;
  - 0070: model format 2;
  - 0072: one code editor;
  - 0063: design language v3 (replaces 0058);
  - 0064: databases are descriptors;
  - 0065: protected Python;
  - 0059: confined SQL and paths;
  - 0060: Windows and macOS return.
- **docs/plans/windows-macos-0.2.1.md:** the plan behind 0.2.1.
- **docs/release/release-checklist.md:** how a release works.
- **docs/security/scan-2026-12-22.md** and **docs/legal/licence-review-2026-12-22.md:** the security and licence reviews.
