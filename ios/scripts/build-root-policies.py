#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Generate local owner RSA-3072 keys and VerifiedRoot policies (root-policies.bin + RootAnchor.c)
for the local iOS 27.0.1 (24A446) raw APFS OS and SystemOS images."""
import hashlib
import importlib.util
import json
from pathlib import Path
import struct
import subprocess
import sys
import uuid

REPO = Path(__file__).resolve().parents[2]
ONEIOS = REPO / 'out/ios/src/OneiOS'
IMG_DIR = ONEIOS / 'out/image-gunyah/24A446'
MANIFEST_PY = ONEIOS / 'external/Droid-VM-UniXNU/kits/VerifiedRoot/tools/manifest.py'
OUT = REPO / 'out/ios/verified-root'
KEYS = OUT / 'keys'


def main():
    spec = importlib.util.spec_from_file_location('verified_manifest', MANIFEST_PY)
    manifest_tool = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(manifest_tool)

    img_manifest = json.loads((IMG_DIR / 'manifest.json').read_text())
    entries = {f['role']: f for f in img_manifest['files'] if f.get('role') in ('os', 'systemos', 'app')}
    assert 'os' in entries and 'systemos' in entries and 'app' in entries, 'Missing os/systemos/app in manifest.json'

    KEYS.mkdir(parents=True, exist_ok=True)
    priv = KEYS / 'owner.pem'
    pub = KEYS / 'owner-public.pem'
    if not priv.is_file() or not pub.is_file():
        print('==> Generating local 3072-bit RSA owner keypair...')
        subprocess.run(['openssl', 'genrsa', '-out', str(priv), '3072'], check=True)
        subprocess.run(['openssl', 'rsa', '-in', str(priv), '-pubout', '-out', str(pub)], check=True)

    anchor = manifest_tool.public_anchor(pub)
    assert len(anchor) == 395, f'Unexpected anchor length {len(anchor)}'
    (OUT / 'RootAnchor.c').write_text(
        '#include <stdint.h>\n'
        'const uint8_t verified_root_key[395] = {'
        + ','.join(str(b) for b in anchor)
        + '};\n'
    )
    print(f'==> Owner anchor ready (395 bytes, sha256={hashlib.sha256(anchor).hexdigest()[:16]}...)')

    manifests = []
    for role, name in (('os', 'OS'), ('systemos', 'SystemOS'), ('app', 'App')):
        entry = entries[role]
        raw = IMG_DIR / entry['path']
        size = entry['size']
        vol_uuid = uuid.UUID(entry['apfs']['volumes'][0]['uuid'])
        pol_dir = OUT / '24A446' / name
        mpath = pol_dir / 'manifest.bin'
        if mpath.is_file() and (pol_dir / 'trusted-key.bin').is_file() and (pol_dir / 'trusted-key.bin').read_bytes() == anchor:
            print(f'==> Reusing cached {name} manifest ({mpath.stat().st_size} bytes)')
        else:
            print(f'==> Signing {name} ({raw.name}, {size / (1024**3):.2f} GiB, UUID={vol_uuid})...')
            with raw.open('rb', buffering=4 << 20) as stream:
                rec = manifest_tool.make(stream, size, priv, pub, vol_uuid, 1, pol_dir)
            assert rec['image_sha256'] == entry['sha256'], f'{name} sha256 mismatch!'
            print(f'    signed {name}: {mpath.stat().st_size} bytes, blocks={rec["block_count"]}')
        manifests.append(mpath.read_bytes())

    cursor = 32 + 16 * len(manifests)
    table = bytearray()
    for data in manifests:
        table += struct.pack('<QQ', cursor, len(data))
        cursor += len(data)
    bundle = struct.pack('<8sQQQ', b'VROOTB01', 1, len(manifests), cursor) + table + b''.join(manifests)
    bundle_path = OUT / 'root-policies.bin'
    bundle_path.write_bytes(bundle)
    print(f'==> Wrote {bundle_path} ({len(bundle)} bytes, {len(bundle)/(1024**2):.1f} MiB)')


if __name__ == '__main__':
    main()
