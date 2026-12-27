# Installation

handuFORGE is published on the repository's GitHub Releases page. Each release has:

| System | File | Notes |
| --- | --- | --- |
| Linux x86-64 | `handu-forge-<version>-linux-x64.deb` | Debian, Ubuntu and derivatives. Needs `libgtk-3-0`, `libsecret-1-0`, `libegl1` and `libgles2`; `apt` installs them. Built and checked on Ubuntu 24.04; older systems have not been tried. |
| Linux x86-64 | `handu-forge-<version>-linux-x64.AppImage` | Other distributions; make it executable and run it. |
| Windows x64 | `handu-forge-<version>-windows-x64-setup.exe` | Installs per user or for all users. |
| macOS (Apple Silicon) | `handu-forge-<version>-macos-arm64.dmg` | macOS 12 or later. There is no Intel version. |
| All | `SHA256SUMS`, `SHA256SUMS.sig` | Checksums, and their Ed25519 signature when the release was signed. |
| All | `handu-forge-<version>-sbom.cdx.json` | Software bill of materials (CycloneDX). |

Releases with a suffix (`-alpha.N`, `-beta.N`, `-rc.N`) are pre-releases. The app is young: keep backups of projects you care about. See [KNOWN_ISSUES.md](KNOWN_ISSUES.md).

## Check the download

```bash
sha256sum -c SHA256SUMS --ignore-missing
```

The in-app updater checks the signature itself, and refuses an update without a valid one. Releases so far have no `SHA256SUMS.sig`, so the updater does not offer them: install new versions by hand for now.

## Linux

```bash
sudo apt install ./handu-forge-<version>-linux-x64.deb
```

The app is installed in `/opt/handu-forge`, with `handu-forge` on the path and a menu entry. Next to the app is the background runtime, `lib/hds-runtime`. Settings → Background runtime can register it as a systemd user service, so schedules run while the app is closed. Nothing is registered until you choose to.

With the AppImage:

```bash
chmod +x handu-forge-<version>-linux-x64.AppImage
./handu-forge-<version>-linux-x64.AppImage
```

On Linux the app draws its own title bar. If that does not suit your desktop, choose Settings → Appearance → Title bar → System, or start it once with:

```bash
HDS_SYSTEM_FRAME=1 handu-forge
```

`HDS_SYSTEM_FRAME=0` asks for the app's own bar. The choice and the window's size are in `~/.config/handuforge/window.ini`. If you delete that file, the defaults apply again.

## Windows

Run the setup program. Releases are not code-signed yet, so Windows SmartScreen may warn about an unrecognised publisher: choose **More info**, then **Run anyway**. With Smart App Control on, Windows blocks the installer and offers no way round. Schedules run only while the app is open: the background runtime is not included on Windows yet.

## macOS

Open the `.dmg` and drag the app to Applications. Until releases are signed and notarised, macOS refuses the first start. After that refusal, open **System Settings → Privacy & Security** and choose **Open Anyway**. Schedules run only while the app is open: the background runtime is not included on macOS yet.

## Upgrading

Close the app, then install the new version over the old one. (Settings → Updates will do this once releases are signed.) Your projects, settings, connections and history are kept. If your install is older than the rename to handuFORGE, or any earlier version on Windows or macOS, the app offers at the first start to move its data to the new folder (below). The app's database is migrated on first start, after a backup is taken. If 0.2.1 is still open when you start the new version, both use the same data. From 0.3.0 on, a new start on Linux shows the window that is already open; on Windows, close the other copy yourself.

On Linux, the `.deb` asks running background runtimes to stop first. They let runs in progress finish, for up to 60 seconds. systemd starts the service again, on the new version. This works for a service registered by 0.2.0 or later. For one registered earlier, click **Remove** and then **Start with the system** under Settings → Background runtime once, or it stays stopped until you next log in.

With the AppImage, the background runtime is a copy of the program in the data folder. After you replace the AppImage, click **Remove** and then **Start with the system** under Settings → Background runtime. Until then the older version runs the schedules, and that page says so.

## Folders

| | Linux | Windows | macOS |
| --- | --- | --- | --- |
| Settings | `~/.config/handuforge` | `%LOCALAPPDATA%\handuFORGE\config` | `~/Library/Application Support/com.handu.handuforge/config` |
| Data | `~/.local/share/handuforge` | `%LOCALAPPDATA%\handuFORGE\data` | `~/Library/Application Support/com.handu.handuforge/data` |
| State | `~/.local/state/handuforge` | `%LOCALAPPDATA%\handuFORGE\state` | `~/Library/Application Support/com.handu.handuforge/state` |
| Logs | `~/.local/state/handuforge/logs` | `%LOCALAPPDATA%\handuFORGE\logs` | `~/Library/Logs/handuFORGE` |
| Cache | `~/.cache/handuforge` | `%LOCALAPPDATA%\handuFORGE\cache` | `~/Library/Caches/com.handu.handuforge` |
| New projects | `~/handuFORGE` | `%USERPROFILE%\handuFORGE` | `~/handuFORGE` |

Settings > Storage shows the folders in use, opens them, and lets you choose another folder for new projects.

### Data of an earlier version

Installs from before the rename kept everything in a folder called `handu Data Studio` (`~/.local/share/handudatastudio` on Linux). On Windows and macOS, 0.2.x also used a folder named after a company. If the app finds one of these, it asks before it opens anything:

- **Move now** copies the data, compares the copy with the original, and then uses the new folder.
- **Use the old folder for now** goes on as before. The app asks again at the next start.

The old folder is not changed, and the app never deletes it. Keep it until Settings > Storage says that nothing needs it any more, and read the notes there. Projects you keep in other places are not looked into: check yourself whether they read files from the old folder.

**Going back to 0.2.1 after a move:**

- **Linux:** install 0.2.1 over the new version. It uses the moved data. Then turn the background runtime off and on in the app.
- **Windows and macOS:** 0.2.1 does not know the new folder. It opens the old one, with your data as it was before the move. What you did since then is not lost, but it is only in the new folder and in the moved projects. If you install the new version again, it uses the new folder, without what you did in 0.2.1 in the meantime.
- 0.2.1 does not open data models that were saved with native types or other new details (model format 2). It leaves those files as they are.

## Uninstalling

| System | How |
| --- | --- |
| Debian, Ubuntu | `sudo apt remove handu-forge` |
| AppImage | Delete the file |
| Windows | Settings → Apps → handuFORGE → Uninstall |
| macOS | Move the app to the Bin |

Uninstalling removes the program only. Your projects, the app's data folder (settings, connections, run history, warehouses) and passwords in the credential vault stay. To remove those too:
1. Delete your projects and the folders listed above yourself. If you moved data from an earlier version, its old folder is also still there.
2. Remove the "handuFORGE" entries from the system's credential vault: service `com.handu.handuforge`, and `com.handu.datastudio` for entries saved before the rename.

If you registered the background runtime as a service on Linux, click **Remove** under Settings → Background runtime first, or run `systemctl --user disable --now hds-runtime.service`.

## Building from source

See [docs/development/building.md](docs/development/building.md).
