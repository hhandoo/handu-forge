# ADR-0061: One title bar drawn by the app, and a window from the first moment, on Linux

- **Status:** Accepted
- **Date:** 2026-12-25
- **Supersedes:** the frame part of [ADR-0057](0057-native-linux-frame-and-application-id.md) (its application id stays). Brings back [ADR-0033](0033-app-drawn-window-frame.md) for Linux with another method.

## Context

ADR-0057 left the frame to the desktop because hiding it had failed on KDE Plasma: KWin kept its title bar and the app drew a second one. That left a title bar that does not match the app above a menu bar of the app's own. The owner asked for one title bar, the app's.

GTK's "not decorated" alone tells KWin on Wayland to draw a frame. A window that sets its own GTK title bar says that it decorates itself, and then KWin draws none.

A start of the app also showed an empty window for a moment, and a failure to start showed little.

## Decision

**Who draws.** On Linux the runner sets a GTK title bar that is never shown, and turns GTK's own decoration off. The app draws the title bar with the window buttons, moves the window, resizes it at the edges and opens the desktop's window menu with a right click. Settings > Appearance > Title bar gives the desktop's own bar back at the next start. `HDS_SYSTEM_FRAME=1` or `0` decides over the setting.

**`window.ini`.** The choice and the window's size are in `~/.config/handuforge/window.ini`, not in the app's database, because the runner reads them before the engine. A missing or damaged file gives the defaults. The size is limited to the first monitor's work area.

**One running copy.** A second start of a release build on the default data folder shows the open window. `--new-window` opens another.

**Start-up.** The runner shows the window with the logo before Flutter starts. Flutter's first frame draws the same picture and takes over. Both use the same colour and size rule, and `test/startup_test.dart` compares them. The engine library is loaded after the first frame, so its failure can be shown: the screen gives the reason, the folders when they are known, and Try again, Copy details, Open log folder and Quit. A start without a frame after 20 seconds says so and can be closed. Nothing is delayed for show.

**Exit.** Open work is saved, the schedules are stopped, and open work is saved again, because the window can be used while they stop. What cannot be saved is asked about. If the person stays, the schedules start again. The process then ends with `_exit`, because library destructors ran against Flutter's drawing thread and crashed the app when it was closed while starting.

**How it is checked.** `scripts/dev/window-harness.sh` starts a release bundle under a KWin of its own in a virtual display, with real pointer events, and asks KWin what it sees.

## Consequences

- One title bar on KWin 6.3.6, Wayland and X11, checked by the harness. GNOME, Sway, Hyprland, XFCE and real graphics cards are not checked.
- For the first 0.1 to 0.2 seconds the picture has no window buttons.
- At 800 x 560 a dialog of full height can reach under the window buttons.
- After an update the old copy must be closed first, because a new start only shows its window.
