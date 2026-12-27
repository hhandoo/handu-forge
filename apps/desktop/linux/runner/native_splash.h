#ifndef RUNNER_NATIVE_SPLASH_H_
#define RUNNER_NATIVE_SPLASH_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Called once the view's engine runs.
typedef void (*NativeSplashStarted)(FlView* view);

// Shows `window` with the logo at once, before Flutter starts. The drawing
// goes away when Flutter has drawn its first frame, which looks the same
// (splash.dart).
//
// @logo: the picture's file. A missing one leaves the plain background.
// @start_us: g_get_monotonic_time() at the start of the process, for the
// times printed with HDS_STARTUP_TRACE=1.
void native_splash_show(GtkWindow* window, const gchar* logo, gint64 start_us);

// Puts `view` under the logo of `window` and starts its engine, as soon as
// the logo is on its way to the screen.
void native_splash_start(GtkWindow* window,
                         FlView* view,
                         NativeSplashStarted started);

#endif  // RUNNER_NATIVE_SPLASH_H_
