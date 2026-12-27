#include "native_splash.h"

namespace {

// These are the ones of splash.dart (HdsColors.splash, splashLogoSize);
// test/startup_test.dart compares them.
constexpr double kBackground[] = {0x0C / 255.0, 0x0C / 255.0, 0x0E / 255.0};
double logo_size(double window_height) {
  return CLAMP(window_height * 0.45, 120.0, 340.0);
}

// The engine is started after this time even if nothing was drawn, as on a
// workspace nobody looks at.
constexpr guint kDrawTimeoutMs = 100;

// When a start is so late that a word is due.
constexpr guint kLateSeconds = 20;
constexpr char kLateText[] = "handuFORGE is taking longer than expected to start.";
constexpr double kTextGap = 24;

// Where the window keeps it.
constexpr char kKey[] = "native-splash";

struct NativeSplash {
  GtkWidget* holder;
  // Above the view, so it covers the view until that has a frame. On Wayland
  // Flutter's own surface is above both.
  GtkWidget* drawing;
  GdkPixbuf* logo;
  // Until it is in the window.
  FlView* view;
  NativeSplashStarted started;
  guint start_source;
  guint late_source;
  gulong paint_handler;
  gboolean late;
  gint64 start_us;
  gint64 mapped_us;
  gint64 drawn_us;
  gint64 realized_us;
};

gint64 since_start(NativeSplash* self) {
  return g_get_monotonic_time() - self->start_us;
}

// The window was closed.
void stop(NativeSplash* self) {
  g_clear_handle_id(&self->start_source, g_source_remove);
  g_clear_handle_id(&self->late_source, g_source_remove);
}

void splash_free(gpointer data) {
  NativeSplash* self = static_cast<NativeSplash*>(data);
  stop(self);
  g_clear_object(&self->view);
  g_clear_object(&self->logo);
  g_free(self);
}

gboolean draw_cb(GtkWidget* widget, cairo_t* cr, gpointer data) {
  NativeSplash* self = static_cast<NativeSplash*>(data);
  const double width = gtk_widget_get_allocated_width(widget);
  const double height = gtk_widget_get_allocated_height(widget);
  cairo_set_source_rgb(cr, kBackground[0], kBackground[1], kBackground[2]);
  cairo_paint(cr);

  const double size = logo_size(height);
  if (self->logo != nullptr) {
    // The file has more pixels than the logo has on most screens, so it is
    // scaled here, where one unit is a pixel of the screen or a part of one.
    cairo_save(cr);
    cairo_translate(cr, (width - size) / 2, (height - size) / 2);
    cairo_scale(cr, size / gdk_pixbuf_get_width(self->logo),
                size / gdk_pixbuf_get_height(self->logo));
    gdk_cairo_set_source_pixbuf(cr, self->logo, 0, 0);
    cairo_paint(cr);
    cairo_restore(cr);
  }

  if (self->late) {
    g_autoptr(PangoLayout) layout =
        gtk_widget_create_pango_layout(widget, kLateText);
    int text_width = 0;
    pango_layout_get_pixel_size(layout, &text_width, nullptr);
    cairo_set_source_rgb(cr, 0.7, 0.7, 0.73);
    cairo_move_to(cr, (width - text_width) / 2, (height + size) / 2 + kTextGap);
    pango_cairo_show_layout(cr, layout);
  }

  if (self->drawn_us == 0) {
    self->drawn_us = since_start(self);
  }
  return TRUE;
}

gboolean late_cb(gpointer data) {
  NativeSplash* self = static_cast<NativeSplash*>(data);
  self->late_source = 0;
  self->late = TRUE;
  gtk_widget_queue_draw(self->drawing);
  return G_SOURCE_REMOVE;
}

// Closing asks the app, which can answer only once it runs. When the start is
// late it may never do so: then the window just goes, and the app with it.
gboolean delete_cb(GtkWidget* window, GdkEvent* event, gpointer data) {
  NativeSplash* self = static_cast<NativeSplash*>(data);
  if (self->drawing == nullptr || !self->late) {
    return FALSE;
  }
  gtk_widget_destroy(window);
  return TRUE;
}

// Flutter has drawn: its picture replaces this one.
void first_frame_cb(NativeSplash* self) {
  if (self->drawing == nullptr) {
    return;
  }
  if (g_strcmp0(g_getenv("HDS_STARTUP_TRACE"), "1") == 0) {
    g_printerr("hf-native {\"window_mapped_us\":%" G_GINT64_FORMAT
               ",\"splash_drawn_us\":%" G_GINT64_FORMAT
               ",\"view_realized_us\":%" G_GINT64_FORMAT
               ",\"first_frame_us\":%" G_GINT64_FORMAT "}\n",
               self->mapped_us, self->drawn_us, self->realized_us,
               since_start(self));
  }
  g_clear_handle_id(&self->late_source, g_source_remove);
  gtk_widget_destroy(self->drawing);
  self->drawing = nullptr;
  g_clear_object(&self->logo);
}

gboolean start_cb(gpointer data) {
  NativeSplash* self = static_cast<NativeSplash*>(data);
  self->start_source = 0;
  FlView* view = self->view;
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_show(GTK_WIDGET(view));
  // The window is shown, so this realizes the view, which starts the engine.
  gtk_container_add(GTK_CONTAINER(self->holder), GTK_WIDGET(view));
  self->realized_us = since_start(self);
  self->started(view);
  g_clear_object(&self->view);
  return G_SOURCE_REMOVE;
}

// The first picture is on its way to the screen. Starting the engine keeps
// this thread busy for a while, so it comes after that.
void after_paint_cb(GdkFrameClock* clock, GObject* window) {
  NativeSplash* self =
      static_cast<NativeSplash*>(g_object_get_data(window, kKey));
  if (self->drawn_us == 0) {
    return;
  }
  g_signal_handler_disconnect(clock, self->paint_handler);
  if (self->start_source != 0) {
    g_source_remove(self->start_source);
    self->start_source = g_idle_add(start_cb, self);
  }
}

}  // namespace

