# User guide

handuFORGE is a desktop workbench for data that runs on your computer. It needs no account and sends no telemetry. It uses the network only for:
- database connections you set up;
- update checks on GitHub Releases;
- Git remotes you push to or pull from yourself.

Everything else stays on your computer. [INSTALLATION.md](INSTALLATION.md) covers installing it. [KNOWN_ISSUES.md](KNOWN_ISSUES.md) lists what does not work yet.

This guide covers the development version after 0.2.1; the changes since then are listed under "Unreleased" in [CHANGELOG.md](CHANGELOG.md). Features marked "Linux" work only there.

## The window

- **Title bar:** the app draws it. It holds the menu button beside the product name, the project menu, the search box and the window buttons (at the left on macOS). Drag it to move the window and double-click it to maximize or restore. On Linux a right click opens your desktop's window menu.
- **Menus:** File, View, Network and Help are in the menu button. The project's commands are in the menu that shows the open project's name. On macOS the menus are in the system's menu bar.
- **Search box:** opens the command palette (Ctrl+K). Type a part of a command and press Enter. In a narrow window it is a button.
- **Size:** drag any edge or corner. The smallest size is 800 x 560. On Linux the window opens next time with the size it had.
- **Your desktop's own title bar (Linux):** Settings > Appearance > Title bar > System, then start the app again.
- **Second start (Linux):** starting handuFORGE again shows the window that is already open; on Wayland your desktop may only highlight it in the task bar. Use `--new-window` to open another. After an update, close the running app first, because a new start only shows the old window.
- **Sidebar (left):** lists the workspaces. Collapse it with Ctrl+B.
- **Messages:** short notices appear at the bottom right and go away by themselves. The Messages panel (Ctrl+J) keeps those of this session.
- **Status bar:** shows the state of the engine, open connections and running work.

If the app cannot start, it says why and offers **Try again**, **Copy details**, **Open log folder** and **Quit**.

**Saving.** Notebooks, recipes, pipelines, data models and open SQL tabs save themselves shortly after each edit, and again when you close the app. If something cannot be saved, it stays open and a notice says why. Closing it, changing the project or quitting then asks first.

On macOS, use ⌘ wherever this guide says Ctrl.

| Shortcut | Action |
| --- | --- |
| Ctrl+K or Ctrl+Shift+P | Command search |
| Ctrl+O | Open a data file |
| Ctrl+Shift+N / Ctrl+Shift+O | New project / open project |
| Ctrl+T / Ctrl+Shift+T | New SQL console / new SQL Studio query |
| Ctrl+W, Ctrl+Tab, Ctrl+Shift+Tab | Close, next and previous tab |
| Ctrl+1 … Ctrl+0 | Home, Data explorer, Connections, SQL Studio, Data preparation, Pipelines, Source control, Warehouse, Notebooks, Schedules |
| Ctrl+J / Ctrl+B | Messages panel / sidebar |
| Ctrl+Enter | Run the statement, the selection or the cell |
| Esc | Cancel a running query, close a dialog |

## Projects

A project is a `.hdw` folder. It holds:
- saved queries;
- data models, recipes, pipelines and notebooks;
- catalog notes and quality rules.

Create one with **New project**, and open it with **Open project**. Home shows what the project holds and has:
- **Rename**;
- **Check integrity**;
- **Back up**: a copy beside it;
- **Save as**: a copy elsewhere.

Projects never contain passwords. Removed items go to the project's history folder rather than being deleted.

## Data explorer (Ctrl+2)

**Open:** CSV, TSV, Parquet, JSON, JSON Lines, Excel (XLSX, XLS, XLSB) and ODS files, SQLite and DuckDB database files (read-only), text and log files, and images.

**Browse:** rows load in pages as you scroll, so large files open quickly.
- Click a header to sort.
- Filter by column, or use **Search all columns**.
- **Profile columns** shows minimum, maximum, distinct counts, nulls and quartiles.
- **Export** to CSV, Parquet or JSON Lines. It never replaces a file without asking.

**Query this file in a SQL console** opens a DuckDB console over the file, with its own session.

## Connections (Ctrl+3)

