#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Build libDroidVMSourceStorage.a (IOBlockStorageDevice, NativeVirtioBlock, NativeRamBlock,
DroidVMSourceStorage, DroidVMSourceRootPolicies, DroidVMDataStore, VerifiedRoot) on Linux
inside oneos-ios-builder for the native-EL1 Gunyah XNU kernel."""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

def helper(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

def main():
    tree = Path(sys.argv[1]).resolve()
    oneios = Path(os.environ.get('ONEOS_WORK', '/work'))
    repo = Path(os.environ.get('ONEOS_REPO', '/repo'))
    droidvm_repo = oneios / 'external/UniXNU-droidvm'
    unixnu_repo = oneios / 'external/Droid-VM-UniXNU'
    anchor_src = repo / 'out/ios/verified-root/RootAnchor.c'
    if not anchor_src.is_file():
        raise SystemExit(f'Missing {anchor_src}; run ios/scripts/build-root-policies.py first')

    compile_helper = helper('source_compile', tree / 'scripts/build-sheng-source-drivers.py')
    target = helper('source_target', tree / 'scripts/kernel_target.py')

    storage = tree / 'refer/IOStorageFamily'
    package = droidvm_repo / 'package'
    out = tree / 'build/droidvm-source-storage'
    out.mkdir(parents=True, exist_ok=True)

    storage_inc = tree / 'build/storage-abi/include'
    assert (storage_inc / 'IOKit/storage/IOBlockStorageDevice.h').is_file(), f'Missing {storage_inc}'

    anchor = out / 'RootAnchor.c'
    shutil.copyfile(anchor_src, anchor)

    base = out / 'IOBlockStorageDevice.cpp'
    original = (storage / 'IOBlockStorageDevice.cpp').read_text()
    macro = 'OSDefineMetaClassAndAbstractStructors(IOBlockStorageDevice,IOService)'
    assert original.count(macro) == 1
    base.write_text(original.replace(macro, '''
extern "C" const OSMetaClass *native_source_storage_parent(void);
OSDefineMetaClassWithInit(IOBlockStorageDevice, IOService, )
IOBlockStorageDevice::MetaClass::MetaClass()
    : OSMetaClass("UniXNUBlockStorageDevice", native_source_storage_parent(), sizeof(IOBlockStorageDevice)) {}
OSDefineAbstractStructors(IOBlockStorageDevice, IOService)
OSDefineOperatorMethods(IOBlockStorageDevice)
'''))

    virtio = out / 'NativeVirtioBlock.cpp'
    text = (unixnu_repo / 'drivers/VirtioMmioBlock/NativeVirtioBlock.cpp').read_text()
    for old_text, new_text in (
        ('#include <vm/vm_map.h>\n', '#include <vm/vm_map.h>\n#include <vm/vm_kern_xnu.h>\n#include <mach/mach_vm.h>\n'),
        ('vm_map_protect(kernel_map, verifiedStorage, verifiedStorage + verifiedStorageBytes,\n      VM_PROT_READ, TRUE)',
         'mach_vm_protect(kernel_map, verifiedStorage, verifiedStorageBytes,\n      TRUE, VM_PROT_READ)'),
    ):
        assert text.count(old_text) == 1, f'Unexpected NativeVirtioBlock.cpp: {old_text!r}'
        text = text.replace(old_text, new_text)
    virtio.write_text(text)

    patches = sorted((droidvm_repo / 'ipados27/patches/VirtioMmioBlock').glob('*.patch'))
    for patch in patches:
        r = subprocess.run(['patch', '--silent', '--forward', '--no-backup-if-mismatch', str(virtio), '-i', str(patch)],
                           text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if r.returncode:
            raise SystemExit(f'{patch.name} failed:\n{r.stdout}')

    gunyah_data = out / 'GunyahDataBlock.cpp'
    shutil.copyfile(repo / 'ios/drivers/GunyahDataBlock.cpp', gunyah_data)

    source_storage = out / 'DroidVMSourceStorage.cpp'
    ss_text = (package / 'DroidVMSourceStorage.cpp').read_text()
    for old_text, new_text in (
        ('extern "C" void source_storage_ram_init(void) __asm__("__GLOBAL__sub_I_NativeRamBlock.cpp");',
         'extern "C" void source_storage_gunyah_data_init(void) __asm__("__GLOBAL__sub_I_GunyahDataBlock.cpp");'),
        ('    "    \'IOClass\'         = NativeRamBlock;"\n'
         '    "    \'IOMatchCategory\' = NativeRamBlock;"\n'
         '    "    \'IOProviderClass\' = IOResources;"\n'
         '    "    \'IOResourceMatch\' = IOBSD;"\n'
         '    "    \'IOProbeScore\'    = 1000:32;"',
         '    "    \'IOClass\'         = GunyahDataBlock;"\n'
         '    "    \'IOProviderClass\' = IOPlatformDevice;"\n'
         '    "    \'IOProbeScore\'    = 500:32;"'),
        ('    source_storage_ram_init();',
         '    source_storage_gunyah_data_init();'),
    ):
        assert ss_text.count(old_text) == 1, f'Unexpected DroidVMSourceStorage.cpp: {old_text!r}'
        ss_text = ss_text.replace(old_text, new_text)
    source_storage.write_text(ss_text)

    obj = tree / 'build/xnu/ios-obj/DEVELOPMENT_ARM64_BCM2837'
    record = lambda p: json.loads((obj / p).read_text().strip().rstrip(','))
    cpp, c = record('iokit/DEVELOPMENT/IOPlatformExpert.cpo.json'), record('osfmk/DEVELOPMENT/startup.o.json')
    includes = [
        '-I', str(storage_inc),
        '-I', str(unixnu_repo / 'kits/VerifiedRoot/include'),
        '-I', str(unixnu_repo / 'drivers/VirtioMmioBlock'),
        '-I', str(tree / '.cache/xnu-work/osfmk'),
    ]
    flags = ['-DNATIVE_VERIFIED_BLOCK=1', '-DNATIVE_VERIFIED_BLOCK_MULTI_POLICY=1', '-DNATIVE_VERIFIED_POLICY_HANDOFF=1']
    late = {'IOBlockStorageDevice.cpp', 'NativeVirtioBlock.cpp', 'GunyahDataBlock.cpp'}
    sources = [
        base,
        virtio,
        gunyah_data,
        source_storage,
        package / 'DroidVMSourceRootPolicies.cpp',
        unixnu_repo / 'kits/VerifiedRoot/src/verified_root.c',
        unixnu_repo / 'kits/VerifiedRoot/adapters/xnu_crypto.c',
        anchor,
    ]
    objects = []
    objcopy = shutil.which('llvm-objcopy') or '/usr/local/bin/llvm-objcopy'
    for source in sources:
        output = out / (source.stem + '.o')
        command = compile_helper.compile_command(c if source.suffix == '.c' else cpp, source, output, includes, flags)
        # Stock Clang 23 extra diagnostics on Apple/DroidVM C++ stay warnings (matches OneiOS clang-wrapper)
        command.append('-Wno-error')
        r = subprocess.run(command, cwd=(c if source.suffix == '.c' else cpp)['directory'],
                           text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if r.returncode:
            raise SystemExit(f'Failed compiling {source.name}:\n{r.stdout[-4000:]}')
        target.check_object(output.read_bytes(), source.name)
        if source.name in late:
            moved = output.with_suffix('.late.o')
            subprocess.run([objcopy, '--remove-section=__DATA,__mod_init_func',
                            f'--globalize-symbol=__GLOBAL__sub_I_{source.name}', str(output), str(moved)], check=True)
            output = moved
        objects.append(output)

    archive = out / 'libDroidVMSourceStorage.a'
    archive.unlink(missing_ok=True)
    libtool = str(oneios / 'out/toolchain/cctools/bin/libtool')
    subprocess.run([libtool, '-static', '-o', str(archive), *[str(o) for o in objects]], check=True)
    print(f'==> Built {archive} ({archive.stat().st_size} bytes, {len(objects)} objects)')

if __name__ == '__main__':
    main()
