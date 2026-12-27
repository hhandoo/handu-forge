# ADR-0062: Separate folders, and moving old data into them

- **Status:** Accepted
- **Date:** 2026-12-26
- **Supersedes:** the data-folder part of [ADR-0057](0057-native-linux-frame-and-application-id.md) and the macOS copy at the first start in [ADR-0060](0060-windows-and-macos-return.md)

## Context

Everything was in one folder: databases, logs, working files of kernels, and the projects, which are a person's own documents. Installs from before the rename still used a folder with the old name, and on Windows and macOS the path named a company. An empty new folder could hide the old data (HDS-149).

This data is a person's only copy. Versions up to 0.2.1 know nothing of a move and can run at the same time.

## Decision

**Folders**

- **Each kind of data has its own folder:** settings, data, state, logs, cache and projects. The places on each system are in [overview.md](../architecture/overview.md#storage). All code asks `hds_core::AppPaths` for them.
- **Projects are visible.** New ones go to `~/handuFORGE`, or to a folder the person chooses. Projects that exist stay where they are.
- **`hosts/` and `runtime/` stay in the data folder.** They are the locks that protect the data, so programs that agree on the data must find the same locks.
- **An install is recognised by its `app.sqlite`, never by its folder.** The new folder wins once it holds data, and also when it cannot be read at the moment: then the app reports the error instead of going back to an old copy. Otherwise the most recent old install is used where it is. Finding folders only reads.

**The move**

- **Offered, never started by itself.** The person can go on with the old folder. The app has no button that deletes it.
- **Copied, not moved.** `hds-relocate` never changes the old folder, not even by looking: databases are copied as files with their log and never opened there with SQLite.
- **One rename puts it in place.** The copy is made beside the new place with a journal, read again, compared, and corrected there. Before the rename the app uses the old folder, after it the new one. An attempt that was cut off is taken up again. After three failures in a row the old folder becomes the first choice on the screen.
- **Nobody else may use the data meanwhile.** The locks of run hosts and the locks SQLite holds on open databases are looked at before, during and after the copy. The background runtime is asked to finish its runs and stop, and starts again afterwards if it ran before.
- **Only what the app wrote is corrected:** recent projects, connection files, the chosen Python, links, environments, trust and quality marks. SQL, notebooks, recipes and pipelines are the person's: what still names the old folder is listed. A schedule whose published pipeline names it is paused, and its waiting runs are canceled.
- **Approvals are signed for the place of a project.** The move signs again only those that were valid for the old place under this computer's key. If the key is missing and a project has such marks, the move stops.
- **Too little space:** projects can stay in the old folder and are used there. If the data itself does not fit, nothing begins.
- **A receipt** (`relocation.json` in the data folder) says what was moved, what was left, and whether something still needs the old folder.

## Consequences

- One damaged project database, or one from a newer version, stops the whole move. The message names it.
- Projects kept in other places are not looked into. They may read files from the old folder.
- Project files over 4 MB, or that are not text, are not searched for the old folder. The receipt says so.
- Logs, removed environments and warehouses, and files the app can make again are not copied.
- A start-up entry written by the new version has `--state-dir`, which `hds-runtime` 0.2.1 does not know. After going back, turn the background runtime off and on in the app. The databases themselves open in 0.2.1.
- On Windows and macOS 0.2.1 looks only in the old folders. After going back it shows the data as it was before the move, and what is done there is not seen by a later version, which uses the new folder. INSTALLATION.md says so.
- On Windows and macOS the move is compiled and its path rules are tested, but no whole move has run there yet. The tests of a whole move are written for both, and first run in CI.
