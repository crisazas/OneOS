#!/usr/bin/env python3
"""KWin 6.3.6's screencast plugin defers a frame when less than 1000*denom/num ms have passed since the last one (ScreenCastStream::scheduleRecord, max_framerate),
and 6.3 only offers max_framerate as a range up to the output's rate (90/1), so capture cannot ask for "0/1 = no limit" as it does on Ubuntu's 6.6: each frame is
held back ~11 ms against an 11.1 ms cycle and the stream drops to 67-79 fps. This turns that interval into 0:
  screencast.so @0x1f234: `mul w24, w24, w3` (1b037f18) -> `mov w24, wzr` (2a1f03f8); the udiv after it then yields 0 and nothing is ever deferred.
Checks the original bytes (and the neighbouring udiv) first. Usage: patch-kwin-screencast.py <in screencast.so> [out]  (default: in place)"""
import struct, sys, hashlib
OFF, OLD, NEW = 0x1f234, 0x1b037f18, 0x2a1f03f8
src = sys.argv[1]; dst = sys.argv[2] if len(sys.argv) > 2 else src
d = bytearray(open(src, 'rb').read())
cur, nxt = struct.unpack_from('<II', d, OFF)
if cur == NEW: print('already patched')
elif cur != OLD or nxt != 0x1ac20b18: sys.exit('not the expected screencast.so (%08x %08x at 0x%x): refusing to patch' % (cur, nxt, OFF))
else: struct.pack_into('<I', d, OFF, NEW)
open(dst, 'wb').write(d)
print('wrote %s (sha256 %s)' % (dst, hashlib.sha256(d).hexdigest()[:16]))
