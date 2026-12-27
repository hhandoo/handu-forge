#include "window_config.h"

namespace {

constexpr char kGroup[] = "window";
constexpr int kVersion = 1;
constexpr int kDefaultWidth = 1280;
constexpr int kDefaultHeight = 800;
constexpr int kMaximumSize = 16384;

// $HDS_DATA_DIR/config/window.ini, or handuforge/window.ini in the user's
// configuration folder.
gchar* config_path() {
  const gchar* root = g_getenv("HDS_DATA_DIR");
  if (root != nullptr && *root != '\0') {
    return g_build_filename(root, "config", "window.ini", nullptr);
  }
  return g_build_filename(g_get_user_config_dir(), "handuforge", "window.ini",
                          nullptr);
}

int read_size(GKeyFile* file, const gchar* key, int minimum, int fallback) {
  g_autoptr(GError) error = nullptr;
  const int value = g_key_file_get_integer(file, kGroup, key, &error);
  return error != nullptr ? fallback : CLAMP(value, minimum, kMaximumSize);
}

gboolean has_argument(char** args, const char* name) {
  return args != nullptr &&
         g_strv_contains(const_cast<const gchar* const*>(args), name);
}

}  // namespace

WindowConfig window_config_load() {
  WindowConfig config = {FrameMode::kApp, kDefaultWidth, kDefaultHeight, FALSE,
                         config_path()};
  g_autoptr(GKeyFile) file = g_key_file_new();
  if (g_key_file_load_from_file(file, config.path, G_KEY_FILE_NONE, nullptr) &&
      g_key_file_get_integer(file, kGroup, "version", nullptr) == kVersion) {
    g_autofree gchar* frame =
        g_key_file_get_string(file, kGroup, "frame", nullptr);
    if (g_strcmp0(frame, "system") == 0) {
      config.frame = FrameMode::kSystem;
    }
    config.width = read_size(file, "width", kMinimumWidth, kDefaultWidth);
    config.height = read_size(file, "height", kMinimumHeight, kDefaultHeight);
    config.maximized =
        g_key_file_get_boolean(file, kGroup, "maximized", nullptr);
  }
  const gchar* forced = g_getenv("HDS_SYSTEM_FRAME");
  if (g_strcmp0(forced, "1") == 0) {
    config.frame = FrameMode::kSystem;
  } else if (g_strcmp0(forced, "0") == 0) {
    config.frame = FrameMode::kApp;
  }
  return config;
}

void window_config_clear(WindowConfig* config) {
  g_clear_pointer(&config->path, g_free);
}

void window_config_fit_monitor(WindowConfig* config) {
  GdkDisplay* display = gdk_display_get_default();
  if (display == nullptr) {
    return;
  }
  // Wayland names no primary monitor.
  GdkMonitor* monitor = gdk_display_get_primary_monitor(display);
  if (monitor == nullptr) {
    monitor = gdk_display_get_monitor(display, 0);
  }
  if (monitor == nullptr) {
    return;
  }
  GdkRectangle area = {};
  gdk_monitor_get_workarea(monitor, &area);
  if (area.width > 0 && area.height > 0) {
    config->width = MAX(kMinimumWidth, MIN(config->width, area.width));
    config->height = MAX(kMinimumHeight, MIN(config->height, area.height));
  }
}

gboolean launch_is_headless(char** args) {
  return has_argument(args, "--print-components");
}

gboolean launch_is_unique(char** args) {
#ifdef NDEBUG
  return g_getenv("HDS_DATA_DIR") == nullptr && !launch_is_headless(args) &&
         !has_argument(args, "--new-window");
#else
  (void)args;
  return FALSE;
#endif
}
