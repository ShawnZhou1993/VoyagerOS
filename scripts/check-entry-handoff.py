#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""The two gates the first KV run on a device failed, checked on the entry itself.

Both refusals happened after the jump, in the new kernel, and neither is
something the entry build could see: the entry was green and the device still
stopped. What they have in common is that the bytes they judge are inside the
helper the entry carries, so the check has to open the entry and read them back
rather than trust a receipt.

  a) boot/handoff-init/pw3-handoff-init.c refuses every kernel whose
     uname().release is not KERNEL_RELEASE, and the default written in that
     source is the Paperwhite 3 Android release. The device said:

         [0.460578] pw3-handoff: BEGIN release=3.0.35-lab126-voyage-android81
                   uptime=0.45 mounts=111
         [0.460623] pw3-handoff: RESULT skipped: unexpected kernel or mounts

     The restore program is the initramfs member named pw3-testfile-init -- the
     storage entry keeps the name pw3-testfile-init.real, and build_entry.py
     renames it to that before packing -- so what is read here is that one
     member and nothing else.

  b) device/amazon/pw3/preinit/StorageFormat.h judges the data image with
     pw3_ext4_in_use() before the device maps anything. The device said:

         [0.834437] pw3-preinit: test data image format, size, state or UUID
                   rejected

     because the template carried RO_COMPAT_METADATA_CSUM (0x400), which Linux
     3.0.35's fs/ext4/ext4.h does not define. The template is the
     pw3_data_template blob inside the same helper, zstd-compressed.

