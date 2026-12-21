#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""The KV offline release payload: the two packed images and the manifest.

This is installer/build_payload.py with the two AOSP host tools replaced. That
script needs make_ext4fs and the build's compiled file_contexts.bin out of
/home/builder/android-src/out, neither of which exists on a runner that only
has the published payload. Everything the readom entry checks is still checked
here, and the manifest keeps schema 4 so build_launcher.py reads it unchanged.

What is carried over from build_payload.py, unchanged:

  * both images are zstd at level 19 with the default 8 MiB window, which is
    the most pw3-unpack accepts;
  * the data image is BOARD_USERDATAIMAGE_PARTITION_SIZE bytes of filesystem
    in a file of the same size, holding nothing but lost+found
    (inodes - free_inodes == 11, because 1..10 are ext4's own and 11 is
    lost+found);
  * the manifest records the packed and unpacked size and SHA-256 of each
    file, the build time the installer refuses a clock before, the data
    format, and the system's boot image, which says whether Android will
    compile the installed applications again.

What is different, and why:

  * the empty data image is made with mkfs.ext4 instead of make_ext4fs. The
    assertions above are the ones that matter and they hold for both;
  * its feature set is named positively and the features pw3-preinit would
    refuse are taken away again with ^feature, because the host's own
    /etc/mke2fs.conf turns metadata_csum back on. The superblock is then read
    back and checked against every condition of pw3_ext4_in_use()
    (device/amazon/pw3/preinit/StorageFormat.h); see PREINIT_* below;
  * its SELinux labels are written from the canonical AOSP /data context
    (u:object_r:system_data_file:s0) instead of from the build's
    file_contexts.bin. That file lives in the ramdisk and is not part of the
    published system payload, so it cannot be read here. Android's own
    restorecon on /data covers anything that disagrees.

Usage: make-kv-payload.py --system-image RAW --version VERSION --data-format N
                          --output DIR [--system-package PACKED]
                          [--built-utc YYYY-MM-DDTHH:MM:SSZ]
