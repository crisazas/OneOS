// LD_PRELOAD shim for KWin 6.3.6 (Debian 13): the --virtual output gets one 60 Hz mode and 6.3 has no way to add another (no kscreen-doctor addCustomMode,
// no kwinoutputconfig.json customModes, no --refresh-rate). VirtualOutput::init makes it with OutputMode::OutputMode(QSize const&, uint refreshMilliHz, Flags) with 60000
// (libkwin 6.3.6 0x54bea0: mov w2,#0xea60 then bl OutputMode ctor through the PLT; the constructor is exported, 0x221be0). This exports the same symbol: when the refresh rate
// is 60000 it asks for X400_HZ (default 90) * 1000 instead and calls the real one. Only KWin's `--virtual` loads one 60000 mode, so nothing else is touched.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

typedef void (*mode_ctor)(void *self, const void *size, unsigned refresh, unsigned flags);

__attribute__((visibility("default"))) void _ZN4KWin10OutputModeC1ERK5QSizej6QFlagsINS0_4FlagEE(void *self, const void *size, unsigned refresh, unsigned flags)
{
	static mode_ctor real;
	if (!real) {
		real = (mode_ctor)dlsym(RTLD_NEXT, "_ZN4KWin10OutputModeC1ERK5QSizej6QFlagsINS0_4FlagEE");
		if (!real) { fprintf(stderr, "x400_kwin_hz: the real OutputMode constructor was not found\n"); abort(); }
	}
	if (refresh == 60000) {
		const char *e = getenv("X400_HZ");
		unsigned hz = e ? (unsigned)atoi(e) : 90;
		if (hz >= 30 && hz <= 144 && hz != 60) { fprintf(stderr, "x400_kwin_hz: OutputMode 60000 -> %u\n", hz * 1000); refresh = hz * 1000; }
	}
	real(self, size, refresh, flags);
}
// the C2 (base object) constructor is the same code in libkwin 6.3.6 (an alias): export it too so either symbol name is covered
__attribute__((visibility("default"))) void _ZN4KWin10OutputModeC2ERK5QSizej6QFlagsINS0_4FlagEE(void *self, const void *size, unsigned refresh, unsigned flags)
{ _ZN4KWin10OutputModeC1ERK5QSizej6QFlagsINS0_4FlagEE(self, size, refresh, flags); }