- **Databases:** PostgreSQL, MySQL, MariaDB, SQLite and DuckDB.
- **Setting up:** **New connection** first asks for the type of database: search or pick it, then **Continue**. Fill in the server, the user and the password. The password goes to your system's credential vault, or to an encrypted file if there is no vault, and only if you choose to save it. **Test connection** checks the settings, **Save** keeps them, and **Connect** opens a session.
- **Changing a connection:** the type of a saved connection cannot be changed; make a new one instead. If you change the host, port, sign-in method or TLS settings, type the password again, or do not save it. A saved password is never sent to a server it was not saved for. Changes apply the next time you connect.
- **Browsing:** the schema browser lists tables, views and columns, and previews rows.
- **Read-only:** a connection marked read-only refuses statements that write.
- **Sharing:** connection files can be exported and imported without their passwords.
- **Offline mode** (Settings, or the Network menu) blocks every connection to a remote server.

## SQL Studio (Ctrl+4)

**Running SQL:**
- Each tab runs against Local DuckDB (local files) or an open connection.
- Ctrl+Enter runs the statement at the cursor, or the selection. **Run all** runs the script, one result per statement, and stops at the first error.
- **Explain** shows the plan without running.

- The right end of a wide toolbar shows where the tab runs. In a narrow window, less used commands are in the **More** menu.
- If you switch the tab to another connection, or open its connection again, while its statements are being checked, nothing is run: run them again. In the middle of a script, the remaining statements are not run.
- To export a result after switching or reconnecting, run the query again.

**Editing:** completion uses the connection's tables and columns, and signature help covers built-in functions. The formatter changes only the layout.

**History and saved queries** are kept in the project. Results can be exported.

## Notebooks (Ctrl+9)

- **Files:** notebooks are `.ipynb` files in the project.
- **Cells:** Python, SQL, Markdown and raw cells. Shift+Enter runs a cell and goes on in the next one; after the last cell it adds a new one. Outputs, input prompts and parameters are supported. A cell that was changed after it ran says "Edited since last run".
- **Stopping:** **Stop** ends the running cell and drops the cells waiting behind it. For a SQL cell it stops what its warehouse is running. On Windows a Python cell cannot be stopped; restart the kernel instead, which loses its variables.
- **When a save fails,** a banner gives the reason. **Retry** saves again. **Save a copy** writes your version to a new file named "<name> copy"; review and trust the copy before running it. Images attached to text cells stay in the original. **Discard changes** goes back to the saved file.
- **When the file changed outside the app** (a Git pull, Jupyter), nothing is saved until you choose. **Save a copy** keeps both versions. **Overwrite** saves yours and first copies the other one to `notebooks/.history`; if its code was different, trust the notebook again. **Open again** shows the version on disk and gives up your unsaved changes.
- **Python:** the Linux packages carry Python 3.12 with ipykernel, pandas and pyarrow. On Windows and macOS you choose a Python 3 with `ipykernel` installed. The app never searches your system for one.
- **Environments:** created and filled offline, from wheels or requirements files you provide. The Python that comes with the app is not changed, and notebooks do not see packages installed with `pip install --user`: put such a package into an environment.
- **Trust:** a notebook from someone else opens untrusted, and runs nothing until you trust it.
- **The `hds` module** in Python cells reads and writes project data: `hds.table`, `hds.sql`, `hds.write`, `hds.params`, `hds.output`.

## Data preparation (Ctrl+5)

A recipe is a list of steps applied to a file, a sheet or a table of an open connection. There are 21 kinds of step, covering:
- columns, filters and cleaning;
- text and dates;
- grouping, pivots and window functions;
- joins, unions and custom SQL.

Each step is checked as you edit, and you can preview the data at any step. **Run** writes the result to CSV, Parquet or JSON Lines.

## Data modeler

- **Models:** entities, attributes, keys and relationships, on a canvas with undo, redo and autosave.
- **DDL:** generated for SQLite, PostgreSQL, MySQL or DuckDB.
- **Reverse engineering:** **Import from database** builds a model from a connection, and **Import file** opens a model file.
- **Compare and apply:** compare a model with a live database to get ALTER statements. They are applied only after you confirm, and never on a read-only connection. Changes the app cannot make safely, such as changing a column on MySQL, are listed for you to make by hand.
- **Narrow windows:** commands without room are in the **More** menu.

## Pipelines (Ctrl+6)

A pipeline is a graph of activities:
- **Data:** SQL, Copy, Run recipe, Load to warehouse and Data quality.
- **Code:** Notebook and Python script.
- **Control:** If, For each, Until and Run pipeline.

