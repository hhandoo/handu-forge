#ifndef FLUTTER_MY_APPLICATION_H_
#define FLUTTER_MY_APPLICATION_H_

#include <gtk/gtk.h>

G_DECLARE_FINAL_TYPE(MyApplication,
                     my_application,
                     MY,
                     APPLICATION,
                     GtkApplication)

/**
 * my_application_new:
 *
 * @start_us: g_get_monotonic_time() at the start of the process.
 * @unique: whether a second start shows this one's window instead of its own.
 *
 * Creates a new Flutter-based application.
 *
 * Returns: a new #MyApplication.
 */
MyApplication* my_application_new(gint64 start_us, gboolean unique);

#endif  // FLUTTER_MY_APPLICATION_H_
