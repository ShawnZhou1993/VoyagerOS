#!/usr/bin/env bash
# Build the KV offline system package: take the official readom v0.1.0 system
# image, inject the port's own modules and peripheral configuration into it in
# place, verify the filesystem, and recompress.
#
# Runs on a Linux host (a GitHub Actions runner) with sudo. It never touches a
# Kindle, and no block device is ever named in this script: the image is
# attached through `mount -o loop`, which allocates the backing device itself,
# and everything else works on the mount point.
#
# The image is mounted and written IN PLACE rather than rebuilt from a
# directory listing. That is the whole point of this step: uid, gid, mode,
# security.capability and security.selinux live in the ext4 inode and in its
# xattrs, and a rebuild from a listing would drop them. A module injected
# without its SELinux label is refused at load time on the device, with an
# error that says nothing about labels.
#
# The image is NOT resized. The official payload decompresses to exactly
# 536,870,912 bytes and carries 59.08 MiB of free ext4 blocks, which is far
# more than this injection needs; the step measures what it is about to write
# and refuses to start when it would not fit, instead of growing a filesystem
# whose size the readom installer and PreInit both reason about.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)

WORK=${WORK:-$repo/build}
OUT=${OUT:-$repo/out}
ARTIFACTS=${ARTIFACTS:-$OUT/artifacts}
CACHE=${CACHE:-$repo/build/upstream-cache}

# The official readom v0.1.0 system payload. Both values are the ones the
# upstream release publishes in its own SHA256SUMS, and both were verified in
# stage2_deliverables/gate_d_binary_audit.md.
UPSTREAM_URL=${UPSTREAM_URL:-https://github.com/hbyxabc/readom/releases/download/v0.1.0/readom-system-v0.1.0.img.zst}
UPSTREAM_SHA=${UPSTREAM_SHA:-497fc91910211839f83d1bff711ad05325fb6ad2778bcdd973feba58f054fc1f}
UPSTREAM_BYTES=${UPSTREAM_BYTES:-190831781}

# The image's own size, in bytes. It is asserted before and after the
# injection: the readom entry writes system_size into pw3-preinit.conf, E401
# accounts for it, and a grown image would be a different contract.
SYSTEM_BYTES=${SYSTEM_BYTES:-536870912}
# Room this step needs beyond the files it writes: directory blocks, the
# xattrs it adds, and whatever ext4 allocates for its own bookkeeping.
OVERHEAD_BYTES=${OVERHEAD_BYTES:-8388608}

MANIFEST="$repo/config/models/voyage-modules.json"
MODULES_TAR=${MODULES_TAR:-$ARTIFACTS/modules.tar.gz}
KERNEL_RELEASE=${KERNEL_RELEASE:-3.0.35-lab126-voyage-android81}

# The EPDC refresh preset this image is built for. It is written into
# init.kv.peripherals.rc as five setprop lines in post-fs-data, so init applies
# them before SurfaceFlinger starts and the very first frame already uses them.
#
# The values are the ones measured on the device on 2026-12-18: with
# direct_percent=101 a ten-page turn took the DU first pass on every page and
# the settle pass brought the greys back, and the blocking time per page fell
# to 0.22 ms with no error in the log.
#
# The three names are also what the release is split on: one compile of the
# kernel and the handoff module produces all three packages, and the preset is
# the only thing that differs between them. It is therefore recorded in both
# receipts, so a package can never be mistaken for another one.
KV_EPDC_PRESET=${KV_EPDC_PRESET:-fast}
case "$KV_EPDC_PRESET" in
    ultra)
        EPDC_DIRECT_PERCENT=101
        EPDC_MOVE_PERCENT=0
        EPDC_PAGE_PERCENT=90
        EPDC_SETTLE_MS=150
        EPDC_FULL_EVERY=8
        KV_DISPLAY_ID='VoyagerOS v0.1 (KV-5.13.6 ultra)'
        ;;
    fast)
        EPDC_DIRECT_PERCENT=101
        EPDC_MOVE_PERCENT=0
        EPDC_PAGE_PERCENT=90
        EPDC_SETTLE_MS=150
        EPDC_FULL_EVERY=10
        KV_DISPLAY_ID='VoyagerOS v0.1 (KV-5.13.6 fast)'
        ;;
    balanced)
        EPDC_DIRECT_PERCENT=40
        EPDC_MOVE_PERCENT=25
        EPDC_PAGE_PERCENT=50
        EPDC_SETTLE_MS=250
        EPDC_FULL_EVERY=12
        KV_DISPLAY_ID='VoyagerOS v0.1 (KV-5.13.6 balanced)'
        ;;
    *)
        echo "KV_EPDC_PRESET must be ultra, fast or balanced (got '$KV_EPDC_PRESET')" >&2
        exit 1
        ;;
esac
# Settings > About device > Model. This is a display string only: it is what
# init.pw3.usb.rc:38 writes to /sys/class/android_usb/android0/iProduct and
# what the Settings application shows. Nothing in this port or in upstream
# gates on it.
KV_PRODUCT_MODEL='Kindle Voyage'

# The piezo motor. fsr_keypad.c calls drv26xx_execute_wform_sequence(1) on every
# press, but drv26xx_haptics.c's probe() never programs a waveform: it resets
# the chip, leaves standby, reads the ID and registers its sysfs attributes, and
# nothing else. haptics.waveform_data_list[] is zero-initialised and its only
# writer is drv26xx_program_fade(), so waveform 1's ram_index stays 0 and the
# sequence the driver triggers starts at sequencer id 0 -- an empty waveform,
# which is silent. That is why the pads turned pages with no buzz on the device.
#
# The stock device programs that table from user space, and this image has no
# equivalent of it, so the table is programmed here instead: one sysfs write
# after the module is insmod'ed, and one for the gain.
#
# program_fade's format is all hexadecimal: ID|REPEAT|NUM_EFFECTS, then one
# FREQUENCY|AMPLITUDE|DURATION|ENVELOPE group per effect. Every group -- the
# last one included -- MUST end with '|'. The parser is
# sscanf(pbuf, "%x|%x|%x|%x|%n", ...) with offset an uninitialised local, so a
# missing final '|' leaves it garbage and pbuf is advanced by that value. The
# value must carry no whitespace at all either, because init splits a `write`
# line into exactly three tokens.
#
#   ID 1            the only waveform fsr_keypad.c ever asks for
#                   (FSR_PRESS_NEXT_WAVEFORM / FSR_PRESS_PREVIOUS_WAVEFORM)
#   REPEAT 1        played exactly once per press. This field is not "how many
#                   extra times": it is byte 5 of the Page 1 waveform header,
#                   written verbatim by drv26xx_i2c_write_header()
#                   (drv26xx_haptics.c:278), and the DRV2667 datasheet
#                   (SLOS751E, 7.5.3.2 RAM Format) says a 0 there "is
#                   interpreted as an infinite loop and the waveform is played
#                   indefinitely until the GO bit is cleared by the user".
#                   _drv26xx_execute_wform_sequence() writes GO once per press
#                   and nothing ever clears it again, so REPEAT 0 buzzes until
#                   the next press -- which is exactly what run #22 did on the
#                   device.
#   NUM_EFFECTS 1   one effect, inside DRV26XX_MAX_EFFECTS (10)
#   FREQUENCY 0x18  7.8125 * 0x18 = 187.5 Hz
#   AMPLITUDE 0xc8  200/255 of full scale
#   DURATION 0x3    1000 * 3 / (7.8125 * 0x18) = 16.0 ms
#   ENVELOPE 0x0    both nibbles zero, which skips
#                   check_duration_envelope_condition() entirely -- that check
#                   rejects a waveform whose attack is longer than its duration
#                   and would clear ram_index again
#
# Writing program_fade once is enough: drv26xx_program_fade() marks the slot and
# then calls drv26xx_write_all_wavforms_to_ram() itself, so no second sysfs node
# has to be touched.
#
# gain_setting is decimal 0-3 and only touches the control page, never RAM.
#
# No stock /lib/firmware/haptics file is packaged or referenced, and nothing
# here issues HAPTIC_IOCTL_GET_WAVEFORM: that ioctl dereferences
# waveform_data_list[1].waveform.effects[0], which is NULL until a waveform has
# been set, and would oops the kernel.
KV_HAPTIC_PROGRAM_FADE='1|1|1|18|c8|3|0|'
KV_HAPTIC_GAIN='1'
case "$KV_HAPTIC_PROGRAM_FADE" in
    *'|') ;;
    *) echo "KV_HAPTIC_PROGRAM_FADE must end with '|': $KV_HAPTIC_PROGRAM_FADE" >&2
       exit 1 ;;