"""
import argparse
import datetime
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent
PORT = Path(os.environ.get('PORT') or (REPO / 'upstream_readom'))
BOARD_CONFIG = PORT / 'device/amazon/pw3/BoardConfig.mk'
WINDOW = 8 << 20
EMPTY_INODES = 11
# The AOSP /data context from file_contexts: `/data(/.*)?  u:object_r:system_data_file:s0`.
DATA_CONTEXT = b'u:object_r:system_data_file:s0\0'
# device/amazon/pw3/preinit/StorageFormat.h. Before the device maps anything it
# judges the data image with pw3_ext4_in_use(), and that is a comparison against
# what Linux 3.0.35's fs/ext4/ext4.h knows:
#
#   s_magic == 0xef53, s_log_block_size <= 2,
#   s_feature_incompat  & ~0x2d6 == 0,
#   s_feature_ro_compat & ~0x7f  == 0,
#   s_blocks_count * block_size == the file's size,
#   s_state with no bit outside 0x1 set (clean, or left mounted by a power cut).
#
# 0x2d6 is FILETYPE|RECOVER|META_BG|EXTENTS|64BIT|FLEX_BG and 0x7f is
# SPARSE_SUPER|LARGE_FILE|BTREE_DIR|HUGE_FILE|GDT_CSUM|DIR_NLINK|EXTRA_ISIZE.
# 0x400, RO_COMPAT_METADATA_CSUM, is in neither: 3.0.35's ext4.h stops at 0x0040
# and does not define it. An image carrying it is refused on the device with
#
#   pw3-preinit: test data image format, size, state or UUID rejected
#   pw3-preinit: STOPPED in the new kernel; the device restarts itself back to
#   the stock system.
#
# which is what the first KV run on a device did.
PREINIT_INCOMPAT_ALLOWED = 0x2d6
PREINIT_RO_COMPAT_ALLOWED = 0x7f
PREINIT_RO_COMPAT_METADATA_CSUM = 0x400
# Ubuntu 22.04's /etc/mke2fs.conf turns metadata_csum on for ext4 by default and
# newer e2fsprogs adds orphan_file; metadata_csum_seed sets an INCOMPAT bit
# (CSUM_SEED, 0x2000) that is outside 0x2d6. Leaving a feature out of -O is not
# enough, because the default comes back: it has to be taken away with ^feature.
# An e2fsprogs that does not know a feature cannot turn it on either, and
# rejects ^feature outright, so each negation is probed before it is used and
# the superblock assertion below is what proves the result.
PREINIT_FORBIDDEN_FEATURES = ('metadata_csum', 'metadata_csum_seed', 'orphan_file')
# What the image does carry. All four are inside the two masks above.
DATA_FEATURES = ('extent', 'huge_file', 'dir_nlink', 'extra_isize')
# Run under sudo, because writing a security.* xattr needs CAP_SYS_ADMIN and the
# mounted filesystem's root directory is uid 0. The value travels as hex so the
# trailing NUL survives the command line.
SETXATTR = 'import os, sys; os.setxattr(sys.argv[1], "security.selinux", bytes.fromhex(sys.argv[2]))'
GETXATTR = 'import os, sys; sys.stdout.write(os.getxattr(sys.argv[1], "security.selinux").hex())'


def sha_file(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for block in iter(lambda: f.read(8 << 20), b''):
            h.update(block)
    return h.hexdigest()


def sha_decompressed(path):
    """The SHA-256 of what a zstd file unpacks to, read as a stream."""
    h = hashlib.sha256()
    total = 0
    proc = subprocess.Popen(['zstd', '-d', '-q', '-c', str(path)], stdout=subprocess.PIPE)
    try:
        for block in iter(lambda: proc.stdout.read(8 << 20), b''):
            h.update(block)
            total += len(block)
    finally:
        proc.stdout.close()
        if proc.wait() != 0:
            sys.exit('%s does not decompress' % path.name)
    return total, h.hexdigest()


def sudo():
    return [] if os.geteuid() == 0 else ['sudo']


ZSTD_MAGIC = 0xFD2FB528
ZSTD_SKIPPABLE = 0x184D2A50          # 0x184D2A50 .. 0x184D2A5F


def frame_windows(path):
    """Every window size the zstd frames in `path` ask for, in file order.

    This walks the frames the way a decoder would, so the answer does not
    depend on any tool's output format. A frame that cannot be parsed is an
    error rather than a silently skipped frame: a payload this cannot read is
    a payload whose window it cannot vouch for.
    """
    # Every message names the file, and callers pass a Path today; taking the
    # name through os.path.basename means a plain string works too instead of
    # dying on .name while already reporting an error about the file.
    label = os.path.basename(str(path))
    windows = []
    with open(path, 'rb') as f:
        while True:
            head = f.read(4)
            if len(head) < 4:
                if head:
                    sys.exit('%s has trailing bytes after its last zstd frame' % label)
                break
            magic = struct.unpack('<I', head)[0]
            if ZSTD_SKIPPABLE <= magic <= ZSTD_SKIPPABLE + 0xF:
                f.seek(struct.unpack('<I', f.read(4))[0], 1)
                continue
            if magic != ZSTD_MAGIC:
                sys.exit('%s is not a zstd frame at this offset: magic %08x' % (label, magic))
            descriptor = f.read(1)[0]
            single_segment = bool(descriptor & 0x20)
            fcs_flag = descriptor >> 6
            dict_flag = descriptor & 0x03
            if not single_segment:
                window_descriptor = f.read(1)[0]
                exponent = window_descriptor >> 3
                mantissa = window_descriptor & 0x07
                base = 1 << (10 + exponent)
                windows.append(base + (base // 8) * mantissa)
            f.seek((0, 1, 2, 4)[dict_flag], 1)
            # A single-segment frame has no window descriptor: the content size
            # is what the window has to hold, so that is the value to compare.
            fcs_size = (0, 2, 4, 8)[fcs_flag]
            if fcs_flag == 0 and single_segment:
                fcs_size = 1
            if single_segment:
                raw = f.read(fcs_size)
                if len(raw) != fcs_size:
                    sys.exit('%s has a truncated frame content size' % label)
                value = 0
                for byte in raw:
                    value = (value << 8) | byte
                if fcs_size == 2:
                    value += 256
                windows.append(value)
            else:
                f.seek(fcs_size, 1)
            while True:                          # blocks, until the last one
                block_header = f.read(3)
                if len(block_header) != 3:
                    sys.exit('%s has a truncated block header' % label)
                word = int.from_bytes(block_header, 'little')
                last = word & 1
                block_type = (word >> 1) & 0x03
                block_size = word >> 3
                if block_type == 1:              # RLE: a single byte of content
                    f.seek(1, 1)
                elif block_type == 3:
                    sys.exit('%s has a reserved block type' % label)
                else:
                    f.seek(block_size, 1)
                if last:
                    break
            if descriptor & 0x04:                # content checksum
                f.seek(4, 1)
    return windows


def compress(raw, out):
    subprocess.run(['zstd', '-q', '-19', '-T0', '-o', str(out), str(raw)], check=True)
    check_window(out)


def check_window(packed):
    """Refuse a payload whose largest frame asks for more than the unpacker accepts.

    The window is read out of the frame headers rather than from `zstd -lv`.
    That listing prints one line per FILE, and inside FIO_analyzeFrames() it
    does `info->windowSize = header.windowSize;` once per frame with no
    comparison against the previous value, so a multi-frame file reports the
    LAST frame's window and nothing else. A payload whose first frame needed
    16 MiB and whose last needed 8 would pass a check that only read the last
    one. zstd -19 on a single input does not produce multi-frame output today,
    which is why this never fired, but the check exists precisely for the day
    it does.
    """
    windows = frame_windows(packed)
    if not windows:
        sys.exit('%s holds no zstd frame' % packed.name)
    window = max(windows)
    if window > WINDOW:
        sys.exit('%s needs a %d byte window; pw3-unpack accepts at most %d'
                 % (packed.name, window, WINDOW))


def data_bytes():
    found = re.search(r'^BOARD_USERDATAIMAGE_PARTITION_SIZE\s*:=\s*(\d+)\s*$',
                      BOARD_CONFIG.read_text(), re.M)
    if not found:
        sys.exit('no BOARD_USERDATAIMAGE_PARTITION_SIZE in ' + str(BOARD_CONFIG))
    return int(found.group(1))


def boot_files_in(root):
    """The boot image files a `debugfs -R 'rdump /framework/arm <root>'` left.

    Where rdump puts a directory is not a detail this function may assume: it
    writes the directory's CONTENTS under <destination>/<the source directory's
    own name>. e2fsprogs debugfs/dump.c, do_rdump():

        basename = strrchr(arg, '/');
        if (basename) basename++;
        else basename = arg;
        rdump_inode(ino, &inode, basename, dest_dir);

    and rdump_inode() then does sprintf(fullname, "%s/%s", dumproot, name) and
    mkdir()s it. So `rdump /framework/arm <root>` creates <root>/arm and puts
    boot* in there, which is exactly what upstream's own callers rely on:
    tools/export-aosp-images.py dumps into `unpacked` and globs
    `unpacked/'arm'`, and boot/build_entry.py dumps /vendor/lib/modules into
    `work` and globs `work/'modules'`.

    The search below is a walk rather than a fixed path so that the answer does
    not depend on which of those shapes a given debugfs produces; the one thing
    it refuses is boot files spread over more than one directory, because the
    hash below is defined over one directory's sorted listing.
    """
    files = sorted((p for p in root.rglob('boot*') if p.is_file()), key=lambda p: p.name)
    parents = {p.parent for p in files}
    if len(parents) > 1:
        sys.exit('the dumped /framework/arm holds boot files in more than one directory: %s'
                 % ', '.join(sorted(str(p) for p in parents)))
    return files


def boot_image_digest(files):
    """The value export-aosp-images.py writes: a hash over /framework/arm/boot*."""
    digest = hashlib.sha256()
    for path in files:
        digest.update(('%s %s\n' % (path.name, sha_file(path))).encode())
    return digest.hexdigest()


def boot_image_sha256(image):
    """The same value export-aosp-images.py writes: a hash over /framework/arm/boot*.

    The installer compares it with the one it recorded for the system now
    installed, and only a difference means Android will compile the
    applications in /data again. The names go into the hash with the contents,
    so one more file or one fewer counts as a change.
    """
    with tempfile.TemporaryDirectory(prefix='kv-boot-image-') as temp:
        # The destination is the temporary directory itself, never a directory
        # named after the one being dumped: see boot_files_in().
        dumped = subprocess.run(['debugfs', '-R', 'rdump /framework/arm ' + str(temp), str(image)],
                                capture_output=True, text=True)
        files = boot_files_in(Path(temp))
        if not files:
            # An image without the directory and an image whose directory holds
            # no boot file are different problems, and debugfs says which by
            # what it printed; the listing of /framework is here because that
            # is what tells them apart when it printed nothing.
            listing = subprocess.run(['debugfs', '-R', 'ls -p /framework', str(image)],
                                    capture_output=True, text=True)
            sys.exit('no boot image in the system image at /framework/arm\n'
                     '  debugfs rdump exited %d and said: %s\n'
                     '  /framework holds: %s'
                     % (dumped.returncode, dumped.stderr.strip() or '(nothing)',
                        listing.stdout.strip() or '(nothing)'))
        return len(files), boot_image_digest(files)


def negations():
    """The ^feature arguments this host's mkfs.ext4 understands.

    A dry run is what tells them apart: an e2fsprogs that knows a feature
    accepts ^feature and one that does not stops with a parse error. The
    baseline run is checked first so that a probe failing for some other reason
    -- a missing binary, a filesystem too small -- is not mistaken for "this
    e2fsprogs does not know the feature" and silently drops a negation.

    Returns a tuple, the same type as DATA_FEATURES, because the caller
    concatenates the two and a list there is a TypeError.
    """
    out = []
    with tempfile.TemporaryDirectory(prefix='kv-mkfs-probe-') as temp:
        probe = Path(temp) / 'probe.img'
        with open(probe, 'wb') as f:
            f.truncate(32 << 20)
        base = subprocess.run(['mkfs.ext4', '-q', '-F', '-n', str(probe)],
                              capture_output=True, text=True)
        if base.returncode != 0:
            sys.exit('mkfs.ext4 cannot even do a dry run here: %s'
                     % ((base.stderr or base.stdout).strip() or 'no output'))
        for feature in PREINIT_FORBIDDEN_FEATURES:
            tried = subprocess.run(['mkfs.ext4', '-q', '-F', '-n', '-O', '^' + feature, str(probe)],
                                   capture_output=True, text=True)
            if tried.returncode == 0:
                out.append('^' + feature)
            else:
                # An e2fsprogs that does not know the feature cannot turn it on
                # either, so leaving the negation out cannot let it through; the
                # superblock assertion is what proves that.
                print('  this mkfs.ext4 does not know %s (%s); it cannot enable it either'
                      % (feature, (tried.stderr or tried.stdout).strip() or 'no output'))
    return tuple(out)


def read_superblock(path):
    with open(path, 'rb') as f:
        f.seek(1024)
        superblock = f.read(1024)
    if len(superblock) != 1024:
        sys.exit('%s has no 1024-byte superblock at offset 1024' % path)
    return superblock


def assert_preinit_accepts(path, size):
    """Every check pw3-preinit's pw3_ext4_in_use() makes, and nothing weaker.

    StorageFormat.h reads the same 1024 bytes at offset 1024 and compares the
    same fields; this is that function written out here so the build refuses an
    image the device would refuse, instead of the device being the one to say so
    after the reader has already tapped the entry.
    """
    s = read_superblock(path)
    magic = struct.unpack_from('<H', s, 0x38)[0]
    log = struct.unpack_from('<I', s, 0x18)[0]
    state = struct.unpack_from('<H', s, 0x3a)[0]
    incompat = struct.unpack_from('<I', s, 0x60)[0]
    ro_compat = struct.unpack_from('<I', s, 0x64)[0]
    blocks = struct.unpack_from('<I', s, 4)[0]
    if incompat & 0x80:
        blocks |= struct.unpack_from('<I', s, 0x150)[0] << 32
    block_size = 1024 << log
    problems = []
    if magic != 0xef53:
        problems.append('s_magic is 0x%04x, not 0xef53' % magic)
    if log > 2:
        problems.append('s_log_block_size is %d; pw3_ext4_geometry accepts 0 to 2' % log)
    if incompat & ~PREINIT_INCOMPAT_ALLOWED:
        problems.append('s_feature_incompat is 0x%08x; bits outside 0x%03x are not in the set '
                        'Linux 3.0.35 defines' % (incompat, PREINIT_INCOMPAT_ALLOWED))
    if ro_compat & ~PREINIT_RO_COMPAT_ALLOWED:
        problems.append('s_feature_ro_compat is 0x%08x; bits outside 0x%02x are not in the set '
                        'Linux 3.0.35 defines' % (ro_compat, PREINIT_RO_COMPAT_ALLOWED))
    if ro_compat & PREINIT_RO_COMPAT_METADATA_CSUM:
        problems.append('s_feature_ro_compat carries METADATA_CSUM (0x400), which Linux 3.0.35 '
                        'does not define at all; the device stops the boot on it')
    if state != 1:
        problems.append('s_state is %d; an image this build made is clean (1)' % state)
    if not blocks or blocks * block_size != size:
        problems.append('s_blocks_count %d times a %d byte block is %d bytes, not %d'
                        % (blocks, block_size, blocks * block_size, size))
    if path.stat().st_size != size:
        problems.append('the file is %d bytes, not %d' % (path.stat().st_size, size))
    if problems:
        sys.exit('%s would be refused by pw3-preinit (StorageFormat.h, pw3_ext4_in_use):\n  %s'
                 % (path.name, '\n  '.join(problems)))
    return {'magic': '0x%04x' % magic, 'log_block_size': log, 'block_size': block_size,
            'blocks': blocks, 'state': state,
            'incompat_features': '0x%08x' % incompat,
            'ro_compat_features': '0x%08x' % ro_compat}


def empty_data_image(out, size):
    """An empty ext4 of exactly `size` bytes, labelled the way /data is."""
    with open(out, 'wb') as f:
        f.truncate(size)
    # The features are named positively and the ones pw3-preinit would refuse
    # are taken away again. Both halves are needed: the positives are what the
    # image is, and without the negations the host's own /etc/mke2fs.conf puts
    # metadata_csum back.
    features = ','.join(DATA_FEATURES + negations())
    subprocess.run(['mkfs.ext4', '-q', '-F', '-b', '4096', '-L', 'data',
                    '-O', features, str(out)], check=True)
    superblock = read_superblock(out)
    if superblock[56:58] != b'\x53\xef':
        sys.exit('%s is not an ext4 image' % out)
    inodes, blocks = struct.unpack_from('<II', superblock, 0)
    free_inodes, = struct.unpack_from('<I', superblock, 16)
    held = blocks * (1024 << struct.unpack_from('<I', superblock, 24)[0])
    if held != size or out.stat().st_size != size:
        sys.exit('the data image is %d bytes of filesystem in a %d byte file, not %d of each'
                 % (held, out.stat().st_size, size))
    if inodes - free_inodes != EMPTY_INODES:
        sys.exit('the data image is not empty: %d inodes are in use, and an empty one uses %d'
                 % (inodes - free_inodes, EMPTY_INODES))
    # Before the mount, so a refused feature set costs a second rather than the
    # whole loop mount; again at the end, because mounting and unmounting is
    # what could leave the state or the orphan list behind.
    assert_preinit_accepts(out, size)

    mount = Path(tempfile.mkdtemp(prefix='kv-data-label-'))
    try:
        subprocess.run(sudo() + ['mount', '-o', 'loop,rw', str(out), str(mount)], check=True)
        try:
            for name in ('', 'lost+found'):
                target = mount / name if name else mount
                # This cannot run as the calling user, however the mount was
                # made: security_inode_setxattr() refuses every security.*
                # xattr without CAP_SYS_ADMIN, and the root directory of the
                # filesystem just mounted is owned by uid 0 besides. A plain
                # os.setxattr() here is an EPERM that says nothing about the
                # label, so the write goes through root and the value is read
                # back from the mounted filesystem rather than assumed.
                subprocess.run(sudo() + [sys.executable, '-c', SETXATTR, str(target),
                                         DATA_CONTEXT.hex()], check=True)
                read_back = subprocess.run(sudo() + [sys.executable, '-c', GETXATTR, str(target)],
                                           check=True, capture_output=True, text=True).stdout.strip()
                if read_back != DATA_CONTEXT.hex():
                    sys.exit('the SELinux label written to %s did not read back: %s'
                             % (name or '/', read_back or '(nothing)'))
        finally:
            subprocess.run(sudo() + ['umount', str(mount)], check=True)
    finally:
        os.rmdir(mount)

    if not subprocess.run(['e2fsck', '-fn', str(out)], capture_output=True).returncode == 0:
        sys.exit('the data image does not pass e2fsck -fn')
    # The image the device is handed is this file, after the labels were written
    # through a loop mount. pw3-preinit reads the superblock of exactly this
    # one, so the last word belongs to the check it makes and not to the one
    # made before the mount.
    return dict(assert_preinit_accepts(out, size), mkfs_features=features)


def entry(packed, raw, raw_sha):
    return {'name': packed.name, 'bytes': packed.stat().st_size, 'sha256': sha_file(packed),
            'unpacked_bytes': raw.stat().st_size, 'unpacked_sha256': raw_sha, 'format': 'zstd'}


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--system-image', type=Path, required=True)
    ap.add_argument('--system-package', type=Path,
                    help='an already compressed system package to carry into the manifest instead '
                         'of compressing --system-image again; it is verified to unpack to exactly '
                         'that image, so the manifest and the uploaded file cannot drift apart')
    ap.add_argument('--version', required=True)
    ap.add_argument('--data-format', type=int, required=True)
    ap.add_argument('--output', type=Path, required=True)
    ap.add_argument('--built-utc')
    a = ap.parse_args()

    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]{0,47}', a.version) or a.data_format < 1:
        sys.exit('version: ASCII letters, digits, ".", "_", "-" (at most 48); data format: 1 or more')
    system = a.system_image
    if not system.is_file():
        sys.exit('no system image at ' + str(system))
    if not subprocess.run(['e2fsck', '-fn', str(system)], capture_output=True).returncode == 0:
        sys.exit('the system image does not pass e2fsck -fn')
    if a.system_package is not None and not a.system_package.is_file():
        sys.exit('no system package at ' + str(a.system_package))

    if a.built_utc:
        built = datetime.datetime.strptime(a.built_utc, '%Y-%m-%dT%H:%M:%SZ').replace(
            tzinfo=datetime.timezone.utc)
    else:
        built = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)

    boot_files, boot_sha = boot_image_sha256(system)

    a.output.mkdir(parents=True, exist_ok=False)
    # The release name of the system package. install.c looks for exactly this
    # string in documents/ (rel->payload_name, compiled from the manifest's
    # files.system.name by build_launcher.py), so the name written here is the
    # name the device searches for -- it is not cosmetic and the two cannot
    # drift apart. The data image below is carried inside the entry as a
    # template and never reaches the device as a file, so it keeps its name.
    packed_system = a.output / ('voyageros-system-%s.img.zst' % a.version)
    packed_data = a.output / ('readom-data-%s.img.zst' % a.version)
    raw_data = a.output / ('readom-data-%s.img' % a.version)

    system_sha = sha_file(system)
    system_bytes = system.stat().st_size
    if a.system_package is not None:
        # Compressing the same raw image twice is not guaranteed to give the same
        # bytes: zstd -T0 splits the input by the machine's thread count. The
        # package the pipeline uploads is the one this manifest has to describe,
        # so the existing file is carried in rather than produced again -- and
        # what makes that safe is that it is decompressed and hashed against the
        # image it claims to hold.
        shutil.copyfile(a.system_package, packed_system)
        check_window(packed_system)
        unpacked_bytes, unpacked_sha = sha_decompressed(packed_system)
        if unpacked_bytes != system_bytes or unpacked_sha != system_sha:
            sys.exit('%s does not unpack to %s: %d bytes / %s'
                     % (a.system_package.name, system.name, unpacked_bytes, unpacked_sha))
    else:
        compress(system, packed_system)
    data_superblock = empty_data_image(raw_data, data_bytes())
    compress(raw_data, packed_data)

    manifest = {
        'schema': 4, 'version': a.version,
        'built_utc': built.strftime('%Y-%m-%dT%H:%M:%SZ'),
        'built': int(built.timestamp()),
        'data_format': a.data_format,
        'boot_image_sha256': boot_sha,
        'files': {
            'system': entry(packed_system, system, system_sha),
            'data': entry(packed_data, raw_data, sha_file(raw_data)),
        },
    }
    raw_data.unlink()
    (a.output / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
    result = {'schema': 'kv-readom-phase2-payload-v1',
              'boot_image_files': boot_files,
              'boot_image_sha256': boot_sha,
              'data_context': DATA_CONTEXT.rstrip(b'\0').decode(),
              'data_labels_source': 'canonical AOSP /data context; the build file_contexts.bin '
                                    'lives in the ramdisk and is not in the published payload',
              # What pw3-preinit's pw3_ext4_in_use() will see on the device, read
              # back from the image after the labels were written.
              'data_image': data_superblock,
              'system_package_reused': a.system_package is not None,
              'system_package_verified_against_raw_image': a.system_package is not None,
              'manifest': manifest,
              'device_flashing_performed': False}
    (a.output / 'payload-result.json').write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(manifest, indent=1))


if __name__ == '__main__':
    main()
