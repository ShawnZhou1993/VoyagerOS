#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Close the phase 2 package: check the entry, then write the release receipts.

The entry the person copies onto the Kindle is called VoyagerOS.sh. The Kindle
library only offers a `.sh` file it recognises, so the extension stays and the
stem carries the release name. Every part of the install path follows that one
name automatically: boot/build_launcher.py rewrites the launcher template's
SELF= line from --name and asserts the head points at it, and install.c finds
the offline package in documents/ by rel->payload_name, which is compiled from
the manifest's own file name. Nothing hard-codes either name. What changes is
what the file is allowed to do.

An entry built by boot/build_launcher.py is a shell script with a static ARM
helper base64-encoded into it, and everything the entry promises is compiled
into that helper: the handoff module, the kernel, the public initramfs, the
installer's data template, the CA bundle, the screens, and the release struct
that names the payload. So what is checked here is the helper's bytes, not the
script's text -- the payload's SHA-256 is in there as 32 raw bytes, and the
script carries no hexadecimal digest of it at all.

Eleven contracts are checked, and the package is refused if any of them does not
hold:

  1. The entry is named VoyagerOS.sh.
  2. The helper hashes to the value the script's own head checks it against, so
     the script and the blob in it belong together.
  3. It carries the exact byte count and SHA-256 of the offline system package
     this run produced, in the launcher receipt and in the helper's own bytes.
     An entry that admitted any other payload would install something this
     build never made.
  4. It carries no download origin at all. Upstream ships two -- the website's
     and GitHub's -- and they serve the PW3 payload. An entry that could fall
     back to one would install PW3 software onto a Voyage, so the branch is
     removed rather than pointed somewhere else.
  5. Its device gate is this port's: the helper carries the Kindle Voyage stock
     kernel build string and not the Paperwhite 3 one it replaced.
  6. Its identity gate is this port's: the helper carries the eips and init
     hashes measured on a Kindle Voyage 5.13.6 and not the Paperwhite 3 ones
     they replaced, and the head's own fallback line names the Voyage eips.
  7. The handoff module the helper carries is stamped for the kernel the device
     is running, and the archived handoff/pw3_first_kernel.entry.ko is that same
     file. The module is loaded into the STOCK kernel, so its vermagic has to be
     the stock one byte for byte; a mismatch is -ENOEXEC from the kernel's own
     check_modinfo(), before module_init runs, and nothing in the module or the
     launcher can recover from it.
  8. The restore program the initramfs carries is compiled for this port's
     Android release. boot/handoff-init/pw3-handoff-init.c refuses every kernel
     whose uname().release is not KERNEL_RELEASE and the default written in that
     source is the Paperwhite 3 one, so an entry built without the fix reaches a
     device and skips the whole handoff.
  9. The data template the helper carries passes every condition of
     pw3_ext4_in_use() (device/amazon/pw3/preinit/StorageFormat.h), which is
     what pw3-preinit judges before the device maps anything. An image carrying
     a feature Linux 3.0.35 does not define stops the boot in the new kernel.
 10. The image it installs is the one built for the EPDC preset this package
     is named for. One compile of the kernel and the handoff module produces
     three packages -- ultra, fast and balanced -- and the only thing that
     differs between them is the refresh preset written into
     init.kv.peripherals.rc and the two About-device strings. A package whose
     system image receipt names another preset, or describes another file, is
     the one mistake this step exists to make impossible.
 11. The piezo waveform the image programs into the haptics chip is this
     port's, repeat count included. The repeat count is byte 5 of the Page 1
     waveform header and the DRV2667 reads a 0 there as an infinite loop played
     until GO is cleared, which nothing does: the only symptom on a device is a
     pad that keeps buzzing.