esac
if printf '%s' "$KV_HAPTIC_PROGRAM_FADE" | grep -q '[[:space:]]'; then
    echo "KV_HAPTIC_PROGRAM_FADE must not contain whitespace; init splits a" >&2
    echo "write line into exactly three tokens" >&2
    exit 1
fi
# The second field is the header's repeat count, and on this chip a 0 is an
# infinite loop rather than "play once". Refusing it here is the whole point:
# the device's only symptom is a motor that keeps buzzing, which no receipt
# field would show.
kv_fade_tail=${KV_HAPTIC_PROGRAM_FADE#*|}
kv_fade_repeat=${kv_fade_tail%%|*}
case "$kv_fade_repeat" in
    ''|*[!0-9a-fA-F]*)
        echo "KV_HAPTIC_PROGRAM_FADE's REPEAT field is not hexadecimal:" >&2
        echo "  $kv_fade_repeat" >&2
        exit 1 ;;
    *[!0]*) ;;
    *) echo "KV_HAPTIC_PROGRAM_FADE has REPEAT 0, which the DRV2667 plays in an" >&2
       echo "infinite loop until GO is cleared: $KV_HAPTIC_PROGRAM_FADE" >&2
       exit 1 ;;
esac
if printf '%s' "$KV_HAPTIC_GAIN" | grep -qv '^[0-3]$'; then
    echo "KV_HAPTIC_GAIN must be a decimal 0-3: $KV_HAPTIC_GAIN" >&2
    exit 1
fi

if [ "$(uname -s)" != Linux ]; then
    echo "A case-sensitive Linux filesystem is required (not Windows NTFS)." >&2
    exit 1
fi
if [ "$(id -u)" = 0 ]; then SUDO=""; else SUDO="sudo"; fi

# The VoyagerOS sleep picture, validated before anything is downloaded or
# decompressed.
#
# framebuffer.cpp's opsSleep() opens it through Picture.cpp, which is strict
# about the format: the file must start with "P5", the maxval must be exactly
# 255, and st_size must equal the offset after the header plus width*height --
# not one byte more, so there is no trailing newline and no padding. A file that
# fails any of those is not refused at boot: opsSleep() logs "Sleep picture
# could not be opened" and returns, leaving the previous page on the panel,
# which is the very thing the picture exists to prevent.
#
# The size is the one this device reports. The Voyage panel is natively
# 1448x1072, but mxc_epdc_do_panel_init() forces rotate = FB_ROTATE_CCW and
# mxc_epdc_fb.c then reports xres = native_height = 1072 and
# yres = native_width = 1448, which is what framebuffer.cpp:517 reads out of
# FBIOGET_VSCREENINFO and hands to openPicture().
#
# Rows 0..48 have to be pure white: opsSleep() places the asleep line at y=10
# with the glyph strip's own height of 39, so the text is drawn over exactly
# that band.
SLEEP_PICTURE=${SLEEP_PICTURE:-$repo/assets/voyageros-sleep.pgm}
SLEEP_WIDTH=1072
SLEEP_HEIGHT=1448
python3 - "$SLEEP_PICTURE" "$SLEEP_WIDTH" "$SLEEP_HEIGHT" <<'PY'
import os
import sys

path, width, height = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
header = b'P5\n%d %d\n255\n' % (width, height)
want = len(header) + width * height
if not os.path.isfile(path):
    sys.exit('the sleep picture %s does not exist' % path)
with open(path, 'rb') as handle:
    data = handle.read()
if data[:len(header)] != header:
    sys.exit('%s does not start with %r' % (path, header))
if len(data) != want:
    sys.exit('%s is %d bytes; it must be exactly %d (%d header + %d*%d pixels)'
             % (path, len(data), want, len(header), width, height))
pixels = data[len(header):]
if len(pixels) != width * height:
    sys.exit('%s carries %d pixel bytes, not %d' % (path, len(pixels), width * height))
top = pixels[:49 * width]
lowest = min(top)
if lowest != 255:
    sys.exit('%s is not blank in rows 0..48: the lowest luminance there is %d. '
             'opsSleep() draws the asleep line over y=10..48.'
             % (path, lowest))
print('  sleep picture: %s, %d bytes, header %r, rows 0..48 blank'
      % (path, len(data), header))
PY

mkdir -p "$WORK" "$ARTIFACTS" "$CACHE"

echo "[1/8] the official v0.1.0 system payload"
payload="$CACHE/$(basename "$UPSTREAM_URL")"
if [ ! -f "$payload" ]; then
    curl -fL --retry 5 --retry-delay 5 -o "$payload.part" "$UPSTREAM_URL"
    mv "$payload.part" "$payload"
fi
# The size is checked before the hash: a truncated download fails here with a
# number, instead of failing the hash with no explanation.
actual_bytes=$(stat -c %s "$payload")
if [ "$actual_bytes" != "$UPSTREAM_BYTES" ]; then
    echo "the payload is $actual_bytes bytes, the official release says $UPSTREAM_BYTES" >&2
    exit 1
fi
echo "$UPSTREAM_SHA  $payload" | sha256sum -c -

echo "[2/8] decompressing to a raw ext4 image"
raw="$WORK/kv-system.raw.img"
if [ ! -f "$raw" ]; then
    zstd -d -q -f "$payload" -o "$raw"
fi
raw_bytes=$(stat -c %s "$raw")
if [ "$raw_bytes" != "$SYSTEM_BYTES" ]; then
    echo "the raw image is $raw_bytes bytes, not the $SYSTEM_BYTES this port contracts on" >&2
    exit 1
fi
# The image is never resized, so it has to be clean before anything writes to
# it. A read-only check that reports errors means the payload is not what the
# release says it is. The log goes under $OUT so the workflow's "Upload build
# logs" step collects it, and the last 80 lines also go to stderr here.
if ! $SUDO e2fsck -fn "$raw" > "$OUT/pre-fsck.log" 2>&1; then
    echo "the official image does not pass e2fsck -fn before injection" >&2
    tail -n 80 "$OUT/pre-fsck.log" >&2
    exit 1
fi

echo "[3/8] does the injection fit without growing the image?"
stage="$WORK/modules-stage"
rm -rf "$stage"
mkdir -p "$stage"
tar -xzf "$MODULES_TAR" -C "$stage"
find "$stage" -name '*.ko' | sort > "$WORK/module-list.txt"
built=$(wc -l < "$WORK/module-list.txt")
expected=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["expected_count"])' "$MANIFEST")
echo "  built $built module(s); the manifest expects $expected"
if [ "$built" != "$expected" ]; then
    echo "module count mismatch; run scripts/verify-kernel-modules.py first" >&2
    exit 1
fi
# The stock device runs ath6kl_sdio and never the in-tree ar6003; shipping both
# would let the wrong driver bind the SDIO device.
if grep -q '/ar6003\.ko$' "$WORK/module-list.txt"; then
    echo "ar6003.ko is in the built set; the device runs ath6kl_sdio" >&2
    exit 1
fi

