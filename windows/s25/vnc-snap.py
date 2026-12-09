#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Minimal zero-dependency RFB (VNC) screenshot grabber for verifying Windows 11 ARM64
# simplefb/virtio-gpu display output on Galaxy S25 over adb forward (127.0.0.1:5900).
import socket
import struct
import sys
import zlib


def recv_exact(sock, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError(f"RFB closed after {len(buf)}/{n} bytes")
        buf.extend(chunk)
    return bytes(buf)


def write_png(path, width, height, rgb_bytes):
    def chunk(tag, data):
        return (
            struct.pack(">I", len(data))
            + tag
            + data
            + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
        )

    raw = bytearray()
    stride = width * 3
    for y in range(height):
        raw.append(0)
        raw.extend(rgb_bytes[y * stride : (y + 1) * stride])

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(raw), 6))
        + chunk(b"IEND", b"")
    )
    with open(path, "wb") as f:
        f.write(png)


def grab(host, port, out_png, timeout=15.0):
    s = socket.create_connection((host, port), timeout=timeout)
    s.settimeout(timeout)
    try:
        ver = recv_exact(s, 12)
        if not ver.startswith(b"RFB "):
            raise RuntimeError(f"Unexpected RFB banner: {ver!r}")
        s.sendall(b"RFB 003.008\n")

        n_sec = recv_exact(s, 1)[0]
        if n_sec == 0:
            reason_len = struct.unpack(">I", recv_exact(s, 4))[0]
            raise RuntimeError(recv_exact(s, reason_len).decode("utf-8", "replace"))
        sec_types = recv_exact(s, n_sec)
        if 1 not in sec_types:
            raise RuntimeError(f"No None auth in RFB security types: {list(sec_types)}")
        s.sendall(b"\x01")
        sec_res = struct.unpack(">I", recv_exact(s, 4))[0]
        if sec_res != 0:
            raise RuntimeError(f"RFB auth failed: {sec_res}")

        # ClientInit (shared = 1)
        s.sendall(b"\x01")
        # ServerInit: width, height, 16-byte PixelFormat, name_len, name
        hdr = recv_exact(s, 24)
        w, h = struct.unpack(">HH", hdr[:4])
        name_len = struct.unpack(">I", hdr[20:24])[0]
        name = recv_exact(s, name_len).decode("utf-8", "replace")

        # SetPixelFormat: 32bpp, depth 24, little-endian, true-color, R@16 G@8 B@0 (BGRA/BGRX)
        pf = struct.pack(">BBBBHHHBBB3x", 32, 24, 0, 1, 255, 255, 255, 16, 8, 0)
        s.sendall(b"\x00\x00\x00\x00" + pf)
        # SetEncodings: Raw (0) only
        s.sendall(struct.pack(">BBHi", 2, 0, 1, 0))
        # FramebufferUpdateRequest (incremental=0, full screen)
        s.sendall(struct.pack(">BBHHHH", 3, 0, 0, 0, w, h))

        fb = bytearray(w * h * 3)
        while True:
            msg_type = recv_exact(s, 1)[0]
            if msg_type == 0:  # FramebufferUpdate
                _, n_rects = struct.unpack(">BH", recv_exact(s, 3))
                for _ in range(n_rects):
                    rx, ry, rw, rh, enc = struct.unpack(">HHHHi", recv_exact(s, 12))
                    if enc != 0:
                        raise RuntimeError(f"Unexpected RFB encoding {enc}")
                    data = recv_exact(s, rw * rh * 4)
                    for row in range(rh):
                        src_off = row * rw * 4
                        dst_off = ((ry + row) * w + rx) * 3
                        row_bytes = data[src_off : src_off + rw * 4]
                        # BGRA -> RGB
                        fb[dst_off : dst_off + rw * 3 : 3] = row_bytes[2::4]
                        fb[dst_off + 1 : dst_off + rw * 3 : 3] = row_bytes[1::4]
                        fb[dst_off + 2 : dst_off + rw * 3 : 3] = row_bytes[0::4]
                break
            elif msg_type == 1:  # SetColourMapEntries
                _, _, n_col = struct.unpack(">BHH", recv_exact(s, 5))
                recv_exact(s, n_col * 6)
            elif msg_type == 2:  # Bell
                pass
            elif msg_type == 3:  # ServerCutText
                _, length = struct.unpack(">3sI", recv_exact(s, 7))
                recv_exact(s, length)
            else:
                raise RuntimeError(f"Unknown RFB server message type {msg_type}")

        write_png(out_png, w, h, bytes(fb))
        # Compute simple non-black pixel ratio as quick sanity metric
        non_black = sum(1 for i in range(0, len(fb), 3) if fb[i] or fb[i + 1] or fb[i + 2])
        pct = 100.0 * non_black / (w * h)
        print(f"VNC snap OK: {out_png} ({w}x{h}, name={name!r}, non-black={pct:.1f}%)")
    finally:
        s.close()


if __name__ == "__main__":
    host = sys.argv[1] if len(sys.argv) > 1 else "127.0.0.1"
    port = int(sys.argv[2]) if len(sys.argv) > 2 else 5900
    out = sys.argv[3] if len(sys.argv) > 3 else "/tmp/win11-vnc.png"
    grab(host, port, out)
