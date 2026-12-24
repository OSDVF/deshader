// Stub header for translate-c: launcher C APIs.
#ifndef DESHADER_C_LAUNCHER_H
#define DESHADER_C_LAUNCHER_H

#ifndef _GNU_SOURCE
#define _GNU_SOURCE 1
#endif

#include <nfd.h>

#ifdef _WIN32
#include <windows.h>
#include <processthreadsapi.h>
#include <libloaderapi.h>
#include <winuser.h>
#else
#ifdef __linux__
#include <gtk/gtk.h>
#endif
#include <sys/stat.h>
#include <dlfcn.h>
#include <unistd.h>
#endif

#endif