free_bytes=$(python3 - "$raw" <<'PY'
import re, subprocess, sys
out = subprocess.run(['dumpe2fs', '-h', sys.argv[1]], capture_output=True, text=True).stdout
block = int(re.search(r'^Block size:\s+(\d+)$', out, re.M).group(1))
free = int(re.search(r'^Free blocks:\s+(\d+)$', out, re.M).group(1))
print(free * block)
PY
)
needed_bytes=$(python3 - "$WORK/module-list.txt" "$OVERHEAD_BYTES" <<'PY'
import os, sys
block = 4096
total = 0
with open(sys.argv[1]) as f:
    for line in f:
        path = line.strip()
        if path:
            total += -(-os.path.getsize(path) // block) * block
# The keylayout and the init fragment are small; they are counted here so the
# gate below is about everything this step writes.
total += 2 * block
total += int(sys.argv[2])
print(total)
PY
)
echo "  free in the un-resized image: $free_bytes bytes"
echo "  this step needs about:        $needed_bytes bytes"
if [ "$needed_bytes" -gt "$free_bytes" ]; then
    echo "the injection does not fit in $SYSTEM_BYTES bytes ($needed_bytes > $free_bytes)." >&2
    echo "Growing the image would change the size PreInit and E401 both reason about," >&2
    echo "so this stops instead. Raise OVERHEAD_BYTES only if the estimate is wrong." >&2
    exit 1
fi

echo "[4/8] mounting read-write, in place"
mnt="$WORK/mnt"
mkdir -p "$mnt"
cleanup() {
    if mountpoint -q "$mnt" 2>/dev/null; then
        $SUDO umount "$mnt" || true
    fi
}
trap cleanup EXIT
$SUDO mount -o loop,rw "$raw" "$mnt"
# The mount must be a real ext4 with xattr support, or every label this step
# writes would be silently dropped and the check below would pass on an image
# that carries nothing.
fs_type=$(findmnt -n -o FSTYPE "$mnt")
if [ "$fs_type" != ext4 ]; then
    echo "the mounted image is $fs_type, not ext4" >&2
    exit 1
fi
if ! $SUDO getfattr -d -m - "$mnt" > /dev/null 2>&1; then
    echo "the mount point does not support extended attributes; refusing to inject" >&2
    exit 1
fi
# The image's root IS /system: the readom payload is a system image, so its
# top level is app/, bin/, build.prop, etc/, framework/, lib/, priv-app/,
# usr/ and vendor/. There is no /system directory inside it, and a step that
# looked for one would abort on a perfectly good image.
for marker in build.prop framework lib usr vendor; do
    if [ ! -e "$mnt/$marker" ]; then
        echo "the image has no /$marker; this is not a readom system payload" >&2
        exit 1
    fi
done

echo "[5/8] injecting the $KERNEL_RELEASE modules"
# readom's init fragments insmod from /vendor/lib/modules, and that is where
# the image keeps the nine PW3 modules it ships. The port overwrites those
# nine and adds its own, in the one directory the fragments actually load
# from. The AOSP-style /system/lib/modules/<release> tree does not exist in
# this image and nothing in it would be loaded, so it is not created.
vendormod="$mnt/vendor/lib/modules"
if [ ! -d "$vendormod" ]; then
    echo "the image has no /vendor/lib/modules; the init fragments cannot load anything" >&2
    exit 1
fi
# The label an existing module carries is the label the new ones must carry.
# Reading it from the image rather than hardcoding it keeps this correct when
# the upstream image's policy changes.
reference_module=""
for candidate in "$vendormod"/*.ko; do
    if [ -f "$candidate" ]; then reference_module="$candidate"; break; fi
done
if [ -z "$reference_module" ]; then
    echo "no module in /vendor/lib/modules to take the SELinux label from" >&2
    exit 1
fi

injected=0
: > "$WORK/injected-files.txt"
while IFS= read -r module; do
    [ -n "$module" ] || continue
    name=$(basename "$module")
    target="$vendormod/$name"
    # cp -a --preserve=all carries uid, gid, mode, timestamps and every xattr
    # the source has.
    $SUDO cp -a --preserve=all "$module" "$target"
    # The image's own modules are 0644 root:root; a module that arrived with
    # the build tree's umask would be a different inode on every run.
    $SUDO chown 0:0 "$target"
    $SUDO chmod 0644 "$target"
    printf '%s\n' "$target" >> "$WORK/injected-files.txt"
    injected=$((injected + 1))
done < "$WORK/module-list.txt"
echo "  injected $injected module(s) into /vendor/lib/modules"

echo "[6/8] the KV peripheral configuration, the EPDC preset and the About-device fields"
# The pressure keys. Patch 1058 maps the four pads to KEY_VOLUMEUP /
# KEY_VOLUMEDOWN (115/114) and leaves event_enable set, so the driver reports
# them as soon as it is insmod'ed and no user-space helper is involved.
#
# This keylayout is injected for completeness and is NOT what the device uses.
# Android 8.1 resolves a keylayout through the .idc's keyboard.layout first,
# then Vendor_%04x_Product_%04x[_Version_%04x], then the device name, then
# Generic. /proc/bus/input/devices on this device reports Vendor=0000
# Product=0000 Version=0000 and the image carries no /system/usr/idc/
# fsr_keypad.idc, so the reader lands on Generic.kl -- which already maps 114
# and 115. The file is kept so the mapping this port intends is stated in the
# image, and so a future .idc has something to point at.
#
# No WAKE flag. With WAKE a press inside a bag wakes the panel, and nothing
# here needs the pads to wake the device.
keylayout="$mnt/usr/keylayout/fsr_keypad.kl"
if [ ! -d "$mnt/usr/keylayout" ]; then
    echo "the image has no /usr/keylayout" >&2
    exit 1
fi
$SUDO tee "$keylayout" > /dev/null <<'KL'
# Kindle Voyage pressure-sensitive page-turn keys, as the volume keys.
#
# drivers/input/keyboard/fsr_keypad.c after patch 1058: init_keymap() sets
# kmap[0..3] to KEY_VOLUMEUP, KEY_VOLUMEDOWN, KEY_VOLUMEUP, KEY_VOLUMEDOWN, and
# the keybit loop at fsr_keypad.c:2268-2272 registers those two codes. The two
# left pads stay the "up" pair and the two right pads stay the "down" pair,
# exactly as 104/109/104/109 was.
#
# No WAKE: a press inside a bag must not wake the panel.
key 115   VOLUME_UP
key 114   VOLUME_DOWN
KL
$SUDO chown 0:0 "$keylayout"
$SUDO chmod 0644 "$keylayout"
printf '%s\n' "$keylayout" >> "$WORK/injected-files.txt"

# There is no pressure-key helper any more. Patch 1058 leaves event_enable set,
# so the driver reports the pads as soon as it is insmod'ed; the helper that
# used to issue KEYPAD_IOCTL_EVENT_ENABLE on /dev/keypad is gone with its init
# service, and with it the SELinux denial that made it fail on the device:
# /dev/keypad falls to the default u:object_r:device:s0 and no rule in the
# policy grants the pw3_init_check domain chr_file { open read write ioctl } on
# it, so open() returned EACCES and the helper exited after four seconds of
# retries. Nothing in the image needs /dev/keypad now.

# The three KV peripherals are loaded in post-fs-data, the stage the image's own
# hardware fragment uses, and in the order the kernel's symbol table requires:
# fsr_keypad.c:96 declares drv26xx_execute_wform_sequence() and
# drv26xx_haptics.c exports it, so drv26xx_haptics.ko has to be insmod'ed
# first. /proc/modules on the stock device agrees: drv26xx_haptics lists
# fsr_keypad as its holder, and a holder is a module that depends on this one.
#
# early-init is wrong twice over: /vendor is not mounted yet, and init's
# insmod in that stage runs before the sepolicy for the vendor domain is
# applied.
fragments="$mnt/vendor/etc/init/init.kv.peripherals.rc"
if [ ! -d "$mnt/vendor/etc/init" ]; then
    echo "the image has no /vendor/etc/init" >&2
    exit 1
fi
$SUDO tee "$fragments" > /dev/null <<'RC'
# Kindle Voyage peripherals the readom image does not know about.
#
# post-fs-data is the stage this image's own init.pw3.hardware.rc and
# init.pw3.epdc.rc use: /vendor is mounted and init may insmod.
#
# Order matters. fsr_keypad.c calls drv26xx_execute_wform_sequence(), which
# drv26xx_haptics.c exports, so drv26xx_haptics.ko must be loaded first; the
# stock device's /proc/modules shows drv26xx_haptics with fsr_keypad as its
# holder, which is the same statement from the other side.
#
# No helper is started here. Patch 1058 leaves fsr_keypad's event_enable set,
# so the pads report as soon as the module is in.
#
# Two writes follow the insmod lines below, before the EPDC setprops. They
# program the piezo motor, and they have to come after the insmod: the sysdev
# attributes under /sys/devices/system/drv26xx_haptics/drv26xx_haptics0/ are
# created by add_sysfs_interfaces() in the driver's probe, and i2c_add_driver()
# runs that probe synchronously inside the insmod.
#
# drv26xx_haptics.c's probe() resets the chip and registers those attributes but
# never programs a waveform, so without the writes fsr_keypad's
# drv26xx_execute_wform_sequence(1) starts the sequencer at id 0 -- an empty
# waveform -- and the pads turn pages in silence.
#
# The program_fade value is all hexadecimal and ends with '|': the parser's
# trailing %n is only assigned when that literal '|' matches, and offset is an
# uninitialised local otherwise. Nothing else in this fragment carries a
# comment inside an action block; init has never been asked to parse one here.
on post-fs-data
    insmod /vendor/lib/modules/drv26xx_haptics.ko
    insmod /vendor/lib/modules/fsr_keypad.ko
    insmod /vendor/lib/modules/als_max44009.ko
RC
# The five EPDC values differ per preset, so they come from the shell rather
# than from inside the quoted heredoc above. They are written in post-fs-data
# on purpose: late-init triggers post-fs-data before early-boot and boot, and
# class_start core -- which is where SurfaceFlinger starts -- is in `on boot`,
# so the very first frame already uses this preset.
#
# The values are read back by gralloc/framebuffer.cpp:readPolicy() every 16
# presents (framebuffer.cpp:110-143), so they are hot-tunable as well; the
# point of writing them here is that a package carries its own preset and
# nothing has to be set by hand after an install.
$SUDO tee -a "$fragments" > /dev/null <<RC
    write /sys/devices/system/drv26xx_haptics/drv26xx_haptics0/program_fade $KV_HAPTIC_PROGRAM_FADE
    write /sys/devices/system/drv26xx_haptics/drv26xx_haptics0/gain_setting $KV_HAPTIC_GAIN
    setprop debug.pw3.epdc.direct_percent $EPDC_DIRECT_PERCENT
    setprop debug.pw3.epdc.move_percent $EPDC_MOVE_PERCENT
    setprop debug.pw3.epdc.page_percent $EPDC_PAGE_PERCENT
    setprop debug.pw3.epdc.settle_ms $EPDC_SETTLE_MS
    setprop debug.pw3.epdc.full_every $EPDC_FULL_EVERY
RC
# The two haptic writes are asserted here rather than trusted. An init line that
# lost its trailing '|' or picked up a space would fail silently on the device,
# where the only symptom is that the pads still do not buzz, so the whole line
# is matched as a fixed string: the indentation and the exact value both have to
# be what the driver's parser expects.
for expected in \
    "    write /sys/devices/system/drv26xx_haptics/drv26xx_haptics0/program_fade $KV_HAPTIC_PROGRAM_FADE" \
    "    write /sys/devices/system/drv26xx_haptics/drv26xx_haptics0/gain_setting $KV_HAPTIC_GAIN"; do
    if ! $SUDO grep -qxF "$expected" "$fragments"; then
        echo "init.kv.peripherals.rc does not carry the line:" >&2
        echo "  $expected" >&2
        exit 1
    fi
done
$SUDO tee -a "$fragments" > /dev/null <<'RC'

# CPU frequency, swap and two services this device has no use for.
#
# This block runs after init.pw3.rc's own sys.boot_completed=1 action, and that
# is not an accident of ordering by luck: init.pw3-main.rc imports
# /init.pw3.rc at line 9 and /vendor/etc/init at line 15, and Android's
# ActionManager executes the matching actions in parse order. So the governor
# switch to ondemand (init.pw3.rc:49-50) has already happened when these three
# tunables are written, and nothing after this block writes to the ondemand
# directory -- the only other sys.boot_completed=1 actions in the image are
# bootstat's exec and `start pw3-system-verify`, and init.pw3-main.rc's own
# block at line 696 only does `bootchart stop`.
#
# The path is /sys/devices/system/cpu/cpufreq/ondemand/, not
# .../cpu0/cpufreq/ondemand/: the governor's attributes are
# define_one_global_*() on cpufreq_global_kobject, and init.pw3.rc:50 writes
# io_is_busy to the same directory.
#
# up_threshold 60 is inside the driver's 11..100 window
# (cpufreq_ondemand.c:38-39, store_up_threshold returns -EINVAL outside it).
# sampling_down_factor 3 is inside 1..100000 (cpufreq_ondemand.c:34,
# store_sampling_down_factor). sampling_rate 25000 is above this machine's
# sampling_rate_min of 10000: the kernel computes it at CPUFREQ_GOV_START as
# max(MICRO_FREQUENCY_MIN_SAMPLE_RATE, MIN_LATENCY_MULTIPLIER * latency) with
# latency = cpuinfo.transition_latency / 1000 = 61035 / 1000 = 61 us, so
# max(10000, 100 * 61) = 10000, and CONFIG_NO_HZ=y with no nohz= on the
# command line is what makes MICRO_FREQUENCY_MIN_SAMPLE_RATE the base rather
# than MIN_SAMPLING_RATE_RATIO * jiffies_to_usecs(10). store_sampling_rate
# clamps with max(input, min_sampling_rate) and returns count, so it cannot
# refuse the write whatever the floor turns out to be on a given boot.
#
# up_threshold does not survive the first touch. The Lab126 override in
# cpufreq_ondemand.c:531 resets up_threshold to MICRO_FREQUENCY_UP_THRESHOLD
# (80) when the override's grace period expires, and the touch and key drivers
# call cpufreq_override() on every press. sampling_rate and
# sampling_down_factor are not touched by that path and do stick.
#
# swappiness 15: the reader's working set is page cache over a 512 MiB machine
# and the default of 60 pushes anonymous pages out earlier than this workload
# needs.
#
# cameraserver and cas-hal-1-0 are stopped here rather than in post-fs-data so
# the stop lands after class_start and the services have actually started.
# A Kindle Voyage has no camera and no CAS tuner. Nothing checks for either:
# pw3-init-check, pw3-system-verify and pw3-boot-report carry no camera string
# at all, and the only mention of cameraserver in an init rc is
# /etc/init/servicemanager.rc:13 `onrestart restart cameraserver`, which brings
# it back if servicemanager restarts and is not a failure. audioserver,
# audio-hal-2-0, android.process.media and webview_service are deliberately
# left alone: the first two carry the volume keys this port maps the pads to,
# the third does downloads and the book scan, and the fourth is the bookshop
# login page.
on property:sys.boot_completed=1
    write /sys/devices/system/cpu/cpufreq/ondemand/up_threshold 60
    write /sys/devices/system/cpu/cpufreq/ondemand/sampling_down_factor 3
    write /sys/devices/system/cpu/cpufreq/ondemand/sampling_rate 25000
    write /proc/sys/vm/swappiness 15
    stop cameraserver
    stop cas-hal-1-0
RC
$SUDO chown 0:0 "$fragments"
$SUDO chmod 0644 "$fragments"
printf '%s\n' "$fragments" >> "$WORK/injected-files.txt"

# Settings > About device. Two display fields and nothing else.
#
# The image's root IS /system, so the file is $mnt/build.prop and on the device
# it is /system/build.prop. There is no /vendor/build.prop in this image; the
# loop below looks for one anyway, so a future payload that carries the same
# two keys there is kept consistent instead of silently shadowing this one.
#
# Nothing in this port or in upstream gates on either key:
#   * boot/build_launcher.py:build_incremental() hashes the image against the
#     sha256 the payload manifest records for that same image -- produced by
#     scripts/make-kv-payload.py after this step -- and then reads
#     ro.build.version.incremental, which is not touched here.
#   * device/amazon/pw3/initcheck/InitCheck.cpp:283 only stat()s
#     /system/build.prop for existence, size and file type.
#   * tools/check-image-references.py:259 reads ro.build.type, and
#     tools/inspect-system-image.py:122 reads ro.build.type, ro.build.tags,
#     ro.debuggable, ro.secure, ro.adb.secure, ro.product.device and
#     ro.build.version.release. None of them is touched.
#   * the three binaries in the image, pw3-init-check, pw3-system-verify and
#     pw3-boot-report, carry no string for ro.product.model or
#     ro.build.display.id; pw3-boot-report carries ro.build.version.incremental
#     and pw3-init-check carries the path /system/build.prop and nothing else.
#
# The one place ro.product.model is read is init.pw3.usb.rc:38, which writes it
# to /sys/class/android_usb/android0/iProduct. That is the USB product string
# the host sees, and changing it is what "display field" means here.
#
# The file is rewritten in place: the inode is kept, so uid, gid, mode and both
# xattrs survive by construction rather than by being copied back. The mode is
# left exactly as the payload ships it -- 0600 root:root, not 0644 -- because
# widening a system file's permissions is not something this step was asked to
# do, and the assertion below fails if any of the four attributes moved.
$SUDO python3 - "$mnt" "$KV_PRODUCT_MODEL" "$KV_DISPLAY_ID" \
    "$WORK/build-prop-result.json" <<'PY'
import json
import os
import stat
import sys

mnt, model, display_id, out_path = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]

WANTED = {'ro.product.model': model, 'ro.build.display.id': display_id}
# Every one of these is read by something in this build or on the device, and
# none of them may move.
FORBIDDEN = (
    'ro.hardware', 'ro.product.device', 'ro.product.board', 'ro.product.name',
    'ro.build.product', 'ro.build.fingerprint', 'ro.build.description',
    'ro.build.version.incremental', 'ro.pw3.disable_starting_window',
    'ro.build.type', 'ro.build.tags', 'ro.debuggable', 'ro.secure',
    'ro.adb.secure', 'ro.build.version.release',
)


def xattr_raw(path, name):
    try:
        return os.getxattr(path, name)
    except OSError:
        return None


def xattr(path, name):
    """An xattr value as text, or None when the attribute is not there.

    os.getxattr() returns exactly the bytes the inode stores, and a
    security.selinux value is NUL-terminated both on disk and in the kernel's
    getsecurity path -- security_sid_to_context_core() reports
    strlen(context) + 1 -- so reading it in Python yields
    b'u:object_r:system_file:s0\\x00' and NOT b'u:object_r:system_file:s0'.
    A comparison against a literal that has no terminator can therefore never
    succeed, while a before/after comparison of two such reads still passes
    and hides it. The terminator is dropped here, in the single place the
    value is read, so every comparison in this script sees the same string.
    scripts/copy-selinux-label.py already strips it for the same reason.

    Only security.selinux is stripped. security.capability is a binary
    vfs_cap_data and is only ever compared against itself, so decoding it
    untouched keeps that comparison honest.
    """
    raw = xattr_raw(path, name)
    if raw is None:
        return None
    if name == 'security.selinux':
        raw = raw.rstrip(b'\0')
    return raw.decode('utf-8', 'replace')


report = {'files': [], 'ro.product.model': model, 'ro.build.display.id': display_id}
touched = 0
for relative in ('build.prop', 'vendor/build.prop'):
    path = os.path.join(mnt, relative)
    if not os.path.isfile(path):
        continue
    touched += 1
    before = os.stat(path)
    before_label_raw = xattr_raw(path, 'security.selinux')
    before_label = xattr(path, 'security.selinux')
    before_caps = xattr(path, 'security.capability')
    with open(path, 'rb') as handle:
        data = handle.read()
    if b'\r\n' in data:
        sys.exit('%s carries CRLF; refusing to rewrite it' % relative)
    if not data.endswith(b'\n'):
        sys.exit('%s does not end with a newline; refusing to rewrite it' % relative)
    lines = data.decode('utf-8').split('\n')
    seen = {}
    for index, line in enumerate(lines):
        if not line or line.startswith('#') or '=' not in line:
            continue
        seen.setdefault(line.split('=', 1)[0], []).append(index)
    problems = []
    for key in WANTED:
        if key not in seen:
            problems.append('%s has no %s' % (relative, key))
        elif len(seen[key]) != 1:
            problems.append('%s assigns %s %d times' % (relative, key, len(seen[key])))
    if problems:
        for line in problems:
            sys.stderr.write(line + '\n')
        sys.exit(1)
    # A `ro.` property keeps the value of its FIRST assignment
    # (property_service.cpp), so a second line would be dead weight and a
    # silent one. The keys are replaced, never appended.
    frozen_keys = [key for key in seen
                   if key in FORBIDDEN or key.startswith('ro.hardware.')]
    frozen = {key: [lines[i] for i in seen[key]] for key in frozen_keys}
    for key, value in WANTED.items():
        index = seen[key][0]
        lines[index] = '%s=%s' % (lines[index].split('=', 1)[0], value)
    new_data = '\n'.join(lines).encode('utf-8')
    with open(path, 'wb') as handle:
        handle.write(new_data)

    after = os.stat(path)
    after_label_raw = xattr_raw(path, 'security.selinux')
    after_label = xattr(path, 'security.selinux')
    after_caps = xattr(path, 'security.capability')
    read_back = {}
    for line in new_data.decode('utf-8').split('\n'):
        if '=' in line and not line.startswith('#'):
            key, value = line.split('=', 1)
            if key in WANTED:
                read_back[key] = value
    frozen_after = {}
    for line in new_data.decode('utf-8').split('\n'):
        if '=' in line and not line.startswith('#'):
            key, value = line.split('=', 1)
            if key in frozen_keys:
                frozen_after.setdefault(key, []).append(line)
    checks = {
        'inode_preserved': after.st_ino == before.st_ino,
        'mode_preserved': stat.S_IMODE(after.st_mode) == stat.S_IMODE(before.st_mode),
        'uid_preserved': after.st_uid == before.st_uid,
        'gid_preserved': after.st_gid == before.st_gid,
        'selinux_label_preserved': after_label == before_label,
        'capability_preserved': after_caps == before_caps,
        'no_crlf': b'\r\n' not in new_data,
        'ends_with_newline': new_data.endswith(b'\n'),
        'model_reads_back': read_back.get('ro.product.model') == model,
        'display_id_reads_back': read_back.get('ro.build.display.id') == display_id,
        'forbidden_untouched': frozen_after == frozen,
    }
    bad = [name for name, ok in checks.items() if not ok]
    if bad:
        for name in bad:
            sys.stderr.write('%s: %s failed\n' % (relative, name))
        # The raw bytes, not the decoded text: a label that differs only by a
        # terminator, by a stray space or by its case is invisible in a plain
        # print and obvious in a repr.
        sys.stderr.write('%s: security.selinux before=%r after=%r\n'
                         % (relative, before_label_raw, after_label_raw))
        sys.stderr.write('%s: mode=%04o uid=%d gid=%d inode=%d->%d bytes=%d->%d\n'
                         % (relative, stat.S_IMODE(after.st_mode), after.st_uid,
                            after.st_gid, before.st_ino, after.st_ino,
                            before.st_size, after.st_size))
        sys.exit(1)
    report['files'].append({
        'path': '/' + relative,
        'device_path': '/system/' + relative if relative == 'build.prop'
                       else '/system/vendor/' + relative[len('vendor/'):],
        'bytes_before': before.st_size,
        'bytes_after': after.st_size,
        'mode': '%04o' % stat.S_IMODE(after.st_mode),
        'uid': after.st_uid,
        'gid': after.st_gid,
        'selinux_label': after_label,
        'read_back': read_back,
        'checks': checks,
    })
    print('  %s: ro.product.model=%r ro.build.display.id=%r mode=%04o label=%s'
          % (relative, read_back.get('ro.product.model'),
             read_back.get('ro.build.display.id'), stat.S_IMODE(after.st_mode), after_label))

if touched == 0:
    sys.exit('the image has no build.prop at all')
report['files_touched'] = touched
with open(out_path, 'w', encoding='utf-8') as handle:
    handle.write(json.dumps(report, indent=2, ensure_ascii=False) + '\n')
PY
# build.prop is deliberately NOT added to injected-files.txt. That list is the
# files this step created, and step [7/8] runs copy-selinux-label.py over it;
# build.prop already carries u:object_r:system_file:s0 and the block above
# asserted the label did not move.

# The VoyagerOS sleep picture, written over the upstream one in place.
#
# /system/usr/share/pw3/sleep-zh.pgm and sleep-en.pgm are the two files
# framebuffer.cpp's opsSleep() opens; which one it picks depends on
# persist.sys.locale (ro.product.locale when that is empty) and a
# strncmp(locale, "zh", 2), so both are replaced -- otherwise a non-Chinese
# locale would still show the upstream picture. sleep-glyphs.pgm and
# sleep-glyphs.txt are the strip the "Asleep since ..." line is drawn from and
# are left exactly as they are.
#
# In place, with the inode kept: mode 0644, uid 0, gid 0 and the
# security.selinux xattr all live in the ext4 inode, and a file that replaced
# this one would have to be relabelled by hand. The picture is deliberately NOT
# added to injected-files.txt for the same reason build.prop is not: step [7/8]
# runs copy-selinux-label.py over that list and would overwrite the label.
$SUDO python3 - "$mnt" "$SLEEP_PICTURE" "$SLEEP_WIDTH" "$SLEEP_HEIGHT" \
    "$WORK/sleep-picture-result.json" <<'PY'
import hashlib
import json
import os
import stat
import sys

mnt, source = sys.argv[1], sys.argv[2]
width, height = int(sys.argv[3]), int(sys.argv[4])
out_path = sys.argv[5]

header = b'P5\n%d %d\n255\n' % (width, height)
want_bytes = len(header) + width * height
with open(source, 'rb') as handle:
    data = handle.read()
if data[:len(header)] != header or len(data) != want_bytes:
    sys.exit('the sleep picture changed since it was validated; refusing to '
             'write it into the image')

TARGETS = ('usr/share/pw3/sleep-zh.pgm', 'usr/share/pw3/sleep-en.pgm')
UNTOUCHED = ('usr/share/pw3/sleep-glyphs.pgm', 'usr/share/pw3/sleep-glyphs.txt')
EXPECTED_MODE = 0o644
EXPECTED_LABEL = 'u:object_r:system_file:s0'


def xattr_raw(path, name):
    try:
        return os.getxattr(path, name)
    except OSError:
        return None


def xattr(path, name):
    """An xattr value as text, or None when the attribute is not there.

    This is deliberately the SAME function, byte for byte, as the one the
    build.prop block above uses. os.getxattr() returns exactly the bytes the
    inode stores, and a security.selinux value is NUL-terminated both on disk
    and in the kernel's getsecurity path -- security_sid_to_context_core()
    reports strlen(context) + 1 -- so reading it in Python yields
    b'u:object_r:system_file:s0\\x00' and NOT b'u:object_r:system_file:s0'.

    That is why run #21 failed here and not in the build.prop block: this
    block compares the label against the literal EXPECTED_LABEL, which has no
    terminator, while the build.prop block only compares one read against
    another -- and two NUL-terminated reads are equal to each other. The
    terminator is dropped here, in the single place the value is read, so both
    kinds of comparison see the same string. scripts/copy-selinux-label.py
    already strips it for the same reason.

    Only security.selinux is stripped. security.capability is a binary
    vfs_cap_data and is only ever compared against itself, so decoding it
    untouched keeps that comparison honest.
    """
    raw = xattr_raw(path, name)
    if raw is None:
        return None
    if name == 'security.selinux':
        raw = raw.rstrip(b'\0')
    return raw.decode('utf-8', 'replace')


def digest(path):
    h = hashlib.sha256()
    with open(path, 'rb') as handle:
        for block in iter(lambda: handle.read(1 << 22), b''):
            h.update(block)
    return h.hexdigest()


# The glyph strip is hashed before anything is written, so "left untouched" is
# a measurement rather than an assertion of intent.
untouched_before = {}
for relative in UNTOUCHED:
    path = os.path.join(mnt, relative)
    if not os.path.isfile(path):
        sys.exit('the image has no /%s; opsSleep() would lose its glyph strip'
                 % relative)
    untouched_before[relative] = digest(path)

report = {
    'source': {
        'path': source,
        'bytes': len(data),
        'sha256': hashlib.sha256(data).hexdigest(),
        'header': header.decode('ascii'),
        'width': width,
        'height': height,
    },
    'targets': [],
    'untouched': [],
}

for relative in TARGETS:
    path = os.path.join(mnt, relative)
    if not os.path.isfile(path):
        sys.exit('the image has no /%s; this is not the upstream payload' % relative)
    before = os.stat(path)
    before_label_raw = xattr_raw(path, 'security.selinux')
    before_label = xattr(path, 'security.selinux')
    before_sha = digest(path)
    # r+b, never a new file: the inode, and with it the mode, uid, gid and
    # every xattr, is the one the payload shipped.
    with open(path, 'r+b') as handle:
        handle.write(data)
        handle.truncate(len(data))
    after = os.stat(path)
    after_label_raw = xattr_raw(path, 'security.selinux')
    after_label = xattr(path, 'security.selinux')
    with open(path, 'rb') as handle:
        written = handle.read()
    checks = {
        'inode_preserved': after.st_ino == before.st_ino,
        'mode_preserved': stat.S_IMODE(after.st_mode) == stat.S_IMODE(before.st_mode),
        'uid_preserved': after.st_uid == before.st_uid,
        'gid_preserved': after.st_gid == before.st_gid,
        'selinux_label_preserved': after_label == before_label,
        'bytes_are_expected': after.st_size == want_bytes,
        'content_is_the_source': written == data,
        'mode_is_0644': stat.S_IMODE(after.st_mode) == EXPECTED_MODE,
        'uid_is_root': after.st_uid == 0,
        'gid_is_root': after.st_gid == 0,
        'label_is_system_file': after_label == EXPECTED_LABEL,
    }
    bad = [name for name, ok in checks.items() if not ok]
    if bad:
        for name in bad:
            sys.stderr.write('%s: %s failed\n' % (relative, name))
        # The raw bytes, not the decoded text: a label that differs only by a
        # terminator, by a stray space or by its case is invisible in a plain
        # print and obvious in a repr. run #21 aborted here with nothing but
        # "label_is_system_file failed", which named the check and said
        # nothing about the value that did not match.
        sys.stderr.write('%s: security.selinux before=%r after=%r, expected %r\n'
                         % (relative, before_label_raw, after_label_raw,
                            EXPECTED_LABEL))
        sys.stderr.write('%s: mode=%04o uid=%d gid=%d inode=%d->%d bytes=%d->%d\n'
                         % (relative, stat.S_IMODE(after.st_mode), after.st_uid,
                            after.st_gid, before.st_ino, after.st_ino,
                            before.st_size, after.st_size))
        sys.exit(1)
    report['targets'].append({
        'path': '/' + relative,
        'device_path': '/system/' + relative,
        'bytes': after.st_size,
        'sha256': hashlib.sha256(written).hexdigest(),
        'sha256_before': before_sha,
        'bytes_before': before.st_size,
        'mode': '%04o' % stat.S_IMODE(after.st_mode),
        'uid': after.st_uid,
        'gid': after.st_gid,
        'selinux_label': after_label,
        'inode': after.st_ino,
        'checks': checks,
    })
    print('  /%s: %d bytes, mode %04o, %s, label %s'
          % (relative, after.st_size, stat.S_IMODE(after.st_mode),
             hashlib.sha256(written).hexdigest()[:16], after_label))

for relative in UNTOUCHED:
    path = os.path.join(mnt, relative)
    after_sha = digest(path)
    if after_sha != untouched_before[relative]:
        sys.exit('/%s changed while the sleep picture was written' % relative)
    report['untouched'].append({
        'path': '/' + relative,
        'device_path': '/system/' + relative,
        'bytes': os.stat(path).st_size,
        'sha256': after_sha,
        'unchanged': True,
    })

with open(out_path, 'w', encoding='utf-8') as handle:
    handle.write(json.dumps(report, indent=2, ensure_ascii=False) + '\n')
PY

echo "[7/8] the new files must carry labels"
# Every file this step created has to end up with a security.selinux xattr. A
# file without one is labelled by the policy default at runtime, which for a
# module is the wrong domain.
$SUDO python3 "$here/copy-selinux-label.py" "$WORK/injected-files.txt"

missing_labels=0
# A listing line is PATH, or PATH <TAB> REFERENCE for the one file whose label
# comes from another directory. Only the path is checked here.
tab=$(printf '\t')
while IFS="$tab" read -r created _reference; do
    [ -n "$created" ] || continue
    if ! $SUDO getfattr -n security.selinux --only-values "$created" > /dev/null 2>&1; then
        echo "  no security.selinux on $created" >&2
        missing_labels=$((missing_labels + 1))
    fi
done < "$WORK/injected-files.txt"
if [ "$missing_labels" != 0 ]; then
    echo "$missing_labels injected file(s) carry no SELinux label" >&2
    exit 1
fi
echo "  every injected file is labelled"

echo "[8/8] unmounting, verifying, recompressing"
cleanup
trap - EXIT

# e2fsck -fn is a read-only check. It must report no errors: the image was
# written in place, so a structural problem introduced here would only show up
# on the device, after a flash. The log goes under $OUT so the workflow's
# "Upload build logs" step collects it.
if ! $SUDO e2fsck -fn "$raw" > "$OUT/e2fsck.log" 2>&1; then
    echo "e2fsck reported errors; see $OUT/e2fsck.log" >&2
    tail -n 80 "$OUT/e2fsck.log" >&2
    exit 1
fi
if ! grep -qE ':[[:space:]]+(clean,[[:space:]]+)?[0-9]+/[0-9]+[[:space:]]+files' \
        "$OUT/e2fsck.log"; then
    echo "e2fsck did not produce a file count; the check did not run" >&2
    echo "--- last 80 lines of $OUT/e2fsck.log ---" >&2
    tail -n 80 "$OUT/e2fsck.log" >&2 || true
    echo "--- end of $OUT/e2fsck.log ---" >&2
    exit 1
fi
# The file count is read out of the summary e2fsck prints last. The old
# pattern, '^[^ ]*:[0-9]+/[0-9]+ files', required the count to follow the
# colon with no space at all, and e2fsck always writes one -- both of its
# summary formats start the line with "%s: ":
#
#     "%s: %u/%u files (%0d.%d%% non-contiguous), %llu/%llu blocks"   show_stats
#     "%s: clean, %u/%u files, %llu/%llu blocks"                   check_if_skip
#
# So the check never matched and reported that e2fsck produced no count, on
# an image it had just checked cleanly. The pattern below accepts the space,
# the optional "clean, " that the second format puts between the colon and
# the count, and a device name containing spaces, because the name is
# whatever path was passed in and nothing in it needs to be anchored.
after_bytes=$(stat -c %s "$raw")
if [ "$after_bytes" != "$SYSTEM_BYTES" ]; then
    echo "the image is $after_bytes bytes after injection, not $SYSTEM_BYTES" >&2
    exit 1
fi
echo "  e2fsck -fn: 0 errors; the image is still exactly $SYSTEM_BYTES bytes"

result="$ARTIFACTS/voyageros-system-kv-5.13.6.img.zst"
# Level 19 with the default 8 MiB window, which is what build_payload.py uses
# and what the device-side unpacker accepts.
zstd -q -19 -T0 -o "$result" "$raw"
# The window check reads the frame headers out of the file itself rather than
# parsing `zstd -lv`. Two reasons, both from the 1.4.8 source:
#
#   1. `zstd -lv` prints one "Window Size: %.2f %2s (%llu B)" line per FILE,
#      and inside FIO_analyzeFrames() it does `info->windowSize =
#      header.windowSize;` once per frame with no comparison against the
#      previous value. A multi-frame file therefore reports the LAST frame's
#      window and nothing else. A payload whose first frame needed 16 MiB and
#      whose last needed 8 would pass a check that only ever read the last one.
#   2. The line `sed` matched, `.*Window Size: .*(\([0-9]*\) B).*`, has `.*`
#      on both sides, so it is greedy across the whole buffer zstd writes: a
#      file whose path or any other output contained the same shape could
#      capture the wrong number, and any second match would turn $window into
#      a two-line string, which `[ "$window" -gt ... ]` rejects as an integer
#      expression error rather than a window problem.
#
# Reading the headers gives the maximum window across every frame, and a
# frame that cannot be parsed is an error rather than a silently skipped check.
window=$(python3 - "$result" <<'PY'
import struct, sys

ZSTD_MAGIC = 0xFD2FB528
SKIPPABLE = 0x184D2A50          # 0x184D2A50 .. 0x184D2A5F
LIMIT = 8 << 20

def frame_windows(path):
    """Every window size the zstd frames in `path` ask for, in order."""
    windows = []
    with open(path, 'rb') as f:
        while True:
            head = f.read(4)
            if len(head) < 4:
                if head:
                    sys.exit('trailing bytes after the last zstd frame')
                break
            magic = struct.unpack('<I', head)[0]
            if SKIPPABLE <= magic <= SKIPPABLE + 0xF:
                size = struct.unpack('<I', f.read(4))[0]
                f.seek(size, 1)
                continue
            if magic != ZSTD_MAGIC:
                sys.exit('not a zstd frame at this offset: magic %08x' % magic)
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
            # The frame content size is needed only for a single-segment frame,
            # where it is what the window has to hold.
            fcs_size = (0, 2, 4, 8)[fcs_flag]
            if fcs_flag == 0 and single_segment:
                fcs_size = 1
            if single_segment:
                raw = f.read(fcs_size)
                if len(raw) != fcs_size:
                    sys.exit('truncated frame content size')
                value = 0
                for byte in raw:
                    value = (value << 8) | byte
                if fcs_size == 2:
                    value += 256
                windows.append(value)
            else:
                f.seek(fcs_size, 1)
            # Skip the blocks: a 3-byte header each, then a body whose length
            # the header gives, until the last block is marked.
            while True:
                block_header = f.read(3)
                if len(block_header) != 3:
                    sys.exit('truncated block header')
                word = int.from_bytes(block_header, 'little')
                last = word & 1
                block_type = (word >> 1) & 0x03
                block_size = word >> 3
                if block_type == 1:                 # RLE: one byte of content
                    f.seek(1, 1)
                elif block_type == 3:
                    sys.exit('reserved block type in a zstd frame')
                else:
                    f.seek(block_size, 1)
                if last:
                    break
            if descriptor & 0x04:                   # content checksum
                f.seek(4, 1)
    return windows

windows = frame_windows(sys.argv[1])
if not windows:
    sys.exit('no zstd frame found in ' + sys.argv[1])
print(max(windows))
PY
)
if [ -z "$window" ]; then
    echo "could not read a window size out of $result" >&2
    exit 1
fi
if [ "$window" -gt 8388608 ]; then
    echo "the recompressed payload needs a $window byte window; the unpacker accepts 8 MiB" >&2
    exit 1
fi
echo "  the payload's largest frame window is $window bytes, within the 8 MiB the unpacker accepts"

python3 - "$ARTIFACTS" "$result" "$raw" "$injected" "$KERNEL_RELEASE" "$free_bytes" \
    "$KV_EPDC_PRESET" "$EPDC_DIRECT_PERCENT" "$EPDC_MOVE_PERCENT" "$EPDC_PAGE_PERCENT" \
    "$EPDC_SETTLE_MS" "$EPDC_FULL_EVERY" "$KV_PRODUCT_MODEL" "$KV_DISPLAY_ID" \
    "$WORK/build-prop-result.json" "$KV_HAPTIC_PROGRAM_FADE" "$KV_HAPTIC_GAIN" \
    "$WORK/sleep-picture-result.json" <<'PY'
import hashlib, json, sys
from pathlib import Path

artifacts, result, raw = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
injected, release, free_before = int(sys.argv[4]), sys.argv[5], int(sys.argv[6])
preset = sys.argv[7]
epdc = {
    'direct_percent': int(sys.argv[8]),
    'move_percent': int(sys.argv[9]),
    'page_percent': int(sys.argv[10]),
    'settle_ms': int(sys.argv[11]),
    'full_every': int(sys.argv[12]),
}
model, display_id = sys.argv[13], sys.argv[14]
build_prop = json.loads(Path(sys.argv[15]).read_text(encoding='utf-8'))
haptic_program_fade, haptic_gain = sys.argv[16], sys.argv[17]
sleep_picture = json.loads(Path(sys.argv[18]).read_text(encoding='utf-8'))

def sha_file(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for block in iter(lambda: f.read(1 << 22), b''):
            h.update(block)
    return h.hexdigest()

# The preset and the two About-device fields are what tell three packages
# built from one kernel apart, so they are asserted here as well as recorded:
# a receipt that named one preset while the image carried another would be the
# one mistake this step exists to prevent.
if build_prop.get('ro.product.model') != model:
    sys.exit('the build.prop report names model %r, this build is %r'
             % (build_prop.get('ro.product.model'), model))
if build_prop.get('ro.build.display.id') != display_id:
    sys.exit('the build.prop report names display id %r, this build is %r'
             % (build_prop.get('ro.build.display.id'), display_id))
for entry in build_prop['files']:
    read_back = entry['read_back']
    if read_back.get('ro.product.model') != model:
        sys.exit('%s reads back ro.product.model=%r' % (entry['path'], read_back.get('ro.product.model')))
    if read_back.get('ro.build.display.id') != display_id:
        sys.exit('%s reads back ro.build.display.id=%r'
                 % (entry['path'], read_back.get('ro.build.display.id')))

# The two sleep pictures must be the one asset, byte for byte, with the mode
# and the label the payload shipped. The packaging step re-reads this, so a
# picture that did not land is caught before a package is named for it.
source = sleep_picture.get('source') or {}
targets = sleep_picture.get('targets') or []
if len(targets) != 2:
    sys.exit('the sleep picture report describes %d file(s), not the two '
             'opsSleep() opens' % len(targets))
if not source.get('sha256'):
    sys.exit('the sleep picture report carries no digest for the asset')
for entry in targets:
    if entry.get('bytes') != source.get('bytes'):
        sys.exit('%s is %r bytes and the asset is %r'
                 % (entry.get('path'), entry.get('bytes'), source.get('bytes')))
    if entry.get('sha256') != source.get('sha256'):
        sys.exit('%s does not hash to the asset' % entry.get('path'))
    if entry.get('mode') != '0644':
        sys.exit('%s is mode %r, not 0644' % (entry.get('path'), entry.get('mode')))
    if entry.get('selinux_label') != 'u:object_r:system_file:s0':
        sys.exit('%s carries the label %r'
                 % (entry.get('path'), entry.get('selinux_label')))
    if not all((entry.get('checks') or {}).values()):
        sys.exit('%s did not pass its own checks: %r'
                 % (entry.get('path'), entry.get('checks')))
for entry in sleep_picture.get('untouched') or []:
    if entry.get('unchanged') is not True:
        sys.exit('%s is not recorded as untouched' % entry.get('path'))

# The haptic values are constants here and literals in the init fragment; the
# fragment itself was grepped for both whole lines before the image was
# unmounted, so this only has to catch a value that cannot be parsed -- or one
# the chip would read as an endless buzz.
if not haptic_program_fade.endswith('|'):
    sys.exit('the program_fade value does not end with "|": %r'
             % haptic_program_fade)
fade_fields = haptic_program_fade.split('|')
if len(fade_fields) < 5 or fade_fields[-1] != '':
    sys.exit('the program_fade value is not a "|"-terminated field list: %r'
             % haptic_program_fade)
if any(not field or any(c not in '0123456789abcdefABCDEF' for c in field)
       for field in fade_fields[:-1]):
    sys.exit('the program_fade value carries a non-hexadecimal field: %r'
             % haptic_program_fade)
fade_repeat, fade_effects = int(fade_fields[1], 16), int(fade_fields[2], 16)
if fade_repeat == 0:
    sys.exit('the program_fade REPEAT field is 0, which the DRV2667 plays in an '
             'infinite loop until GO is cleared: %r' % haptic_program_fade)
if len(fade_fields) - 4 != 4 * fade_effects:
    sys.exit('the program_fade value declares %d effect(s) and carries %d '
             'effect field(s): %r'
             % (fade_effects, len(fade_fields) - 4, haptic_program_fade))

packed = result.read_bytes()
receipt = {
    'schema': 'kv-readom-phase2-system-image-v5',
    'upstream_payload_sha256': '497fc91910211839f83d1bff711ad05325fb6ad2778bcdd973feba58f054fc1f',
    'upstream_payload_bytes': 190831781,
    'kernel_release': release,
    'image_resized': False,
    'raw': {'path': str(raw), 'bytes': raw.stat().st_size, 'sha256': sha_file(raw)},
    'free_bytes_before_injection': free_before,
    'modules_injected': injected,
    'module_directory': '/vendor/lib/modules',
    'keylayout': '/usr/keylayout/fsr_keypad.kl',
    'keylayout_codes': {'115': 'VOLUME_UP', '114': 'VOLUME_DOWN'},
    'peripheral_fragment': '/vendor/etc/init/init.kv.peripherals.rc',
    'peripheral_helper': None,
    'peripheral_helper_why':
        'patch 1058 leaves fsr_keypad event_enable set, so no helper opens '
        '/dev/keypad and no init service starts one',
    'module_order': ['drv26xx_haptics.ko', 'fsr_keypad.ko', 'als_max44009.ko'],
    'module_trigger': 'post-fs-data',
    'haptic_waveform': {
        'node': '/sys/devices/system/drv26xx_haptics/drv26xx_haptics0',
        'program_fade': haptic_program_fade,
        'gain_setting': haptic_gain,
        'repeat_count': fade_repeat,
        'num_effects': fade_effects,
        'trigger': 'post-fs-data',
        'why': 'drv26xx_haptics.c probe() never programs a waveform, so '
               'waveform 1 ram_index stays 0 and fsr_keypad triggers an empty '
               'sequence; the pads turn pages in silence without these two '
               'writes',
        'repeat_why': 'the repeat count is byte 5 of the Page 1 header and a 0 '
                      'there is an infinite loop on the DRV2667 (SLOS751E '
                      '7.5.3.2), so it is 1: play once per press',
    },
    'sleep_picture': sleep_picture,
    'epdc_preset': preset,
    'epdc_properties': epdc,
    'epdc_trigger': 'post-fs-data',
    'boot_completed_tunables': {
        'trigger': 'sys.boot_completed=1',
        'ondemand_directory': '/sys/devices/system/cpu/cpufreq/ondemand',
        'up_threshold': 60,
        'sampling_down_factor': 3,
        'sampling_rate': 25000,
        'swappiness': 15,
        'stopped_services': ['cameraserver', 'cas-hal-1-0'],
    },
    'about_device': {
        'ro.product.model': model,
        'ro.build.display.id': display_id,
        'build_prop': build_prop,
    },
    'xattrs_preserved': ['uid', 'gid', 'mode', 'security.capability', 'security.selinux'],
    'selinux_labels_aligned': True,
    'e2fsck_fn_errors': 0,
    'output': {'name': result.name, 'bytes': len(packed),
               'sha256': hashlib.sha256(packed).hexdigest()},
    'device_flashing_performed': False,
}
(artifacts / 'system-image-result.json').write_text(json.dumps(receipt, indent=2) + '\n')
print(json.dumps({'output': receipt['output'], 'epdc_preset': preset,
                  'epdc_properties': epdc,
                  'ro.product.model': model, 'ro.build.display.id': display_id,
                  'haptic_program_fade': haptic_program_fade,
                  'haptic_gain_setting': haptic_gain,
                  'sleep_picture_sha256': source.get('sha256'),
                  'sleep_picture_bytes': source.get('bytes')},
                 indent=2))
PY

echo "KV system image complete: $result"