Nothing here touches a device and no device path is named.
"""
import argparse
import base64
import gzip
import json
import os
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

MARKER = '\n__PW3_FIRST_KERNEL_HELPER_BASE64__\n'

# The release this port's Android kernel carries, and the one the restore
# program's own source defaults to. The first must be in the program and the
# second must not be there at all.
KV_HANDOFF_RELEASE = b'3.0.35-lab126-voyage-android81'
PW3_HANDOFF_RELEASE = b'3.0.35-lab126-pw3-android81'
# boot/build_entry.py: the storage entry is renamed to .real and the restore
# program takes the plain name.
HANDOFF_MEMBER = 'pw3-testfile-init'
STORAGE_MEMBER = 'pw3-testfile-init.real'
INITRAMFS_BLOB = 'public_initramfs_payload'
DATA_TEMPLATE_BLOB = 'pw3_data_template'

# StorageFormat.h, pw3_ext4_geometry() and pw3_ext4_in_use().
EXT4_MAGIC = 0xef53
INCOMPAT_ALLOWED = 0x2d6
RO_COMPAT_ALLOWED = 0x7f
RO_COMPAT_METADATA_CSUM = 0x400
INCOMPAT_64BIT = 0x80
SUPERBLOCK_OFFSET = 1024
SUPERBLOCK_BYTES = 1024
HEAD_BYTES = SUPERBLOCK_OFFSET + SUPERBLOCK_BYTES


class Invalid(Exception):
    """The entry is not shaped the way this check can read it."""


def helper_from_entry(text):
    if text.count(MARKER) != 1:
        raise Invalid('the entry does not carry exactly one helper payload marker')
    _head, encoded = text.split(MARKER, 1)
    helper = base64.b64decode(''.join(encoded.split()))
    if base64.b64encode(helper).decode() != ''.join(encoded.split()):
        raise Invalid('the helper payload is not valid base64')
    return helper


def elf_symbols(elf):
    """name -> (value, size) for every symbol in a 32-bit little-endian ELF."""
    if elf[:4] != b'\x7fELF' or elf[4] != 1 or elf[5] != 1:
        raise Invalid('the helper is not a little-endian ELF32 file')
    if struct.unpack_from('<H', elf, 18)[0] != 40:
        raise Invalid('the helper is not an ARM executable')
    shoff = struct.unpack_from('<I', elf, 32)[0]
    shentsize, shnum, shstrndx = struct.unpack_from('<HHH', elf, 46)
    if shentsize != 40 or not 0 < shnum < 4096 or shoff + shnum * shentsize > len(elf):
        raise Invalid('the helper has an invalid section table')
    table = [struct.unpack_from('<10I', elf, shoff + i * shentsize) for i in range(shnum)]
    if shstrndx >= shnum:
        raise Invalid('the helper has no section name table')
    names = table[shstrndx]
    strings = elf[names[4]:names[4] + names[5]]

    def name_at(table, offset):
        if offset >= len(table):
            raise Invalid('a name offset is outside its string table')
        end = table.find(b'\0', offset)
        if end < offset:
            raise Invalid('unterminated name in the helper')
        return table[offset:end].decode('ascii', 'replace')

    sections = {name_at(strings, h[0]): h for h in table if h[0] < len(strings)}
    if '.symtab' not in sections or '.strtab' not in sections:
        raise Invalid('the helper carries no symbol table; build_launcher.py keeps one')
    symtab, strtab = sections['.symtab'], sections['.strtab']
    if symtab[9] != 16 or symtab[5] % 16:
        raise Invalid('the helper symbol table is not 16-byte entries')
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
        raise Invalid('the helper has an invalid program header table')
    for i in range(phnum):
        ptype, offset, seg_vaddr, _paddr, filesz = struct.unpack_from('<5I', elf, phoff + i * 32)
        if ptype != 1:
            continue
        if seg_vaddr <= vaddr and vaddr + size <= seg_vaddr + filesz:
            return offset + (vaddr - seg_vaddr)
    raise Invalid('the payload symbol is not inside a loadable segment')


def blob(helper, syms, name):
    if name not in syms:
        raise Invalid('the helper carries no %s blob' % name)
    value, size = syms[name]
    offset = file_offset(helper, value, size)
    data = helper[offset:offset + size]
    if len(data) != size:
        raise Invalid('the %s blob is truncated' % name)
    return data


def cpio_members(packed):
    """name -> (mode, data) of a newc cpio archive, gzip or not.

    tools/preinit-pack/pack.py writes '070701' members padded to four bytes and
    ends with TRAILER!!!; this reads exactly that and nothing else, so an
    archive in another format is an error rather than a partial answer.
    """
    if packed[:2] == b'\x1f\x8b':
        packed = gzip.decompress(packed)
    out = {}
    at = 0
    trailer = False
    while at + 110 <= len(packed):
        if packed[at:at + 6] != b'070701':
            raise Invalid('the initramfs is not a newc cpio archive')
        try:
            vals = [int(packed[at + 6 + i * 8:at + 14 + i * 8], 16) for i in range(13)]
        except ValueError as error:
            raise Invalid('invalid cpio header') from error
        _ino, mode, _uid, _gid, _nlink, _mtime, size, _devmaj, _devmin, \
            _rmaj, _rmin, namesz, _check = vals
        if not 0 < namesz <= 4096 or at + 110 + namesz > len(packed):
            raise Invalid('invalid cpio name length')
        raw = packed[at + 110:at + 110 + namesz]
        if raw[-1:] != b'\0' or b'\0' in raw[:-1]:
            raise Invalid('invalid cpio filename')
        try:
            name = raw[:-1].decode('utf-8')
        except UnicodeDecodeError as error:
            raise Invalid('non-UTF8 cpio name') from error
        at = (at + 110 + namesz + 3) & ~3
        if at + size > len(packed):
            raise Invalid('truncated cpio member')
        body = packed[at:at + size]
        at = (at + size + 3) & ~3
        if name == 'TRAILER!!!':
            trailer = True
            break
        if name.startswith('./'):
            name = name[2:]
        out[name] = (mode, body)
    if not trailer:
        raise Invalid('the initramfs has no cpio trailer')
    return out


def inflate_zstd(packed):
    """(the first HEAD_BYTES bytes, the whole length) of a zstd blob.

    The length matters: pw3_ext4_geometry() compares s_blocks_count times the
    block size against the size of the file the device opens, so a template
    whose superblock describes a different image than the one packed around it
    has to be refused here rather than on the device.
    """
    handle, path = tempfile.mkstemp(prefix='kv-data-template-', suffix='.zst')
    try:
        with os.fdopen(handle, 'wb') as f:
            f.write(packed)
        try:
            proc = subprocess.Popen(['zstd', '-d', '-q', '-c', path], stdout=subprocess.PIPE)
        except OSError as error:
            # A missing zstd is this step's problem to name: the workflow installs
            # it, and a traceback out of subprocess says neither that nor which
            # blob could not be read.
            raise Invalid('zstd is not available on this host: %s' % error)
        head = b''
        total = 0
        try:
            for block in iter(lambda: proc.stdout.read(1 << 20), b''):
                if len(head) < HEAD_BYTES:
                    head += block[:HEAD_BYTES - len(head)]
                total += len(block)
        finally:
            proc.stdout.close()
            status = proc.wait()
        if status != 0:
            raise Invalid('the data template does not decompress')
    finally:
        os.unlink(path)
    if len(head) < HEAD_BYTES:
        raise Invalid('the data template is shorter than its own superblock')
    return head, total


def check_handoff_program(helper, syms):
    """The restore program, and the release it will accept."""
    problems = []
    result = {'member': HANDOFF_MEMBER, 'present': False}
    try:
        members = cpio_members(blob(helper, syms, INITRAMFS_BLOB))
    except Invalid as error:
        problems.append('the public initramfs cannot be read: %s' % error)
        return result, problems
    result['initramfs_members'] = len(members)
    entry = members.get(HANDOFF_MEMBER)
    if entry is None:
        problems.append('the initramfs carries no %s; the restore program is missing'
                        % HANDOFF_MEMBER)
        return result, problems
    mode, body = entry
    result['present'] = True
    result['bytes'] = len(body)
    result['is_regular_file'] = (mode & 0o170000) == 0o100000
    result['kv_release_hits'] = body.count(KV_HANDOFF_RELEASE)
    result['pw3_release_hits'] = body.count(PW3_HANDOFF_RELEASE)
    if not result['is_regular_file']:
        problems.append('%s is not a regular file in the initramfs' % HANDOFF_MEMBER)
    if result['kv_release_hits'] == 0:
        problems.append('%s does not carry %s; it would refuse the kernel this '
                        'entry jumps into and skip its whole handoff'
                        % (HANDOFF_MEMBER, KV_HANDOFF_RELEASE.decode()))
    if result['pw3_release_hits']:
        problems.append('%s still carries %s (%d time(s)); it was built from the '
                        'Paperwhite 3 default'
                        % (HANDOFF_MEMBER, PW3_HANDOFF_RELEASE.decode(),
                           result['pw3_release_hits']))
    storage = members.get(STORAGE_MEMBER)
    result['storage_entry_present'] = storage is not None
    return result, problems


def check_data_template(helper, syms):
    """The data template's superblock, against pw3_ext4_in_use()."""
    problems = []
    result = {'blob': DATA_TEMPLATE_BLOB, 'present': False}
    try:
        packed = blob(helper, syms, DATA_TEMPLATE_BLOB)
    except Invalid as error:
        problems.append('the data template cannot be read: %s' % error)
        return result, problems
    result['present'] = True
    result['packed_bytes'] = len(packed)
    try:
        head, total = inflate_zstd(packed)
    except Invalid as error:
        problems.append('the data template cannot be decompressed: %s' % error)
        return result, problems
    result['unpacked_bytes'] = total
    s = head[SUPERBLOCK_OFFSET:SUPERBLOCK_OFFSET + SUPERBLOCK_BYTES]
    magic = struct.unpack_from('<H', s, 0x38)[0]
    log = struct.unpack_from('<I', s, 0x18)[0]
    state = struct.unpack_from('<H', s, 0x3a)[0]
    incompat = struct.unpack_from('<I', s, 0x60)[0]
    ro_compat = struct.unpack_from('<I', s, 0x64)[0]
    blocks = struct.unpack_from('<I', s, 4)[0]
    if incompat & INCOMPAT_64BIT:
        blocks |= struct.unpack_from('<I', s, 0x150)[0] << 32
    block_size = 1024 << log
    result.update({
        's_magic': '0x%04x' % magic,
        's_log_block_size': log,
        'block_size': block_size,
        's_blocks_count': blocks,
        's_state': state,
        's_feature_incompat': '0x%08x' % incompat,
        's_feature_ro_compat': '0x%08x' % ro_compat,
        'incompat_allowed': '0x%03x' % INCOMPAT_ALLOWED,
        'ro_compat_allowed': '0x%02x' % RO_COMPAT_ALLOWED,
    })
    if magic != EXT4_MAGIC:
        problems.append('the data template superblock magic is 0x%04x, not 0x%04x'
                        % (magic, EXT4_MAGIC))
    if log > 2:
        problems.append('the data template asks for a %d byte block; pw3_ext4_geometry '
                        'accepts s_log_block_size 0 to 2' % block_size)
    if incompat & ~INCOMPAT_ALLOWED:
        problems.append('the data template s_feature_incompat is 0x%08x; bits outside '
                        '0x%03x are not in the set Linux 3.0.35 defines'
                        % (incompat, INCOMPAT_ALLOWED))
    if ro_compat & ~RO_COMPAT_ALLOWED:
        problems.append('the data template s_feature_ro_compat is 0x%08x; bits outside '
                        '0x%02x are not in the set Linux 3.0.35 defines'
                        % (ro_compat, RO_COMPAT_ALLOWED))
    if ro_compat & RO_COMPAT_METADATA_CSUM:
        problems.append('the data template s_feature_ro_compat carries METADATA_CSUM '
                        '(0x400), which Linux 3.0.35 does not define; pw3-preinit '
                        'stops the boot on it')
    if state & ~1:
        problems.append('the data template s_state is %d; pw3_ext4_in_use accepts only '
                        'a clean filesystem or one left mounted by a power cut' % state)
    if not blocks or blocks * block_size != total:
        problems.append('the data template superblock describes %d bytes (%d blocks of '
                        '%d) and the template unpacks to %d'
                        % (blocks * block_size, blocks, block_size, total))
    return result, problems


