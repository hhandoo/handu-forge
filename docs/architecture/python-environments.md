# Python environments (`hds-kernel`)

The Python page shows the Pythons and environments on this computer and changes the packages of environments. Notebooks, Python scripts in pipelines and Python quality rules use them.

| Layer | Where | Role |
| --- | --- | --- |
| Engine | `crates/kernel/src/{env,ops,lock,discover,runtime_copy,integrity}.rs` | Environments, package changes, locks, finding Python, the private copy for AppImages |
| Choice | `crates/service/src/python_setup.rs` | Which Python runs what, for the app and the background runtime alike; environments named by projects |
| Bridge | `crates/bridge/src/api/python.rs` | Operations as streams, each with a number the caller chooses to cancel it by |
| App | `apps/desktop/lib/src/python/` | The page, its controller and dialogs |

Decision records: [ADR-0025](../adr/0025-notebooks-and-python-kernels.md), [ADR-0065](../adr/0065-protected-python.md), [ADR-0067](../adr/0067-finding-python-and-project-environments.md).

## Which Python is used

Where no environment is named, the first of these:

1. the interpreter the person chose;
2. the one that came with the app;
3. the newest private copy of it (AppImage only, below);
4. `HDS_PYTHON`, for development.

The app does not look for others by itself. **Find Python** looks in fixed places: `/usr/bin` and `/usr/local/bin` or, on Windows, the folder of the python.org installer; on macOS also Homebrew and python.org; the folders of pyenv, uv, Miniconda, Anaconda and Miniforge in the home folder; and `PATH`. The Windows registry is not read. Finding a Python runs it, so these are left out:

- a program, or a folder above it, that every user of the computer can write to;
- anything from the open project;
- relative folders in `PATH`.

It runs at most 40 programs, 4 at a time and 10 seconds each.

## On disk

```
<data>/python-envs/
  <name>/hds-env.json          # what it was made from, notes, requested packages; the state before a running change
  .deleted/<name>-<time>/      # removed ones, until the person erases them
  .locks/                      # one empty file per environment, never deleted
  bindings.json                # which environment a project means by a name
<data>/runtimes/python/<id>/   # AppImage: private copy of the bundled Python, read-only files
<cache>/python-stage/          # files of an operation; leftovers go at a later one
<project>/python/environments/<name>.json   # description, text only
```

## Changing packages

1. **Plan:** pip works out what it would install (`--dry-run --report`), only from the wheel files and folders the person picked. The page shows what is added, changed and removed, and which packages would lose something they need. Before that, the app reads what the wheels need: one that names an address is refused, or left out when it only lies in a chosen folder.
2. **Fetch:** the files are copied and compared with the plan's SHA-256.
3. **Install:** pip installs exactly these files, without an index. This step cannot be stopped.
4. **Check:** the environment has what the plan said.

An operation can be canceled during steps 1 and 2. If something ends step 3 early, the record still says that a change is running. The page then offers:

- **Repair:** back to the packages from before the change. It names the files it will delete. It can need the wheel files of the packages that the change touched.
- **Recreate:** a new environment with the same packages, from wheel files. The old one goes to `.deleted`.

## Locks

A kernel holds a shared lock on its environment, in the app and in the background runtime. A change holds the only one, and is refused while a kernel runs. pip inherits the lock, so it lasts as long as pip works, even after the app has ended. A pip started in a terminal does not ask for the lock.

## Environments and projects

Environments belong to the person. A notebook names one, and two projects can mean different ones by the same name: `bindings.json` keeps that choice, by project folder, on this computer.

A project can carry a description: the Python versions it is for, the packages asked for, and the exact versions it had on one platform. It may come from someone else, so it is only a proposal:

- requirements are checked as for a requirements file; addresses, paths and pip options are refused;
- unknown fields have no effect, and links are not followed;
- exact versions are used only on the platform they were locked for;
- nothing is made from it until the person says so.

If `bindings.json` is damaged, notebooks and scripts that name an environment are refused, because their code could run in the wrong one.

## AppImage

The Python in an AppImage is in a folder that exists only while the app runs, and has another name at each start. An environment made from it would break. The app asks, then copies it to the data folder, compares every file with the list from packaging, and makes the environment from the copy. The background runtime uses the copy too. This was tested with a small runtime made for the test, not with a real AppImage.

## Limits

- Packages come from wheel files only. There is no package index.
- When pip fails while it replaces a package, new files it wrote into the same folder can stay unnoticed.
- Windows and macOS: compiled, not run.

## Tests

- `crates/kernel` (`ops`, `lock`, `discover`, `runtime_copy` and `tests/`), `crates/service` (`python_setup`): with `HDS_TEST_PYTHON`, against a real Python.
- `apps/desktop/test/python_page_test.dart`: the page with the fake engine.
- `apps/desktop/integration_test/python_ui_test.dart`: create, install from wheel files, recreate, duplicate, save to a project, remove and restore, through the page with the real engine.
