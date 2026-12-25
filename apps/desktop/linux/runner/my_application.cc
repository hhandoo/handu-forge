#include "my_application.h"

#include <flutter_linux/flutter_linux.h>

#include "flutter/generated_plugin_registrant.h"
#include "native_splash.h"
#include "window_config.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  gint64 start_us;
};

// Seen before the first frame and at the edges while the window grows.
static constexpr char kBackgroundColor[] = "#0C0C0E";

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Tells Dart what was decided here. Dart reads the last value of each, so an
// argument the user typed cannot win.
static void append_launch_arguments(MyApplication* self,
                                    const WindowConfig& config) {
  g_autoptr(GStrvBuilder) builder = g_strv_builder_new();
  if (self->dart_entrypoint_arguments != nullptr) {
    g_strv_builder_addv(
        builder, const_cast<const char**>(self->dart_entrypoint_arguments));
  }
  g_strv_builder_add(builder, config.frame == FrameMode::kApp
                                  ? "--hf-frame=app"
                                  : "--hf-frame=system");
  g_autofree gchar* file = g_strconcat("--hf-window-file=", config.path, nullptr);
  g_strv_builder_add(builder, file);
  g_autofree gchar* start =
      g_strdup_printf("--hf-start-us=%" G_GINT64_FORMAT, self->start_us);
  g_strv_builder_add(builder, start);
  g_strfreev(self->dart_entrypoint_arguments);
  self->dart_entrypoint_arguments = g_strv_builder_end(builder);
}

// The view's engine runs: what needs it.
static void view_started(FlView* view) {
  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  // A second start: show the window there is. On Wayland the compositor
  // decides whether that raises it or only marks its task bar entry.
  GList* windows = gtk_application_get_windows(GTK_APPLICATION(application));
  if (windows != nullptr) {
    gtk_window_present(GTK_WINDOW(windows->data));
    return;
  }

  WindowConfig config = window_config_load();
  window_config_fit_monitor(&config);
  append_launch_arguments(self, config);

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  gtk_window_set_default_size(window, config.width, config.height);

  if (config.frame == FrameMode::kApp) {
    // The app draws the title bar (ADR-0061). A title bar widget, set before
    // the window is realized, is what makes GTK tell the desktop that this
    // window decorates itself; "not decorated" alone tells KDE Plasma to draw
    // its own (that was the second title bar of ADR-0033). The widget is
    // never shown, and "not decorated" keeps GTK from drawing a frame too.
    gtk_window_set_titlebar(window, gtk_header_bar_new());
    gtk_window_set_decorated(window, FALSE);
  }

  // Below this size the workbench's panels no longer fit, so the window
  // manager is asked not to go smaller.
  GdkGeometry hints = {};
  hints.min_width = kMinimumWidth;
  hints.min_height = kMinimumHeight;
  gtk_window_set_geometry_hints(window, nullptr, &hints, GDK_HINT_MIN_SIZE);

  // After the title bar, whose own (empty) title would replace this one.
  gtk_window_set_title(window, "handuFORGE");

  // The pictures bundled with the app: the window's icon (task bar, Alt+Tab),
  // which so shows even when no desktop entry names one, and the splash.
  g_autofree gchar* logo = nullptr;
  g_autofree gchar* exe = g_file_read_link("/proc/self/exe", nullptr);
  if (exe != nullptr) {
    g_autofree gchar* dir = g_path_get_dirname(exe);
    g_autofree gchar* brand = g_build_filename(
        dir, "data", "flutter_assets", "assets", "brand", nullptr);
    g_autofree gchar* icon =
        g_build_filename(brand, "handuforge-128.png", nullptr);
    gtk_window_set_icon_from_file(window, icon, nullptr);
    logo = g_build_filename(brand, "handuforge-512.png", nullptr);
  }

  g_autoptr(GtkCssProvider) css = gtk_css_provider_new();
  g_autofree gchar* rule =
      g_strdup_printf("window { background-color: %s; }", kBackgroundColor);
  gtk_css_provider_load_from_data(css, rule, -1, nullptr);
  gtk_style_context_add_provider(
      gtk_widget_get_style_context(GTK_WIDGET(window)),
      GTK_STYLE_PROVIDER(css), GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);

  if (config.maximized) {
    gtk_window_maximize(window);
  }
  window_config_clear(&config);

  // Before the view, whose making takes longer than the desktop needs to
  // answer.
  const gboolean headless = launch_is_headless(self->dart_entrypoint_arguments);
  if (!headless) {
    native_splash_show(window, logo, self->start_us);
  }

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);
  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  gdk_rgba_parse(&background_color, kBackgroundColor);
  fl_view_set_background_color(view, &background_color);

  if (headless) {
    // It only prints: the engine starts in a window that is never shown.
    gtk_widget_show(GTK_WIDGET(view));
    gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));
    gtk_widget_realize(GTK_WIDGET(view));
    view_started(view);
  } else {
    native_splash_start(window, view, view_started);
  }
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    // A broken session bus must not keep the app from starting: it then runs
    // without looking for a first copy.
    g_warning("Failed to register: %s", error->message);
    g_clear_error(&error);
    g_application_set_flags(application, G_APPLICATION_NON_UNIQUE);
    if (!g_application_register(application, nullptr, &error)) {
      g_warning("Failed to register: %s", error->message);
      *exit_status = 1;
      return TRUE;
    }
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new(gint64 start_us, gboolean unique) {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  // Zero, not a named flag: G_APPLICATION_DEFAULT_FLAGS needs GLib 2.74 and
  // G_APPLICATION_FLAGS_NONE is deprecated since then.
  const GApplicationFlags flags =
      unique ? static_cast<GApplicationFlags>(0) : G_APPLICATION_NON_UNIQUE;
  MyApplication* self = MY_APPLICATION(
      g_object_new(my_application_get_type(), "application-id", APPLICATION_ID,
                   "flags", flags, nullptr));
  self->start_us = start_us;
  return self;
}
