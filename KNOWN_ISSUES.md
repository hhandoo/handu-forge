# Known issues

What does not work yet, or works with limits, in the current version (0.3.0). The details are in:
- [DEVELOPMENT_STATUS.md](DEVELOPMENT_STATUS.md): what is built;
- [ISSUE_REGISTER.md](ISSUE_REGISTER.md): defects and their fixes;
- [TEST_REPORT.md](TEST_REPORT.md): what was verified, and how.

## Platforms

- **Windows and macOS have had little use by hand.** CI runs the engine's tests there, installs or opens the app and checks that it keeps running. The end-to-end tests of the interface run on Linux only.
- **macOS: Apple Silicon only.** There is no Intel version.
- **Windows: one opener per DuckDB file.** A DuckDB file that is open in a connection cannot be opened by a scheduled pipeline at the same time (HDS-145).
- **Background runtime: Linux only.** On Windows and macOS schedules run only while the app is open (no service, named-pipe or launchd adapter yet), and the packages do not include `hds-runtime`.
- **Title bar on Linux:** the app draws it (ADR-0061). That was checked with KDE's KWin on Wayland and X11 in a virtual display, not yet on GNOME, Sway, Hyprland, XFCE or a real graphics card. If yours looks wrong, start with `HDS_SYSTEM_FRAME=1` or choose Settings > Appearance > Title bar > System. The app-drawn frame on Windows and macOS has not been checked by hand there.
- **At 800 x 560** a dialog of full height can reach under the window buttons.
- **Close the app before an update.** If 0.2.1 is still open when you start 0.3.0, both use the same data on Linux, and the one that is closed last decides which tabs are remembered. From 0.3.0 on, a new start on Linux shows the window that is already open. On Windows a second start always opens a second copy.
- **AppImage icon:** an AppImage started straight from a download has no installed desktop entry, so some desktops show a generic window icon. Integrate it with the desktop (for example with AppImageLauncher or Gear Lever), or use the `.deb`.
- **Login triggers** read systemd-logind, so they work only on Linux with systemd.
- **Kernel memory and processor limits** apply on Linux only.
- **Releases are not code-signed.** Windows SmartScreen and macOS Gatekeeper warn on first start (see INSTALLATION.md). No update signing key is set yet either, so the in-app updater does not offer new versions: install them by hand.

## Renamed to handuFORGE (ADR-0055)

- **0.1.0-alpha.4 and older do not offer 0.2.0-alpha.1 as an update**: release files are now named `handu-forge-…`. Download 0.2.0-alpha.1 once from the Releases page; it upgrades in place and keeps your data.
- **Earlier installs keep their data in the old folder** until you let the app move it (ADR-0062, INSTALLATION.md). That is `handu Data Studio` for installs from before the rename and, on Windows and macOS, also the folder of 0.2.x.
- **macOS, if you had an alpha of 0.1.0 and then 0.2.x:** some projects may still be used from the folder of macOS's sandbox (`~/Library/Containers/com.handu.datastudio`), and the move does not take them along. Look at where a project is before you delete that folder (HDS-256).
- **Projects created by this version do not open in 0.2.0-alpha.1 or older**: their format tag is now `handuforge-project`. Projects created earlier keep their tag and open in both.
- **The new icons were not seen on Windows, macOS or phones.** They are generated from the owner's icon package (largest image 512 px) by `scripts/brand/make_icons.py`; the 1024 px macOS and iOS icons are upscaled from it.

## Not built yet