void native_splash_show(GtkWindow* window,
                        const gchar* logo,
                        gint64 start_us) {
  NativeSplash* self = g_new0(NativeSplash, 1);
  self->start_us = start_us;
  self->logo =
      logo == nullptr ? nullptr : gdk_pixbuf_new_from_file(logo, nullptr);
  g_object_set_data_full(G_OBJECT(window), kKey, self, splash_free);
  g_signal_connect_swapped(window, "destroy", G_CALLBACK(stop), self);
  // Before the view's own handler.
  g_signal_connect(window, "delete-event", G_CALLBACK(delete_cb), self);

  self->holder = gtk_overlay_new();
  gtk_container_add(GTK_CONTAINER(window), self->holder);
  self->drawing = gtk_drawing_area_new();
  gtk_overlay_add_overlay(GTK_OVERLAY(self->holder), self->drawing);
  gtk_overlay_set_overlay_pass_through(GTK_OVERLAY(self->holder), self->drawing,
                                       TRUE);
  g_signal_connect(self->drawing, "draw", G_CALLBACK(draw_cb), self);
  gtk_widget_show_all(self->holder);

  self->late_source = g_timeout_add_seconds(kLateSeconds, late_cb, self);
  gtk_widget_show(GTK_WIDGET(window));
  self->mapped_us = since_start(self);
  // Send the request now: the answer comes while the caller makes the view.
  gdk_display_flush(gtk_widget_get_display(GTK_WIDGET(window)));
}

void native_splash_start(GtkWindow* window,
                         FlView* view,
                         NativeSplashStarted started) {
  NativeSplash* self =
      static_cast<NativeSplash*>(g_object_get_data(G_OBJECT(window), kKey));
  self->view = FL_VIEW(g_object_ref_sink(view));
  self->started = started;
  self->start_source = g_timeout_add(kDrawTimeoutMs, start_cb, self);
  self->paint_handler = g_signal_connect_object(
      gtk_widget_get_frame_clock(GTK_WIDGET(window)), "after-paint",
      G_CALLBACK(after_paint_cb), window, G_CONNECT_AFTER);
}
