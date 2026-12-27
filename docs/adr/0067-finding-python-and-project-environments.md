# ADR-0067: Finding Python on request, and environments described in projects

- **Status:** Accepted
- **Date:** 2026-12-26
- **Changes:** decision 4 of [ADR-0025](0025-notebooks-and-python-kernels.md) ("Python is never searched for"). **Extends:** [ADR-0065](0065-protected-python.md)

## Context

On Windows and macOS people have to choose a Python themselves and often do not know where it is. Environments could only be made and deleted. A notebook names its environment, but a project taken to another computer said nothing about what is in it.

## Decision

- **The app looks for Python only when the person presses "Find Python".** It looks in fixed places, at no more than 40 programs, 4 at a time and 10 seconds each. Describing a Python runs it, so it runs nothing that every user of the computer can write to, nothing named by a relative path, and nothing from the open project.
- **Every change of packages is planned, shown and then made** from files that were copied and compared with the plan's checksums. Sources are wheel files and folders the person picks; nothing is downloaded. The descriptions of the wheels are read before `pip` runs, because it would follow an address in them even while planning (HDS-247). It can be canceled until pip begins to install.
- **An environment keeps a record**, `hds-env.json`, with its state before a running change. If the change was cut off, the environment says so, and Repair names the files it will delete before it does so.
- **Locks.** A kernel holds a shared lock on its environment, a change holds the only one. pip inherits the lock, so the environment stays locked while pip works, even if the app has ended. The locks are advisory: a pip started in a terminal does not ask for them.
- **An environment is never inside a project.** A project carries text only: `python/environments/<name>.json` lists packages. The file may come from someone else, so requirements are checked as for a requirements file, and addresses, paths and pip options are refused. Unknown fields have no effect and links are not followed.
- **A project can mean one of the person's environments by its own name.** `bindings.json` in the environments folder keeps that choice on this computer, and the notebook is not changed. If the file is damaged, notebooks and scripts that name an environment are refused, because their code could otherwise run in the wrong one.
- **AppImage:** the bundled Python is in a folder that exists only while the app runs. An environment needs a private copy of it in the data folder. The app asks before it makes one.

## Consequences

- Repair, Recreate and Duplicate need the wheel files of the packages they install.
- The Windows registry is not read when looking for Python.
- The private copy was tested with a small sealed runtime, not in a real AppImage.
