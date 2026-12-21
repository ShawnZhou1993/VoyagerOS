#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Recover the export ramdisk boot/build_entry.py needs, from the entry the
upstream project publishes.

The readom v0.1.0 release ships three things a port can build from: the system
image, the sources, and Readom.sh -- the entry itself. It does not ship a
ramdisk, and boot/build_entry.py cannot run without one: it reads
<export>/ramdisk.img to get AOSP's init, the SELinux policy, the storage entry
and the mount tables, and then builds this port's public initramfs out of them
with this port's EPDC module and this port's restore program.

What Readom.sh carries is the finished public initramfs, base64-encoded inside
the static ARM helper it embeds (boot/build_launcher.py writes it as the
public_initramfs_payload blob). build_entry.py's transformation is reversible,
and this script reverses it:

  dropped   pw3-testfile-init      the restore program, rebuilt by build_entry.py
           pw3-handoff/           the directory build_entry.py adds
           pw3-handoff/mxc_epdc_fb.ko
                                  the EPDC module, taken from this port's kernel
           dev/kmsg, dev/console  the log nodes build_entry.py adds
  renamed   pw3-testfile-init.real -> pw3-testfile-init
                                  the storage entry, which build_entry.py keeps
                                  under the .real name and runs from the restore
                                  program
  restored  fstab.pw3             build_entry.py overwrites its data with
                                  fstab.pw3-testfile's; the original is the one
                                  in device/amazon/pw3/rootdir/

The result is not trusted because the transformation is reversible: it is
checked with the upstream project's own tools/preinit-pack/pack.py
verify_ramdisk(), which is the contract an AOSP-built ramdisk has to satisfy --
AOSP init as a static ARM executable, the SELinux policy magic, ro.secure and
ro.adb.secure, the storage gate in init.pw3-main.rc, the reviewed mount tables,
and exactly one reviewed storage-entry contract string.

The storage entry is replaced rather than kept. Upstream's pw3-testfile-init
refuses any kernel_release that does not carry the PW3 suffix
(device/amazon/pw3/preinit/PreInit.c:254), and this port's kernel is
3.0.35-lab126-voyage-android81, so the published one would stop the entry at
the first configuration line. scripts/build-preinit.sh compiles that program
from this tree with the corrected suffix check; --storage-entry takes it.

