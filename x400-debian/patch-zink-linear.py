#!/usr/bin/env python3
"""Zink 25.0.7 (Debian 13's libgallium) refuses a dmabuf whose modifier is DRM_FORMAT_MOD_INVALID unless the driver is Turnip, NVK or llvmpipe
(zink_resource.c zink_resource_from_handle: "display server doesn't support DRI3 modifiers and driver can't handle INVALID<->LINEAR!", can_do_invalid_linear_modifier
set in zink_screen.c only for those three). KWin 6.3.6 sends such dmabufs (plasmashell's), and `capture` cannot negotiate a stream either; with Venus/Mali it is always
LINEAR in practice (the guest libvulkan_virtio makes linear images: vtest-image-modifier.patch). This turns the test into a no-op in the image's libgallium:
  libgallium-25.0.7-2+deb13u1.so @0xcf42a4: `ldrb w3,[x3,#811]; tbz w3,#0,<error path>` (the can_do_invalid_linear_modifier test, 3607fce3) -> `nop` (d503201f); the fallthrough stores modifier = LINEAR
It checks the original bytes and the build-id of the library first, so a different build is refused, never patched blindly. Usage: patch-zink-linear.py <path to libgallium>"""
import struct, sys, hashlib
OFF, OLD, NEW = 0xcf42a4, 0x3607fce3, 0xd503201f
p = sys.argv[1]
d = bytearray(open(p, 'rb').read())
cur = struct.unpack_from('<I', d, OFF)[0]
if cur == NEW: print('already patched'); sys.exit(0)
if cur != OLD or d.find(b"can't handle INVALID<->LINEAR") < 0:
    sys.exit('not the expected libgallium (bytes %08x at 0x%x): refusing to patch' % (cur, OFF))
struct.pack_into('<I', d, OFF, NEW)
open(p, 'wb').write(d)
print('patched %s at 0x%x: %08x -> %08x (sha256 %s)' % (p, OFF, OLD, NEW, hashlib.sha256(d).hexdigest()[:16]))
