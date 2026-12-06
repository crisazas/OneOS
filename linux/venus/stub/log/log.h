/* linux-x400: minimal Android log stub for building virglrenderer with the NDK (MIT). */
#pragma once
#include <android/log.h>
#ifndef LOG_PRI
#define LOG_PRI(prio, tag, ...) __android_log_print(prio, tag, __VA_ARGS__)
#endif
