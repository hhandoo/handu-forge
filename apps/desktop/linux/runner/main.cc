#include <stdio.h>
#include <unistd.h>

#include "my_application.h"
#include "window_config.h"

int main(int argc, char** argv) {
  const gint64 start_us = g_get_monotonic_time();
  MyApplication* app = my_application_new(start_us, launch_is_unique(argv));
  const int status = g_application_run(G_APPLICATION(app), argc, argv);
  // The engine's raster thread may still draw a frame here. Returning would
  // run the destructors of the libraries it uses (the graphics driver, LLVM)
  // under it, which crashed the process on its way out. Everything the app
  // has to finish was done by its exit handler.
  fflush(nullptr);
  _exit(status);
}