Nothing here touches a device.
"""
import argparse
import base64
import hashlib
import importlib.util
import json
import re
import struct
import sys
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]

ENTRY_NAME = 'VoyagerOS.sh'
FIRMWARE = '5.13.6'
BUILD_ID = '3731990038'
MARKER = '\n__PW3_FIRST_KERNEL_HELPER_BASE64__\n'
# boot/devicedata/devicedata.c, dd_kv_5_13_6 and dd_pw3_5_16_2_1_1. The first is
# what the helper must carry and the second is what it must not.
KV_KERNEL_VERSION = b'#2 PREEMPT Thu Apr 8 09:39:57 UTC 2021'
PW3_KERNEL_VERSION = b'#8 PREEMPT Tue Aug 1 12:49:59 UTC 2023'

# The vermagic the running stock kernel compares the module's against, byte for
# byte, trailing space included. imx60_wario_defconfig has CONFIG_MODVERSIONS
# off, so kernel/module.c's same_magic() is a plain strcmp(), and one differing
# character is -ENOEXEC -- returned by check_modinfo() before module_init is
# called, so nothing in the module can work around it. The device said so in its
# own kernel log:
#
#     pw3_first_kernel: version magic '3.0.35-lab126-voyage-android81 preempt
#     mod_unload ARMv7 p2v8 ' should be '3.0.35-lab126 preempt mod_unload ARMv7 p2v8 '
#
# The module is loaded into the STOCK kernel, so it must be built against the
# stock tree; a module built against the Android tree carries the Android
# release and is refused.
EXPECTED_VERMAGIC = b'vermagic=3.0.35-lab126 preempt mod_unload ARMv7 p2v8 '
FORBIDDEN_VERMAGIC = b'-voyage-android81'

# Two modules are archived under out/handoff and they are two different files:
# build_all_kv.sh's compile check pins a placeholder footprint and the bare
# cmdline_base, while build_entry.py builds the module the entry embeds with the
# real footprint and the Android command line appended. Run #14 wired the check's
# module into --handoff-module, so the receipt named a digest the device never
# loaded. Only the entry's own build is named here, and the name is asserted so
# that wiring the other one in again fails instead of passing quietly.
ENTRY_MODULE_NAME = 'pw3_first_kernel.entry.ko'

# boot/launcher/helper.c, exact_file(): the /usr/sbin/eips, /sbin/init and
# /etc/upstart/init.sh identities a Kindle Voyage on 5.13.6 actually has, and
# the Paperwhite 3 ones they replaced. The first two must be in the helper and
# the last two must not; eips is additionally named by the head's fallback line.
KV_EIPS_SHA256 = b'7916bee55c7ec9ab4d2da5859d5b27e3caee77dd971aa93d01fccc8b2fdd6259'
KV_INIT_SHA256 = b'be0537c8b049831041a33e623f6bbcc9ccef8942c7f71f1f4e8a8354cfef8914'
PW3_EIPS_SHA256 = b'73eb0d2532f9c899e98fb8feacb7a085ab0652f628f1c2c7b2e2d1cefae3f4ae'
PW3_INIT_SHA256 = b'ad624cbad3090bf15e65c8420a4e451ee10fd067a40b1bfe662965e82d932d0a'

# Any of these appearing in the script's head means an online origin survived.
# The payload is base64, which cannot contain "://", so an address can only
# appear in the head.
ORIGIN_PATTERNS = [
    (r'https?://[^\s"\']*readom\.app', 'the readom.app origin'),
    (r'https?://[^\s"\']*github\.com/[^\s"\']*/releases/download', 'a GitHub release origin'),
]

# The three EPDC refresh presets scripts/build-kv-system-image.sh writes into
# init.kv.peripherals.rc, and the two About-device strings that go with each
# one. They are restated here rather than read out of the receipt alone: the
# packaging step is the last place a package built for one preset can be caught
# carrying another's image, and a check that only compared the receipt with
# itself would pass a package whose image was built for the wrong preset by a
# workflow that passed the wrong --epdc-preset.
#
# The numbers are the ones measured on the device on 2026-12-18. direct_percent
# above 100 makes the DU first pass run on every page turn instead of only on
# the frames that need it; settle_ms is how long the settle pass waits before
# bringing the greys back; full_every forces a full refresh every N presents.
# ultra and fast differ only in full_every, which is why the preset name has to
# be recorded and not inferred from the values.
EPDC_PRESETS = {
    'ultra': {'direct_percent': 101, 'move_percent': 0, 'page_percent': 90,
              'settle_ms': 150, 'full_every': 8},
    'fast': {'direct_percent': 101, 'move_percent': 0, 'page_percent': 90,
             'settle_ms': 150, 'full_every': 10},
    'balanced': {'direct_percent': 40, 'move_percent': 25, 'page_percent': 50,
                 'settle_ms': 250, 'full_every': 12},
}
EPDC_KEYS = ('direct_percent', 'move_percent', 'page_percent', 'settle_ms', 'full_every')
# Settings > About device > Model. A display string: what Settings shows and
# what init.pw3.usb.rc:38 writes to /sys/class/android_usb/android0/iProduct.
# Nothing in this port or in upstream gates on it.
PRODUCT_MODEL = 'Kindle Voyage'
DISPLAY_ID = 'VoyagerOS v0.1 (KV-5.13.6 %s)'

# The two sleep pictures opsSleep() opens. 1072*1448 pixels plus the 17-byte
# "P5\n1072 1448\n255\n" header, and Picture.cpp refuses a file whose size is
# anything else. The mode and the label are the ones the payload ships and the
# image step must keep by writing in place.
SLEEP_PICTURE_BYTES = 1552273
SLEEP_PICTURE_MODE = '0644'
SLEEP_PICTURE_LABEL = 'u:object_r:system_file:s0'
SLEEP_PICTURE_PATHS = ('/usr/share/pw3/sleep-zh.pgm', '/usr/share/pw3/sleep-en.pgm')

# The piezo waveform scripts/build-kv-system-image.sh programs into the chip's
# RAM once the haptics module is in, and the gain that goes with it. It is
# restated here rather than read out of the receipt alone, for the same reason
# the EPDC presets are: a check that only compared the receipt with itself
# would pass an image that buzzes forever.
#
# ID|REPEAT|NUM_EFFECTS|FREQUENCY|AMPLITUDE|DURATION|ENVELOPE|, all hexadecimal,
# every field including the last one terminated by '|'. REPEAT is byte 5 of the
# Page 1 waveform header the driver writes verbatim (drv26xx_haptics.c:278),
# and the DRV2667 datasheet (SLOS751E, 7.5.3.2) reads a 0 there as an infinite
# loop played until GO is cleared -- which no press ever clears. It is 1.
HAPTIC_PROGRAM_FADE = '1|1|1|18|c8|3|0|'
HAPTIC_GAIN = '1'
HAPTIC_TRIGGER = 'post-fs-data'


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def load_handoff_check():
    """scripts/check-entry-handoff.py, which its file name makes unimportable.

    It is the same code scripts/build-kv-entry.sh runs on the entry it has just
    built, so the packaging step cannot pass an entry the build step refused:
    both read the bytes of the file that is handed to a person.
    """
    path = REPO / 'scripts' / 'check-entry-handoff.py'
    if not path.is_file():
        sys.exit('no handoff check at ' + str(path))
    spec = importlib.util.spec_from_file_location('check_entry_handoff', path)
    module = importlib.util.module_from_spec(spec)
    sys.modules['check_entry_handoff'] = module
    spec.loader.exec_module(module)
    return module


def elf_sections(data):
    """Section headers of a 32-bit little-endian ELF object, or None."""
    if len(data) < 52 or data[:4] != b'\x7fELF' or data[4] != 1 or data[5] != 1:
        return None
    e_shoff = struct.unpack_from('<I', data, 32)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from('<HHH', data, 46)
    if e_shoff + e_shnum * e_shentsize > len(data):
        return None
    sections = [struct.unpack_from('<IIIIIIIIII', data, e_shoff + i * e_shentsize)
                for i in range(e_shnum)]
    if e_shstrndx >= len(sections):
        return None
    shstr = sections[e_shstrndx]
    strings = data[shstr[4]:shstr[4] + shstr[5]]

    def name(offset):
        stop = strings.find(b'\0', offset)
        return strings[offset:stop].decode('utf-8', 'replace')

    return [(name(section[0]), section) for section in sections]


def module_tags(data):
    """(vermagic, has_versions) of a kernel module, or (None, None)."""
    sections = elf_sections(data)
    if sections is None:
        return None, None
    vermagic = None
    has_versions = False
    for section_name, section in sections:
        if section_name == '__versions':
            has_versions = True
        if section_name == '.modinfo':
            for item in data[section[4]:section[4] + section[5]].split(b'\0'):
                if item.startswith(b'vermagic='):
                    vermagic = item
    return vermagic, has_versions


def embedded_module(helper):
    """The handoff module the helper carries.

    build_launcher.py links the module's ELF into the helper as raw bytes, so it
    is found by its own header rather than by any length or marker. A candidate
    counts only when it carries both .modinfo and .gnu.linkonce.this_module,
    which is what distinguishes a kernel module from the helper's own ELF at
    offset 0 and from any other object in the binary.
    """
    for start in range(len(helper) - 4):
        if helper[start:start + 4] != b'\x7fELF':
            continue
        inner = helper[start:]
        sections = elf_sections(inner)
        if not sections:
            continue
        names = [name for name, _ in sections]
        if '.modinfo' not in names or '.gnu.linkonce.this_module' not in names:
            continue
        e_shoff = struct.unpack_from('<I', inner, 32)[0]
        e_shentsize, e_shnum = struct.unpack_from('<HH', inner, 46)
        return inner[:e_shoff + e_shnum * e_shentsize]
    return None


def check_preset(preset, receipt, package_name, package_bytes, package_sha):
    """The preset and About-device contract, read out of the image receipt.

    Three packages come out of one compile of the kernel and the handoff
    module, and the only thing that tells them apart is the refresh preset
    written into init.kv.peripherals.rc plus the two About-device strings. A
    receipt that names another preset, or that describes another file, would
    let a package install an image built for a different preset behind a green
    run -- so both are checked here, against the preset this package is named
    for and against the file actually being packaged.

    The values in the receipt are what build-kv-system-image.sh wrote; the
    read_back values are what the file inside the image says after the
    rewrite, so a write that did not land is visible here rather than on a
    device.

    Returns (problems, epdc_properties, about_device, read_back, output).
    """
    problems = []
    want_epdc = EPDC_PRESETS[preset]
    want_display_id = DISPLAY_ID % preset

    if receipt.get('epdc_preset') != preset:
        problems.append('the system image receipt names preset %r and this package '
                        'is for %r' % (receipt.get('epdc_preset'), preset))
    got_epdc = receipt.get('epdc_properties') or {}
    for key in EPDC_KEYS:
        if got_epdc.get(key) != want_epdc[key]:
            problems.append('the system image receipt has %s=%r and the %s preset is '
                            '%r' % (key, got_epdc.get(key), preset, want_epdc[key]))
    extra = sorted(set(got_epdc) - set(EPDC_KEYS))
    if extra:
        problems.append('the system image receipt carries EPDC keys this port does '
                        'not write: %s' % ', '.join(extra))

    output = receipt.get('output') or {}
    if output.get('name') != package_name:
        problems.append('the system image receipt describes %r and this package '
                        'installs %s' % (output.get('name'), package_name))
    if output.get('sha256') != package_sha:
        problems.append('the system image receipt describes a payload of %s and this '
                        'package installs %s; the two do not belong together'
                        % (output.get('sha256'), package_sha))
    if output.get('bytes') != package_bytes:
        problems.append('the system image receipt describes %r bytes and this package '
                        'is %d bytes' % (output.get('bytes'), package_bytes))

    about = receipt.get('about_device') or {}
    if about.get('ro.product.model') != PRODUCT_MODEL:
        problems.append('the system image receipt names model %r and this port sets %r'
                        % (about.get('ro.product.model'), PRODUCT_MODEL))
    if about.get('ro.build.display.id') != want_display_id:
        problems.append('the system image receipt names display id %r and the %s '
                        'preset is %r' % (about.get('ro.build.display.id'), preset,
                                          want_display_id))
    prop_files = (about.get('build_prop') or {}).get('files') or []
    if not prop_files:
        problems.append('the system image receipt carries no build.prop read-back, so '
                        'nothing here can tell what the image says')
    read_back = []
    for entry in prop_files:
        values = entry.get('read_back') or {}
        read_back.append({'path': entry.get('path'),
                          'ro.product.model': values.get('ro.product.model'),
                          'ro.build.display.id': values.get('ro.build.display.id')})
        if values.get('ro.product.model') != PRODUCT_MODEL:
            problems.append('%s reads back ro.product.model=%r'
                            % (entry.get('path'), values.get('ro.product.model')))
        if values.get('ro.build.display.id') != want_display_id:
            problems.append('%s reads back ro.build.display.id=%r and the %s preset '
                            'is %r' % (entry.get('path'),
                                       values.get('ro.build.display.id'), preset,
                                       want_display_id))
        for check, value in (entry.get('checks') or {}).items():
            if value is not True:
                problems.append('%s did not pass its own %s check'
                                % (entry.get('path'), check))
    return problems, got_epdc, about, read_back, output


def check_sleep_picture(receipt):
    """The two sleep pictures opsSleep() opens, as the image step left them.

    build-kv-system-image.sh overwrites them in place and records what it
    wrote. This re-reads that record, so a package cannot be handed an image
    whose picture is still upstream's, or whose mode or label moved while the
    inode was kept -- either of which would leave the device showing the
    previous page instead of the picture, with nothing in a log to say so.

    Returns (problems, sleep_picture).
    """
    problems = []
    sleep = receipt.get('sleep_picture') or {}
    source = sleep.get('source') or {}
    targets = sleep.get('targets') or []

    if not source.get('sha256') or not source.get('bytes'):
        problems.append('the system image receipt carries no sleep picture digest')
    if len(targets) != 2:
        problems.append('the system image receipt describes %d sleep picture(s), '
                        'not the two opsSleep() opens' % len(targets))

    seen = []
    for entry in targets:
        path = entry.get('path')
        seen.append(path)
        if entry.get('bytes') != SLEEP_PICTURE_BYTES:
            problems.append('%s is %r bytes and Picture.cpp needs exactly %d'
                            % (path, entry.get('bytes'), SLEEP_PICTURE_BYTES))
        if source.get('sha256') and entry.get('sha256') != source.get('sha256'):
            problems.append('%s does not hash to the asset the image step wrote'
                            % path)
        if entry.get('mode') != SLEEP_PICTURE_MODE:
            problems.append('%s is mode %r, not %s'
                            % (path, entry.get('mode'), SLEEP_PICTURE_MODE))
        if entry.get('selinux_label') != SLEEP_PICTURE_LABEL:
            problems.append('%s carries the label %r, not %s'
                            % (path, entry.get('selinux_label'), SLEEP_PICTURE_LABEL))
        for name, value in (entry.get('checks') or {}).items():
            if value is not True:
                problems.append('%s did not pass its own %s check' % (path, name))

    if sorted(p for p in seen if p) != sorted(SLEEP_PICTURE_PATHS):
        problems.append('the system image receipt names %r, not the two files '
                        'opsSleep() opens' % (seen,))

    for entry in sleep.get('untouched') or []:
        if entry.get('unchanged') is not True:
            problems.append('%s is not recorded as untouched' % entry.get('path'))

    return problems, sleep


def check_haptic_waveform(receipt):
    """The piezo waveform the image programs into the chip's RAM.

    build-kv-system-image.sh writes one program_fade string into
    init.kv.peripherals.rc and records it. This re-reads that record against
    the literal this port ships, so a package cannot be handed an image whose
    motor never stops: the repeat count is byte 5 of the Page 1 waveform
    header and the DRV2667 reads a 0 there as an infinite loop, played until
    GO is cleared. fsr_keypad.c writes GO once per press and nothing clears it
    again, so the only symptom on a device is a pad that buzzes until the next
    press -- which no receipt field would show.

    Returns (problems, haptic).
    """
    problems = []
    haptic = receipt.get('haptic_waveform') or {}
    value = haptic.get('program_fade')

    if value != HAPTIC_PROGRAM_FADE:
        problems.append('the system image receipt programs %r and this port '
                        'writes %r' % (value, HAPTIC_PROGRAM_FADE))
    if haptic.get('gain_setting') != HAPTIC_GAIN:
        problems.append('the system image receipt sets gain %r and this port '
                        'writes %r' % (haptic.get('gain_setting'), HAPTIC_GAIN))
    if haptic.get('trigger') != HAPTIC_TRIGGER:
        problems.append('the system image receipt programs the waveform on %r, '
                        'not %r' % (haptic.get('trigger'), HAPTIC_TRIGGER))

    if isinstance(value, str) and value.endswith('|'):
        fields = value.split('|')[:-1]
        if len(fields) >= 3 and all(fields):
            try:
                repeat, effects = int(fields[1], 16), int(fields[2], 16)
            except ValueError:
                repeat = effects = None
            if repeat == 0:
                problems.append('the system image receipt programs a repeat '
                                'count of 0, which the DRV2667 plays in an '
                                'infinite loop until GO is cleared')
            if repeat is not None and len(fields) - 3 != 4 * effects:
                problems.append('the system image receipt declares %d effect(s) '
                                'and carries %d effect field(s)'
                                % (effects, len(fields) - 3))
    else:
        problems.append('the system image receipt carries no "|"-terminated '
                        'program_fade value: %r' % (value,))

    return problems, haptic


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--entry', type=Path, required=True,
                        help='the produced entry, which must be named VoyagerOS.sh')
    parser.add_argument('--system-package', type=Path, required=True,
                        help='the offline KV system package this run produced')
    parser.add_argument('--kernel-release', type=Path, required=True)
    parser.add_argument('--launcher-receipt', type=Path, required=True,
                        help="build_launcher.py's build-result.json for this entry")
    parser.add_argument('--handoff-module', type=Path,
                        help='the archived handoff/%s -- the module build_entry.py '
                             'produced; the module inside the entry must be this '
                             'file, byte for byte' % ENTRY_MODULE_NAME)
    parser.add_argument('--system-image-receipt', type=Path, required=True,
                        help="build-kv-system-image.sh's system-image-result.json for "
                             'the image this package installs; it must name the same '
                             'preset and describe this very file')
    parser.add_argument('--epdc-preset', required=True, choices=sorted(EPDC_PRESETS),
                        help='the EPDC refresh preset this package is for')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()

    problems = []

    if args.entry.name != ENTRY_NAME:
        problems.append('the entry is named %r; it must stay %r so the Kindle '
                        'library still offers it' % (args.entry.name, ENTRY_NAME))

    entry = args.entry.read_bytes()
    text = entry.decode('utf-8', 'replace')
    helper = b''
    head = ''
    origins = []
    if text.count(MARKER) != 1:
        problems.append('the entry does not carry exactly one helper payload marker')
    else:
        head, encoded = text.split(MARKER, 1)
        helper = base64.b64decode(''.join(encoded.split()))
        helper_sha = hashlib.sha256(helper).hexdigest()
        found = re.search(r'\[\s*"\$hash"\s*=\s*([0-9a-f]{64})\s*\]', head)
        if not found:
            problems.append('the entry head carries no helper hash to check the payload against')
        elif found.group(1) != helper_sha:
            problems.append('the helper does not hash to the value the entry head checks')
        for pattern, what in ORIGIN_PATTERNS:
            for hit in re.finditer(pattern, head):
                origins.append('%s: %s' % (what, hit.group(0)[:90]))
        if origins:
            problems.append('the entry still carries a download origin, so it could '
                            'fall back to the upstream PW3 package: ' + '; '.join(origins))

    package_bytes = args.system_package.stat().st_size
    package_sha = sha(args.system_package)

    receipt = json.loads(args.launcher_receipt.read_text())
    installer = receipt.get('installer') or {}
    urls = installer.get('payload_urls')
    if urls != []:
        problems.append('the launcher was built with a download origin: %r' % (urls,))
    payload = installer.get('payload') or {}
    if payload.get('sha256') != package_sha:
        problems.append('the launcher receipt describes another payload than %s'
                        % args.system_package.name)
    if payload.get('bytes') != package_bytes:
        problems.append('the launcher receipt describes another payload size than %s'
                        % args.system_package.name)
    if helper and bytes.fromhex(package_sha) not in helper:
        problems.append('the helper does not carry the SHA-256 of %s' % args.system_package.name)

    if helper and KV_KERNEL_VERSION not in helper:
        problems.append('the helper does not carry the Kindle Voyage stock kernel build '
                        "string, so its device gate is not this port's")
    if helper and PW3_KERNEL_VERSION in helper:
        problems.append('the helper still carries the Paperwhite 3 stock kernel build string')

    # The identity gate. The helper's exact_file() calls name eips and init as
    # string literals, so both Voyage digests must be in its bytes and neither
    # Paperwhite 3 digest may be. The head's fallback line names eips in plain
    # shell, so it is checked separately: a head left on the PW3 value would
    # stay silent on a Voyage whose helper failed, which is the one case the
    # fallback exists for.
    if helper and KV_EIPS_SHA256 not in helper:
        problems.append('the helper does not carry the Kindle Voyage /usr/sbin/eips hash')
    if helper and KV_INIT_SHA256 not in helper:
        problems.append('the helper does not carry the Kindle Voyage /sbin/init hash')
    if helper and PW3_EIPS_SHA256 in helper:
        problems.append('the helper still carries the Paperwhite 3 /usr/sbin/eips hash')
    if helper and PW3_INIT_SHA256 in helper:
        problems.append('the helper still carries the Paperwhite 3 /sbin/init hash')
    if head and KV_EIPS_SHA256.decode() not in head:
        problems.append('the entry head fallback does not carry the Kindle Voyage eips hash')
    if head and PW3_EIPS_SHA256.decode() in head:
        problems.append('the entry head fallback still carries the Paperwhite 3 eips hash')

    # ---- the handoff module: what the stock kernel will actually be asked to
    # load. This is the gate run #14 did not have, and the reason it reached a
    # device with a module the kernel refuses.
    module = embedded_module(helper) if helper else None
    module_vermagic = None
    module_has_versions = None
    if module is None:
        problems.append('the helper carries no ELF kernel module the stock kernel '
                        'would accept')
    else:
        module_vermagic, module_has_versions = module_tags(module)
        if module_vermagic is None:
            problems.append('the embedded handoff module carries no vermagic= tag')
        elif module_vermagic != EXPECTED_VERMAGIC:
            problems.append('the embedded handoff module is stamped %r and the stock '
                            'kernel wants %r, so the loader refuses it with -ENOEXEC '
                            'before module_init runs'
                            % (module_vermagic, EXPECTED_VERMAGIC))
        if module_vermagic is not None and FORBIDDEN_VERMAGIC in module_vermagic:
            problems.append('the embedded handoff module is stamped with the Android '
                            'release; it has to be built against the stock tree')
        if module_has_versions:
            problems.append('the embedded handoff module carries a __versions section; '
                            'the stock kernel has CONFIG_MODVERSIONS off')
    archived_bytes = None
    if args.handoff_module is None:
        problems.append('--handoff-module was not given, so the archived module could '
                        'not be checked against the one the entry carries')
    elif not args.handoff_module.is_file():
        problems.append('--handoff-module %s is not a file' % args.handoff_module)
    elif args.handoff_module.name != ENTRY_MODULE_NAME:
        problems.append('--handoff-module is named %r; it must be %r, the module '
                        'build_entry.py produced, and not the compile check\'s own '
                        'build of the same sources, which no device ever loads'
                        % (args.handoff_module.name, ENTRY_MODULE_NAME))
    else:
        archived_bytes = args.handoff_module.read_bytes()
        archived_vermagic, archived_versions = module_tags(archived_bytes)
        if archived_vermagic != EXPECTED_VERMAGIC:
            problems.append('the archived entry module is stamped %r and the stock '
                            'kernel wants %r' % (archived_vermagic, EXPECTED_VERMAGIC))
        if archived_versions:
            problems.append('the archived entry module carries a __versions section')
        if module is not None and archived_bytes != module:
            problems.append('the archived entry module (%d bytes, %s) is not the one '
                            'the entry carries (%d bytes, %s); a receipt naming the '
                            'archived digest would describe a file the device never loads'
                            % (len(archived_bytes),
                               hashlib.sha256(archived_bytes).hexdigest(),
                               len(module),
                               hashlib.sha256(module).hexdigest()))

    # ---- the two gates the first KV run on a device failed. Both are bytes
    # inside the helper, so they are read out of the entry itself rather than
    # out of a receipt: the restore program's release, and the data template's
    # superblock against every condition of pw3_ext4_in_use(). This is the same
    # script scripts/build-kv-entry.sh runs, so the packaging step cannot pass an
    # entry the build step refused.
    handoff_check = load_handoff_check().check(args.entry)
    problems += handoff_check['problems']

    # ---- the preset. Three packages come out of one compile and the only
    # thing that tells them apart is the refresh preset in
    # init.kv.peripherals.rc and the two About-device strings, so the receipt
    # the image step wrote is checked against the preset this package is named
    # for AND against the file being packaged.
    preset = args.epdc_preset
    image_receipt = json.loads(args.system_image_receipt.read_text())
    preset_problems, got_epdc, about, read_back, image_output = check_preset(
        preset, image_receipt, args.system_package.name, package_bytes, package_sha)
    problems += preset_problems

    # ---- the sleep picture. Both files have to be the one asset the image step
    # wrote, at the size Picture.cpp accepts, with the mode and label the
    # payload shipped.
    sleep_problems, sleep_picture = check_sleep_picture(image_receipt)
    problems += sleep_problems

    # ---- the piezo waveform. A repeat count of 0 is an infinite loop on the
    # chip, so the string the image writes is checked against the literal this
    # port ships rather than only against itself.
    haptic_problems, haptic = check_haptic_waveform(image_receipt)
    problems += haptic_problems

    release = args.kernel_release.read_text().strip()

    args.output.mkdir(parents=True, exist_ok=True)
    sums = args.output / 'SHA256SUMS'
    listed = []
    for path in (args.entry, args.system_package):
        listed.append('%s  %s' % (sha(path), path.name))
    sums.write_text('\n'.join(listed) + '\n')

    result = {
        'schema': 'kv-readom-phase2-package-result-v4',
        'generated_utc': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
        'model': 'voyage',
        'firmware': FIRMWARE,
        'build_id': BUILD_ID,
        'kernel_release': release,
        # What tells the three packages of one run apart. The values are the
        # ones the image receipt carries, and the checks above are what make
        # them this package's own rather than another preset's.
        'epdc_preset': preset,
        'epdc_properties': {key: got_epdc.get(key) for key in EPDC_KEYS},
        'about_device': {
            'ro.product.model': about.get('ro.product.model'),
            'ro.build.display.id': about.get('ro.build.display.id'),
            'read_back': read_back,
        },
        'sleep_picture': {
            'source_sha256': (sleep_picture.get('source') or {}).get('sha256'),
            'bytes': (sleep_picture.get('source') or {}).get('bytes'),
            'files': [{'path': entry.get('path'),
                       'device_path': entry.get('device_path'),
                       'bytes': entry.get('bytes'),
                       'sha256': entry.get('sha256'),
                       'mode': entry.get('mode'),
                       'uid': entry.get('uid'),
                       'gid': entry.get('gid'),
                       'selinux_label': entry.get('selinux_label')}
                      for entry in (sleep_picture.get('targets') or [])],
            'untouched': [entry.get('path')
                          for entry in (sleep_picture.get('untouched') or [])],
        },
        'haptic_waveform': {
            'node': haptic.get('node'),
            'program_fade': haptic.get('program_fade'),
            'gain_setting': haptic.get('gain_setting'),
            'repeat_count': haptic.get('repeat_count'),
            'num_effects': haptic.get('num_effects'),
            'trigger': haptic.get('trigger'),
            'matches_this_port': haptic.get('program_fade') == HAPTIC_PROGRAM_FADE,
        },
        'entry': {
            'name': args.entry.name,
            'bytes': len(entry),
            'sha256': sha(args.entry),
            'helper_bytes': len(helper),
            'helper_sha256': hashlib.sha256(helper).hexdigest() if helper else None,
            'offline_package_pinned': payload.get('sha256') == package_sha,
            'online_origins': urls if isinstance(urls, list) else None,
            'online_fallback_removed': urls == [] and not origins,
            'kv_device_gate': bool(helper) and KV_KERNEL_VERSION in helper
                              and PW3_KERNEL_VERSION not in helper,
            'kv_identity_gate': bool(helper) and bool(head)
                                and KV_EIPS_SHA256 in helper and KV_INIT_SHA256 in helper
                                and PW3_EIPS_SHA256 not in helper and PW3_INIT_SHA256 not in helper
                                and KV_EIPS_SHA256.decode() in head
                                and PW3_EIPS_SHA256.decode() not in head,
            'handoff_module': {
                'bytes': len(module) if module else None,
                'sha256': hashlib.sha256(module).hexdigest() if module else None,
                'vermagic': (module_vermagic.decode('utf-8', 'replace')
                             if module_vermagic else None),
                'expected_vermagic': EXPECTED_VERMAGIC.decode(),
                'has_versions_section': module_has_versions,
                'archived_name': (args.handoff_module.name
                                  if args.handoff_module is not None else None),
                'archived_bytes': len(archived_bytes) if archived_bytes else None,
                'archived_sha256': (hashlib.sha256(archived_bytes).hexdigest()
                                    if archived_bytes else None),
                'archived_is_entry_module': (module is not None
                                             and archived_bytes is not None
                                             and archived_bytes == module),
            },
            # What the device will be asked to do after the jump: the restore
            # program's release, and the data template's superblock. Both are
            # the raw readings, so a refusal here says which field it was.
            'handoff_gate': handoff_check.get('ok'),
            'handoff_program': handoff_check.get('handoff_program'),
            'data_template': handoff_check.get('data_template'),
        },
        'system_package': {
            'name': args.system_package.name,
            'bytes': package_bytes,
            'sha256': package_sha,
            'receipt_names_this_file': image_output.get('sha256') == package_sha,
        },
        'sha256sums': {'file': 'SHA256SUMS', 'entries': len(listed)},
        'problems': problems,
        'ok': not problems,
        'device_flashing_performed': False,
        'device_boot_verified': False,
        'android_runtime_verified': False,
    }
    (args.output / 'phase2-package-result.json').write_text(
        json.dumps(result, indent=2) + '\n')

    print(json.dumps({'entry': result['entry']['name'],
                      'entry_sha256': result['entry']['sha256'],
                      'package_sha256': package_sha,
                      'epdc_preset': preset,
                      'epdc_properties': result['epdc_properties'],
                      'ro.product.model': about.get('ro.product.model'),
                      'ro.build.display.id': about.get('ro.build.display.id'),
                      'sleep_picture_sha256': result['sleep_picture']['source_sha256'],
                      'sleep_picture_bytes': result['sleep_picture']['bytes'],
                      'haptic_program_fade': result['haptic_waveform']['program_fade'],
                      'haptic_repeat_count': result['haptic_waveform']['repeat_count'],
                      'online_fallback_removed': result['entry']['online_fallback_removed'],
                      'kv_device_gate': result['entry']['kv_device_gate'],
                      'handoff_gate': result['entry']['handoff_gate'],
                      'ok': result['ok']}, indent=2))
    if problems:
        for line in problems:
            sys.stderr.write('phase2 package: ' + line + '\n')
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
