#ifndef RUNNER_WINDOW_CONFIG_H_
#define RUNNER_WINDOW_CONFIG_H_

#include <gtk/gtk.h>

// Who draws the window's title bar and buttons (ADR-0061).
enum class FrameMode {
  // The app: the window has no frame of the desktop's or of GTK's.
  kApp,
  // The desktop, or GTK on desktops that leave the frame to the app.
  kSystem,
};

// The smallest window the workbench's panels fit in.
constexpr int kMinimumWidth = 800;
constexpr int kMinimumHeight = 560;

// How the window starts. The app writes the file (window_launch.dart); it is
// separate from the app's databases because it is read before the engine.
struct WindowConfig {
  FrameMode frame;
  int width;
  int height;
  gboolean maximized;
  // The settings file, whether it exists or not. Owned.
  gchar* path;
};

// Reads the settings. Never fails: a missing, damaged or unknown file gives
// the defaults. HDS_SYSTEM_FRAME (1 or 0) wins over the file's frame.
WindowConfig window_config_load();
void window_config_clear(WindowConfig* config);

// Makes the size fit the first monitor's work area. Needs an open display.
void window_config_fit_monitor(WindowConfig* config);

// The arguments only print something: no window is shown.
gboolean launch_is_headless(char** args);

// A second start shows the first one's window instead of opening another.
// Only release and profile builds on the default data folder, without
// --new-window: debug builds and test runs must never reach a running copy.
gboolean launch_is_unique(char** args);

#endif  // RUNNER_WINDOW_CONFIG_H_
