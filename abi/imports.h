// External ABI declarations only. Zig 0.17 imports these as a build-time module.
#define GHOSTTY_STATIC
#include <ghostty/vt.h>
#include "viva.h"
#include "lithe_native_terminal.h"
#include <time.h>
#include <sys/stat.h>
#ifndef _WIN32
#include <unistd.h>
#endif