- **Python is bundled on Linux only.** Linux packages carry Python 3.12 with ipykernel, pandas and pyarrow. On Windows and macOS, notebooks and Python activities need a Python 3 with `ipykernel` that you find or choose on the Python page. `uv` is not bundled; environments use `venv` and `pip`, and packages come from wheel files only. The bundled Python needs glibc 2.34 or later (for example Ubuntu 22.04, Debian 12, Fedora 35).
- **Spark** (ADR-0053) is bundled only in the Linux packages. It does not run in offline mode, or while Python is cut off from the network, because Spark's parts talk over this computer's network ports. It needs a kernel memory limit of at least 2,048 MiB, or none. A session takes about 8 seconds to start. There is no Spark web UI or job monitor. pyspark warns that pandas 3 is not yet fully supported. Data Preparation has no Spark steps.
- **Source control:** **Sign In with GitHub** appears only in builds made with a GitHub OAuth client id; current builds have none, so paste a token instead. It has not been tried against github.com itself. No SSH remotes, LFS, submodules or rebase.
- **Data quality:** custom Python rules check warehouse tables only, and read the whole table into memory.
- **Network isolation of Python workers (D14):** on Linux 6.7 or later, offline mode (or **Block network access for Python**) cuts kernels and the programs they start off from the network. Unix sockets stay open. On Windows, macOS and older Linux such kernels are refused, so offline mode stops notebooks and Python activities there. Otherwise Python code runs with your account's network access.
- **Data Preparation:** no Python or Spark steps (Spark runs in notebooks and Spark activities). Previews show the first rows, not a sample.
- **Data Explorer:** no Avro, ORC, Arrow IPC, PDF or ZIP files.
- **Connections:** no SSH tunnels, proxies, data editing or import. Only PostgreSQL, MySQL, MariaDB, SQLite and DuckDB; servers that merely speak their protocols are not supported (HDS-164). Not tested: MySQL and MariaDB over TLS, PostgreSQL sign-in with a client certificate.
- **Data Modeler:** changes to primary keys, unique keys, indexes and checks of existing tables are listed, not made. SQLite gives no expression for calculated columns and no checks, so an import has plain columns there.
- **Installers:** no repair option. Clean-machine install, upgrade and uninstall tests have not been run on any system.

## Limits and behaviour to know

- **Run history is never pruned.** Each pipeline run adds about 5.5 KB to `runtime.sqlite` in the data folder (PERFORMANCE_REPORT.md). That is about 190 MB a year for a trigger every 15 minutes. No retention setting exists yet.
- **Restart after an upgrade (Linux):** a background runtime service registered before 0.2.0 is not started again after a `.deb` upgrade until you next log in. Clicking **Remove** and then **Start with the system** under Settings → Background runtime once registers it in the form that restarts.
- **Background runtime after replacing an AppImage:** the older version goes on running the schedules, and Settings → Background runtime says so. Click **Remove** and then **Start with the system** (HDS-248).
- **A recipe, pipeline or data model that is changed elsewhere** while it is open, by another program or a second window of the app, is written over by your next edit. Close it first. Git inside the app and notebooks are safe (HDS-251).
- **Large CSV files:** CSV is read again for each page, sort or search, so a search across 10 million rows takes about 1.6 s. Parquet is much faster (PERFORMANCE_REPORT.md).
- **SQL-condition triggers** check at most once a minute, and only keep a hash of the value they saw.
- **File-arrival triggers** scan the folder every 5 seconds; they do not use OS file notifications.
- **Schedules pinned to a Git commit** read their recipes, notebooks and scripts from the project folder. They refuse to run while those files differ from the commit, so check the commit out (or discard the edits) before the run. A checkout that converts line endings (`core.autocrlf`) makes a recipe differ from the commit; save the schedule again after such a checkout.
- **Edits in the last fraction of a second** before the window closes, after the final save, are not kept.
- **An earlier version's data is not opened** if 0.2.1 already started on an empty new data folder. Settings > Storage names the older folder; it is untouched (HDS-149).
- **Moving old data** (ADR-0062): one damaged project database, or one from a newer version, stops the whole move, and the message names it. Extended attributes and access lists are not copied. On Windows, folders that contain links need a privilege or developer mode. So far the move has run on Linux only.
- **After going back to 0.2.1** on Linux, the background runtime does not start until you turn it off and on in the app. On Windows and macOS, 0.2.1 opens the old folder, without anything done since the move (INSTALLATION.md).
- **PostgreSQL:** when a result is cut off at the row limit, changes made by a function that the query called are undone (HDS-210).
- **Data Modeler:** on PostgreSQL a comparison does not know views or foreign keys of tables outside the model, so a step can still be refused after earlier ones ran. One type that cannot be used, such as an enum value with `;`, stops DDL for the whole model.
- **Python environments:** Repair, Recreate and Duplicate need the wheel files of the packages they install. A `pip` started in a terminal does not know that the app is changing the same environment.
- **Kernel memory limit on macOS:** leave it empty. macOS probably refuses it, and then no kernel starts (HDS-260). **On Windows** a kernel goes on running if the app crashes or is ended in the Task Manager (HDS-261).
- **Very large text** is cut off in the rows of data grids (HDS-194).
- **Accessibility:** contrast, labels and target sizes are checked automatically on every workspace in both themes. Screen readers (NVDA, VoiceOver, Orca) have not been tried with the app.
- **The Messages panel** keeps notices for the current session only.

## Reporting a problem

Open an issue on the repository. Do not include passwords, tokens, connection settings or data you may not share. Logs are in the app's log folder (shown in Settings) and contain none of these.