def check(entry):
    """Every gate, on the bytes of one entry. Returns a report dict."""
    path = Path(entry)
    problems = []
    report = {'schema': 'kv-readom-phase2-entry-handoff-check-v1',
              'entry': {'name': path.name}}
    try:
        data = path.read_bytes()
    except OSError as error:
        return dict(report, problems=['the entry cannot be read: %s' % error], ok=False)
    report['entry']['bytes'] = len(data)
    text = data.decode('utf-8', 'replace')
    try:
        helper = helper_from_entry(text)
    except Invalid as error:
        return dict(report, problems=['the helper cannot be taken out of the entry: %s' % error],
                    ok=False)
    report['helper'] = {'bytes': len(helper)}
    try:
        syms = elf_symbols(helper)
    except Invalid as error:
        return dict(report, problems=['the helper cannot be read: %s' % error], ok=False)
    try:
        handoff, handoff_problems = check_handoff_program(helper, syms)
        template, template_problems = check_data_template(helper, syms)
    except Exception as error:                       # noqa: BLE001 - fail closed
        # A gate that raises is a gate that has not run. Saying so as a problem
        # keeps the build from carrying an entry nobody looked at, and keeps a
        # traceback from standing in for the two answers this step exists to give.
        report['handoff_program'] = None
        report['data_template'] = None
        report['problems'] = ['the handoff check could not be completed: %s: %s'
                              % (type(error).__name__, error)]
        report['ok'] = False
        return report
    problems += handoff_problems + template_problems
    report['handoff_program'] = handoff
    report['data_template'] = template
    report['problems'] = problems
    report['ok'] = not problems
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--entry', type=Path, required=True,
                        help='the produced entry (Readom.sh)')
    parser.add_argument('--output', type=Path,
                        help='where to write the report; stdout when absent')
    args = parser.parse_args()
    report = check(args.entry)
    text = json.dumps(report, indent=2) + '\n'
    if args.output is not None:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(text)
    else:
        sys.stdout.write(text)
    if not report['ok']:
        for line in report['problems']:
            sys.stderr.write('entry handoff check: ' + line + '\n')
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