Nothing here touches a device, and no device path is named.
"""
import argparse
import base64
import gzip
import hashlib
import importlib.util
import json
import struct
import sys
from pathlib import Path

MARKER = '\n__PW3_FIRST_KERNEL_HELPER_BASE64__\n'
# The five other blobs build_launcher.py links into the same section. Their
# presence is what says this ELF is a launcher helper and not something else
# that happens to carry a symbol of the right name.
SIBLING_BLOBS = ('module_payload', 'kernel_payload', 'pw3_data_template',
                 'pw3_ca_bundle', 'pw3_screens')
DROPPED = ('pw3-testfile-init', 'pw3-handoff', 'pw3-handoff/mxc_epdc_fb.ko',
           'dev/kmsg', 'dev/console')


def sha(data):
    return hashlib.sha256(data).hexdigest()


def load_pack(port):
    path = Path(port) / 'tools/preinit-pack/pack.py'
    if not path.is_file():
        sys.exit('no preinit-pack library at ' + str(path))
    spec = importlib.util.spec_from_file_location('pack', path)
    module = importlib.util.module_from_spec(spec)
    sys.modules['pack'] = module
    spec.loader.exec_module(module)
    return module


def helper_from_entry(text):
    if text.count(MARKER) != 1:
        sys.exit('the entry does not carry exactly one helper payload marker')
    head, encoded = text.split(MARKER, 1)
    helper = base64.b64decode(''.join(encoded.split()))
    if base64.b64encode(helper).decode() != ''.join(encoded.split()):
        sys.exit('the helper payload is not valid base64')
    if '@BASE64@' in head or '@HELPER_HASH@' in head:
        sys.exit('the entry still carries an unsubstituted launcher placeholder')
    return helper


def symbols(elf):
    """name -> (value, size) for every symbol in the table."""
    if elf[:4] != b'\x7fELF' or elf[4] != 1 or elf[5] != 1:
        sys.exit('the helper is not a little-endian ELF32 file')
    if struct.unpack_from('<H', elf, 18)[0] != 40:
        sys.exit('the helper is not an ARM executable')
    shoff = struct.unpack_from('<I', elf, 32)[0]
    shentsize, shnum, shstrndx = struct.unpack_from('<HHH', elf, 46)
    if shentsize != 40 or not 0 < shnum < 4096 or shoff + shnum * shentsize > len(elf):
        sys.exit('the helper has an invalid section table')
    table = [struct.unpack_from('<10I', elf, shoff + i * shentsize) for i in range(shnum)]
    if shstrndx >= shnum:
        sys.exit('the helper has no section name table')
    names = table[shstrndx]
    strings = elf[names[4]:names[4] + names[5]]

    def name_at(table, offset):
        if offset >= len(table):
            sys.exit('a name offset is outside its string table')
        end = table.find(b'\0', offset)
        if end < offset:
            sys.exit('unterminated name in the helper')
        return table[offset:end].decode('ascii', 'replace')

    sections = {name_at(strings, h[0]): h for h in table if h[0] < len(strings)}
    if '.symtab' not in sections or '.strtab' not in sections:
        sys.exit('the helper carries no symbol table; build_launcher.py keeps one')
    symtab, strtab = sections['.symtab'], sections['.strtab']
    if symtab[9] != 16 or symtab[5] % 16:
        sys.exit('the helper symbol table is not 16-byte entries')
    symbol_names = elf[strtab[4]:strtab[4] + strtab[5]]
    out = {}
    for i in range(symtab[5] // 16):
        st_name, st_value, st_size = struct.unpack_from('<III', elf, symtab[4] + i * 16)
        out[name_at(symbol_names, st_name)] = (st_value, st_size)
    return out


def file_offset(elf, vaddr, size):
    """Where a virtual address lives in the file, through the load segments."""
    phoff = struct.unpack_from('<I', elf, 28)[0]
    phentsize, phnum = struct.unpack_from('<HH', elf, 42)
    if phentsize != 32 or not 0 < phnum < 128:
        sys.exit('the helper has an invalid program header table')
    for i in range(phnum):
        ptype, offset, seg_vaddr, _paddr, filesz = struct.unpack_from('<5I', elf, phoff + i * 32)
        if ptype != 1:
            continue
        if seg_vaddr <= vaddr and vaddr + size <= seg_vaddr + filesz:
            return offset + (vaddr - seg_vaddr)
    sys.exit('the payload symbol is not inside a loadable segment')


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--entry', type=Path, required=True,
                    help='the published entry (Readom.sh)')
    ap.add_argument('--entry-sha256', required=True,
                    help='its SHA-256, as the release SHA256SUMS gives it')
    ap.add_argument('--port', type=Path, required=True,
                    help='the readom tree, for tools/preinit-pack/pack.py')
    ap.add_argument('--storage-entry', type=Path, required=True,
                    help='this port\'s pw3-testfile-init, from scripts/build-preinit.sh')
    ap.add_argument('--fstab', type=Path, required=True,
                    help='device/amazon/pw3/rootdir/fstab.pw3 of the same tree')
    ap.add_argument('--output', type=Path, required=True,
                    help='where to write ramdisk.img; must not exist')
    ap.add_argument('--receipt', type=Path, required=True)
    a = ap.parse_args()

    entry_bytes = a.entry.read_bytes()
    if sha(entry_bytes) != a.entry_sha256:
        sys.exit('%s is not the published entry: %s' % (a.entry.name, sha(entry_bytes)))
    storage = a.storage_entry.read_bytes()
    fstab = a.fstab.read_bytes()

    pack = load_pack(a.port)
    helper = helper_from_entry(entry_bytes.decode('utf-8', 'replace'))
    syms = symbols(helper)
    for name in ('public_initramfs_payload',) + SIBLING_BLOBS:
        if name not in syms:
            sys.exit('the helper carries no %s blob; this is not a launcher helper' % name)
    value, size = syms['public_initramfs_payload']
    offset = file_offset(helper, value, size)
    blob = helper[offset:offset + size]
    if len(blob) != size:
        sys.exit('the public initramfs blob is truncated')

    published = pack.read_ramdisk_bytes(blob)
    by_name = {e.name: e for e in published}
    for name in DROPPED:
        if name not in by_name:
            sys.exit('the published initramfs has no %s; the entry is not the one this '
                     'reconstruction was written for' % name)
    if 'pw3-testfile-init.real' not in by_name:
        sys.exit('the published initramfs has no pw3-testfile-init.real')
    if by_name['fstab.pw3'].data != by_name['fstab.pw3-testfile'].data:
        sys.exit('fstab.pw3 was not overwritten by build_entry.py; refusing to guess')
    real = by_name['pw3-testfile-init.real']

    entries = []
    for e in published:
        if e.name in DROPPED:
            continue
        if e.name == 'pw3-testfile-init.real':
            entries.append(pack.Entry('pw3-testfile-init', real.mode, real.uid, real.gid, storage))
            continue
        if e.name == 'fstab.pw3':
            entries.append(pack.Entry(e.name, e.mode, e.uid, e.gid, fstab))
            continue
        entries.append(e)

    names = [e.name for e in entries]
    if len(names) != len(set(names)):
        sys.exit('the reconstruction produced a duplicate member')
    # The upstream contract for a built ramdisk. This is the gate: a
    # reconstruction that does not pass it is not written.
    files = pack.verify_ramdisk(entries)
    init_sha = sha(files['init'].data)

    packed = pack.cpio_bytes(entries)
    archive = gzip.compress(packed, mtime=0)
    a.output.parent.mkdir(parents=True, exist_ok=True)
    a.output.write_bytes(archive)
    # Read the file back rather than trust what went in: build_entry.py reads
    # this file, so what has to be true is the bytes on disk.
    reread = pack.read_ramdisk(a.output)
    if sorted(e.name for e in reread) != sorted(names):
        sys.exit('the written ramdisk does not read back with the same members')
    pack.verify_ramdisk(reread)

    receipt = {
        'schema': 'kv-readom-phase2-upstream-ramdisk-v1',
        'source_entry': {'name': a.entry.name, 'bytes': len(entry_bytes),
                         'sha256': sha(entry_bytes)},
        'helper': {'bytes': len(helper), 'sha256': sha(helper)},
        'published_public_initramfs': {'bytes': len(blob), 'sha256': sha(blob),
                                       'members': len(published)},
        'reversed_transformation': {
            'dropped': list(DROPPED),
            'renamed': {'pw3-testfile-init.real': 'pw3-testfile-init'},
            'restored': {'fstab.pw3': 'device/amazon/pw3/rootdir/fstab.pw3'},
        },
        'storage_entry': {
            'source': 'scripts/build-preinit.sh, with the corrected C-01 release check',
            'bytes': len(storage), 'sha256': sha(storage),
            'upstream_bytes': len(real.data), 'upstream_sha256': sha(real.data),
            'why_replaced': 'the published one requires the PW3 kernel_release suffix '
                            '(PreInit.c:254) and this port\'s kernel does not carry it',
        },
        'members': len(entries),
        'init_sha256': init_sha,
        'pack_verify_ramdisk': 'passed, on the reconstruction and on the written file',
        'output': {'name': a.output.name, 'bytes': len(archive), 'sha256': sha(archive)},
        'contains_device_data': False,
        'device_flashing_performed': False,
    }
    a.receipt.parent.mkdir(parents=True, exist_ok=True)
    a.receipt.write_text(json.dumps(receipt, indent=2) + '\n')
    print(json.dumps({k: receipt[k] for k in ('members', 'init_sha256', 'output')}, indent=2))


if __name__ == '__main__':
    main()
