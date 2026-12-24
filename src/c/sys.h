// Stub header for translate-c: C system APIs used by the Deshader library.
#ifndef DESHADER_C_SYS_H
#define DESHADER_C_SYS_H

#ifndef _GNU_SOURCE
#define _GNU_SOURCE 1
#endif

#ifdef _WIN32
#include <windows.h>
#include <libloaderapi.h>
#include <processthreadsapi.h>
#include <GL/gl.h>
#else
#include <dlfcn.h>
#include <unistd.h>
#include <sys/stat.h>
#include <stdlib.h>
#include <string.h>
#ifdef __linux__
#include <link.h>
#endif
#endif

#endif