**Building:** drag from a box's handle to another box to make one run after the other. Each dependency can be on success, failure, completion, or the If result.

**Running:** **Run** saves the pipeline and any open recipe or notebook first, then runs the pipeline in the app. A pipeline that cannot be saved is not run.
- **Stop** cancels the run.
- **Resume** reruns what failed, and what you changed since.
- The run monitor shows each attempt on a timeline.

**Schedules** keep the version that was on screen when the schedule was saved. Save the schedule again to use a newer one.

## Schedules (Ctrl+0)

A trigger starts the pipeline version it was saved with.

**Timed triggers:**
- interval;
- daily, weekdays or weekly;
- cron in a time zone;
- once;
- tumbling windows.

**Event triggers:**
- app start;
- another pipeline finishing;
- a file arriving in a folder;
- a data-quality result;
- a SQL condition becoming true or changing;
- a named event, raised with **Raise event** or `hds-runtime raise-event NAME`;
- logging in (Linux);
- waking from sleep.

**Settings for each trigger:**
- what happens to runs missed while the computer was off;
- how many runs at once;
- an active period;
- maintenance windows, when runs wait or are skipped.

**Checking:** the history explains why each occurrence ran or did not, and the calendar lists the next 7 days.

Schedules run while the app is open. On Linux, Settings → Background runtime can install a user service (`hds-runtime`) that runs them while the app is closed. It opens only the connections you allow there.

## Source control (Ctrl+7)

Git for the project:
- stage, discard and commit;
- history, branches, merges with a conflict view, and stashes;
- a diff that understands notebook cells.

**Start version control** makes the project a repository, and **Clone repository** copies one from a remote.

**Remotes:** folders, or HTTPS remotes with a token kept in the vault. Push and pull happen only when you click them, after a review of what is sent.

**Safety:**
- A secret scanner blocks commits and pushes that contain keys or tokens.
- Git hooks never run.

## Warehouse (Ctrl+8)

A warehouse is a DuckDB database in your data folder.
- **Tables:** managed tables and views, and external tables over local Parquet, CSV or JSON files.
- **Loads:** replace, append, incremental and merge, each in one transaction with a history. An SCD2 helper keeps history of changing rows.
- **Backups:** back up, restore (with a safety backup first) and see storage use.

## Catalog

**What it holds:** the project's tables, files and models, with your notes:
- descriptions, owners, tags and sensitive-data flags;
- a glossary.

**Searching:** across names, columns, notes and terms. Schema changes since the last look are listed for review.

**Lineage** shows where each table's data comes from and goes. Each link says whether it was seen in a run, read from SQL, or declared by you.

**Quality** runs checks that only read the data:
- not null, unique, duplicates;
- type, range, allowed values, pattern;
- references, freshness, schema, row count, reconciliation;
- custom SQL, which runs only after you approve it.

Scorecards and trends follow from the results. Failing-row examples are kept in memory only, and masked where a column is marked sensitive.

## Settings

Settings covers:
- **Appearance:** light or dark theme, and who draws the title bar (Linux).
- **Privacy & network:** offline mode, and whether remote databases and update checks are allowed.
- **Updates:** checks, channel and release history. An update downloads only when you click it, is verified before it installs, and never installs by itself. **Remind me later** stops a running download. An update that closes the app saves your open work first; if something cannot be saved, nothing is installed.
- **Background runtime:** Linux.
- **Audit log:** who changed what in this app.
- **About & data locations:** where the app keeps its data, and **Components**: the versions of the technologies this build is made with (Flutter, Dart, Rust, DuckDB, SQLite, libgit2, the database clients) and of the runtimes it carries (Python with ipykernel, pandas and pyarrow, Java, Spark). A runtime this build does not carry says "not bundled in this build". **Copy** copies the list as text, for bug reports. Every library, with its licence, is in `THIRD_PARTY_NOTICES.txt` in the installation folder and in the SBOM published with each release.

## Where things are kept

| What | Where |
| --- | --- |
| Projects | Wherever you create them (`.hdw` folders) |
| App settings, connections, run history, warehouses | The app's data folder (shown under Settings) |
| Passwords and tokens | The system credential vault, or an encrypted file if there is none |
| Window size and title bar choice (Linux) | `~/.config/handuforge/window.ini` |
| Logs | The app's log folder. Logs hold no SQL, passwords or connection settings |

Uninstalling the app removes the program only, never these folders.
