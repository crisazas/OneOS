#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Ensure /chosen/memory-map/GpuAddon exists in kernel.kc.adt and rebuild
kernel.kc.trustcache with an owner v2 TrustCache module from CDHashes."""
import argparse
import hashlib
import json
import struct
import sys
from pathlib import Path


def pad4(n: int) -> int:
    return (n + 3) & ~3


def parse_adt(data: bytes, off: int = 0):
    nprops, nchildren = struct.unpack_from("<II", data, off)
    off += 8
    props = []
    for _ in range(nprops):
        raw_name = data[off : off + 32]
        name = raw_name.split(b"\0", 1)[0].decode("ascii")
        length = struct.unpack_from("<I", data, off + 32)[0]
        off += 36
        # High bit (0x80000000) is template flag in Apple DT; mask for byte length
        real_len = length & 0x7FFFFFFF
        val = data[off : off + real_len]
        off += pad4(real_len)
        props.append([name, length, val])
    children = []
    for _ in range(nchildren):
        child, off = parse_adt(data, off)
        children.append(child)
    return {"props": props, "children": children}, off


def encode_adt(node) -> bytes:
    out = bytearray()
    out += struct.pack("<II", len(node["props"]), len(node["children"]))
    for name, length, val in node["props"]:
        bname = name.encode("ascii")
        if len(bname) > 32:
            raise ValueError(f"ADT property name too long: {name}")
        out += bname.ljust(32, b"\0")
        out += struct.pack("<I", length)
        out += val
        pad = pad4(len(val)) - len(val)
        if pad:
            out += b"\0" * pad
    for child in node["children"]:
        out += encode_adt(child)
    return bytes(out)


def node_name(node) -> str:
    for name, _, val in node["props"]:
        if name == "name":
            return val.split(b"\0", 1)[0].decode("ascii")
    return ""


def pad32_ascii(text: str, field_name: str) -> bytes:
    raw = text.encode("ascii")
    if not raw or len(raw) >= 32:
        raise ValueError(f"--{field_name} must be 1..31 ASCII chars, got {len(raw)}")
    return raw.ljust(32, b"\0")


def set_prop(node, name: str, val: bytes, length: int | None = None) -> None:
    prop_len = len(val) if length is None else length
    existing = next((p for p in node["props"] if p[0] == name), None)
    if existing is not None:
        existing[1] = prop_len
        existing[2] = val
    else:
        node["props"].append([name, prop_len, val])


def patch_adt(
    adt_path: Path,
    artwork_subtype: int | None = None,
    display_scale: int | None = None,
    corner_radius: int | None = None,
    memory_class: int | None = None,
    product_id_hex: str | None = None,
    product_name: str | None = None,
    product_description: str | None = None,
    serial_number: str | None = None,
    mlb_serial_number: str | None = None,
    model_number: str | None = None,
    region_info: str | None = None,
    regulatory_model_number: str | None = None,
    clean_promax_identity: bool = False,
    ssd_io_throttle: bool = True,
) -> None:
    raw = adt_path.read_bytes()
    root, end = parse_adt(raw)
    if end != len(raw):
        raise ValueError(f"ADT trailing bytes: parsed {end} of {len(raw)}")
    chosen = next((c for c in root["children"] if node_name(c) == "chosen"), None)
    if chosen is None:
        raise ValueError("ADT missing /chosen")
    mmap = next((c for c in chosen["children"] if node_name(c) == "memory-map"), None)
    if mmap is None:
        raise ValueError("ADT missing /chosen/memory-map")

    changes = []
    if not any(p[0] == "GpuAddon" for p in mmap["props"]):
        mmap["props"].append(["GpuAddon", 16, bytes(16)])
        changes.append("added /chosen/memory-map/GpuAddon")

    if display_scale is not None:
        val = struct.pack("<I", display_scale)
        existing = next((p for p in chosen["props"] if p[0] == "display-scale"), None)
        if existing is not None:
            existing[1] = 4
            existing[2] = val
        else:
            chosen["props"].append(["display-scale", 4, val])
        changes.append(f"/chosen/display-scale={display_scale}")

    if (
        artwork_subtype is not None
        or corner_radius is not None
        or memory_class is not None
        or product_id_hex is not None
        or product_name is not None
        or product_description is not None
        or clean_promax_identity
    ):
        product = next((c for c in root["children"] if node_name(c) == "product"), None)
        if product is None:
            raise ValueError("ADT missing /product")
        if clean_promax_identity:
            # Strip iPhone 17 Pro Max (440 pt) chassis/layout flags so UIKit/UIKeyboardDockView
            # lays out natively for 1179x2556 @3x (393x852 pt) instead of centering a 440 pt dock.
            # Also match host sRGB framebuffer gamut so CoreAnimation skips P3->sRGB conversion.
            drop_keys = {
                "framebuffer-identifier",
                "chrome-identifier",
                "compatible-device-fallback",
                "sub-product-type",
                "fdr-product-type",
                "unique-model",
                "baseband-chipset",
            }
            before = len(product["props"])
            product["props"] = [p for p in product["props"] if p[0] not in drop_keys]
            dropped = before - len(product["props"])
            set_prop(product, "artwork-display-gamut", b"sRGB\0")
            # Set large-format-phone=0 explicitly (matches iPhone16,1 D83AP DeviceTree)
            set_prop(product, "large-format-phone", struct.pack("<I", 0))
            changes.append(f"cleaned /product ProMax identity (-{dropped} keys, large-format-phone=0, gamut=sRGB)")
        if product_name is not None:
            set_prop(product, "product-name", product_name.encode("ascii") + b"\0")
            changes.append(f"/product/product-name={product_name}")
        elif clean_promax_identity:
            set_prop(product, "product-name", b"iPhone 15 Pro\0")
            changes.append("/product/product-name=iPhone 15 Pro")
        if product_description is not None:
            set_prop(product, "product-description", product_description.encode("ascii") + b"\0")
            changes.append(f"/product/product-description={product_description}")
        elif clean_promax_identity:
            set_prop(product, "product-description", b"iPhone 15 Pro\0")
            changes.append("/product/product-description=iPhone 15 Pro")
        if product_id_hex is not None:
            pid_bytes = bytes.fromhex(product_id_hex)
            if len(pid_bytes) != 20:
                raise ValueError(f"--product-id must be 20 bytes (40 hex chars), got {len(pid_bytes)}")
            existing = next((p for p in product["props"] if p[0] == "product-id"), None)
            if existing is not None:
                existing[1] = 20
                existing[2] = pid_bytes
            else:
                product["props"].append(["product-id", 20, pid_bytes])
            changes.append(f"/product/product-id={product_id_hex[:12]}...")
        if memory_class is not None:
            val = struct.pack("<I", memory_class)
            existing = next((p for p in product["props"] if p[0] == "device-perf-memory-class"), None)
            if existing is not None:
                existing[1] = 4
                existing[2] = val
            else:
                product["props"].append(["device-perf-memory-class", 4, val])
            changes.append(f"/product/device-perf-memory-class={memory_class}")
        if artwork_subtype is not None:
            val = struct.pack("<I", artwork_subtype)
            existing = next((p for p in product["props"] if p[0] == "artwork-device-subtype"), None)
            if existing is not None:
                old = struct.unpack("<I", existing[2])[0] if len(existing[2]) == 4 else None
                existing[1] = 4
                existing[2] = val
                changes.append(f"/product/artwork-device-subtype={old}->{artwork_subtype}")
            else:
                product["props"].append(["artwork-device-subtype", 4, val])
                changes.append(f"/product/artwork-device-subtype={artwork_subtype}")
        if corner_radius is not None:
            val = struct.pack("<II", corner_radius, 1)
            set_prop(product, "display-corner-radius", val)
            changes.append(f"/product/display-corner-radius={corner_radius}pt")

    # Root IODeviceTree identity fields read by IOPlatformExpert & libMobileGestalt
    # (Settings -> General -> About: Model Number, Serial Number, Region Info, Regulatory Model).
    # Each field is 32 bytes NUL-padded matching Apple's syscfg/SrNm/0x20 layout.
    for prop_name, value, flag_name in [
        ("serial-number", serial_number, "serial-number"),
        ("mlb-serial-number", mlb_serial_number, "mlb-serial-number"),
        ("model-number", model_number, "model-number"),
        ("region-info", region_info, "region-info"),
        ("regulatory-model-number", regulatory_model_number, "regulatory-model-number"),
    ]:
        if value is not None:
            set_prop(root, prop_name, pad32_ascii(value, flag_name))
            changes.append(f"/{prop_name}={value}")

    if ssd_io_throttle:
        defaults = next((c for c in root["children"] if node_name(c) == "defaults"), None)
        if defaults is not None:
            # Match iPhone18,2 NAND SSD I/O throttle table (5/15/20 ms, window 100 ms) so
            # XNU does not apply its rotating-HDD 85/200 ms stalls to virtio-mmio-block disks.
            ssd_props = [
                ("kern.io_throttle_period_tier1", 5),
                ("kern.io_throttle_period_tier2", 15),
                ("kern.io_throttle_period_tier3", 20),
                ("kern.io_throttle_window_tier3", 100),
            ]
            added_ssd = []
            for key, num in ssd_props:
                val = struct.pack("<I", num)
                existing = next((p for p in defaults["props"] if p[0] == key), None)
                if existing is not None:
                    if existing[2] != val:
                        existing[1] = 4
                        existing[2] = val
                        added_ssd.append(f"{key}={num}")
                else:
                    defaults["props"].append([key, 4, val])
                    added_ssd.append(f"{key}={num}")
            if added_ssd:
                changes.append(f"/defaults({','.join(added_ssd)})")

    if not changes:
        print(f"adt: {adt_path}: already up to date")
        return
    rebuilt = encode_adt(root)
    adt_path.write_bytes(rebuilt)
    print(f"adt: {adt_path}: {', '.join(changes)} ({len(raw)} -> {len(rebuilt)} bytes)")


def load_cdhashes(paths) -> list[bytes]:
    hashes = set()
    for p in paths:
        path = Path(p)
        text = path.read_text()
        if path.suffix == ".json":
            obj = json.loads(text)
            for h in obj.get("cdhashes", []):
                hashes.add(bytes.fromhex(h.strip()))
        else:
            for line in text.splitlines():
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                tok = line.split()[0]
                if len(tok) == 40:
                    hashes.add(bytes.fromhex(tok))
    for h in hashes:
        if len(h) != 20:
            raise ValueError(f"CDHash must be 20 bytes, got {len(h)}")
    return sorted(hashes)


def build_v2_trustcache(cdhashes: list[bytes]) -> bytes:
    uuid = hashlib.sha256(b"oneos-ios-owner-tc:" + b"".join(cdhashes)).digest()[:16]
    out = bytearray()
    out += struct.pack("<I", 2)  # version 2
    out += uuid
    out += struct.pack("<I", len(cdhashes))
    for h in cdhashes:
        # 20-byte cdhash, hash_type=2 (SHA-256), flags=0, constraint_category=0, reserved=0
        out += h + bytes([2, 0, 0, 0])
    return bytes(out)


def pack_multi_trustcache(modules: list[bytes]) -> bytes:
    header_size = 4 + 4 * len(modules)
    offsets = []
    cur = header_size
    for m in modules:
        offsets.append(cur)
        cur += len(m)
    out = bytearray()
    out += struct.pack("<I", len(modules))
    for off in offsets:
        out += struct.pack("<I", off)
    for m in modules:
        out += m
    return bytes(out)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--adt", type=Path, help="ADT file to ensure /chosen/memory-map/GpuAddon and display properties")
    ap.add_argument("--artwork-subtype", type=int, default=None, help="Set /product/artwork-device-subtype (e.g. 2556 for 1179x2556 @3x)")
    ap.add_argument("--display-scale", type=int, default=None, help="Set /chosen/display-scale (e.g. 3 for @3x)")
    ap.add_argument("--corner-radius", type=int, default=None, help="Set /product/display-corner-radius in points (e.g. 39 for S25/S26)")
    ap.add_argument("--memory-class", type=int, default=None, help="Set /product/device-perf-memory-class (e.g. 8 for ~8 GiB VM)")
    ap.add_argument("--product-id", type=str, default=None, help="Set 20-byte /product/product-id hex (e.g. 4f2b231e0de7fd321395ca8a6a1d67fd435ab76f for iPhone16,1 15 Pro 1179x2556)")
    ap.add_argument("--product-name", type=str, default=None, help="Set /product/product-name (e.g. 'iPhone 15 Pro')")
    ap.add_argument("--product-description", type=str, default=None, help="Set /product/product-description (Settings -> About Model Name)")
    ap.add_argument("--serial-number", type=str, default=None, help="Set root /serial-number (32-byte NUL-padded, e.g. G6T15PRO0001)")
    ap.add_argument("--mlb-serial-number", type=str, default=None, help="Set root /mlb-serial-number (32-byte NUL-padded)")
    ap.add_argument("--model-number", type=str, default=None, help="Set root /model-number (32-byte NUL-padded, e.g. MTUX3LL/A)")
    ap.add_argument("--region-info", type=str, default=None, help="Set root /region-info (32-byte NUL-padded, e.g. LL/A)")
    ap.add_argument("--regulatory-model-number", type=str, default=None, help="Set root /regulatory-model-number (32-byte NUL-padded, e.g. A2848)")
    ap.add_argument("--clean-promax-identity", action="store_true", help="Strip iPhone Pro Max /product layout keys (large-format-phone, etc.) and set sRGB gamut")
    ap.add_argument("--tc-out", type=Path, help="Output merged multi-trustcache file")
    ap.add_argument("--base-tc", type=Path, nargs="*", default=[], help="Base raw v2 trustcache files")
    ap.add_argument("--cdhashes", type=Path, nargs="*", default=[], help="Owner .cdhashes or .json files")
    args = ap.parse_args()

    if args.adt:
        patch_adt(
            args.adt,
            artwork_subtype=args.artwork_subtype,
            display_scale=args.display_scale,
            corner_radius=args.corner_radius,
            memory_class=args.memory_class,
            product_id_hex=args.product_id,
            product_name=args.product_name,
            product_description=args.product_description,
            serial_number=args.serial_number,
            mlb_serial_number=args.mlb_serial_number,
            model_number=args.model_number,
            region_info=args.region_info,
            regulatory_model_number=args.regulatory_model_number,
            clean_promax_identity=args.clean_promax_identity,
        )

    if args.tc_out:
        modules = [p.read_bytes() for p in args.base_tc]
        owner_hashes = load_cdhashes(args.cdhashes)
        if owner_hashes:
            owner_tc = build_v2_trustcache(owner_hashes)
            modules.append(owner_tc)
            print(f"trustcache: built owner v2 module with {len(owner_hashes)} CDHash(es):")
            for h in owner_hashes:
                print(f"  {h.hex()}")
        merged = pack_multi_trustcache(modules)
        args.tc_out.write_bytes(merged)
        print(f"trustcache: wrote {args.tc_out} ({len(modules)} modules, {len(merged)} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
