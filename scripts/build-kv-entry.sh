#!/usr/bin/env bash
# Build the KV entry: the file the person copies into documents/ and taps.
#
# It is called VoyagerOS.sh. The Kindle library only offers a `.sh` file it
# recognises and the sh_integration hook keys on the extension, so the name
# keeps the extension and changes the stem. Renaming is safe because
# boot/build_launcher.py derives the launcher template's SELF= line from
# --name and then asserts that the head points at exactly that name
# (build_launcher.py:482-497): an entry shipped under another file name would
# fail at `[ -f "$SELF" ]` on every tap, so the assertion is what keeps the
# name and the path from drifting apart.
#
# The .zst name follows the same rule. install.c looks for
# documents/<rel->payload_name>, and payload_name is compiled from the
# manifest's files.system.name -- which is the name of the file this run
# actually wrote. Nothing hard-codes either name, so both are free to change
# as long as the manifest and the file on disk agree, which
# make-kv-payload.py guarantees by copying $SYSTEM_PACKAGE into the payload
# directory and describing that very file.
#
# What changes is what the file may do. Upstream's entry carries two download
# origins, the website's and GitHub's, and tries them in turn; both serve the
# PW3 payload. The KV entry is built with none, so the installer has nothing
# to fall back to and uses the offline package this run produced. That is
# patch 0001 (the origin becomes optional) plus patch 0002 (the installer
# refuses to download when there is no origin, instead of dereferencing a NULL
# payload_urls[0]).
#
# The other patches are what lets the upstream build run here at all:
#
#   0003  build_entry.py    the KV profile, and --release-url no longer required
#   0004  render_screens.py the build-VM host guard
#   0005  build_module.py   the build-VM host guard, HOSTCC/HOSTCFLAGS, and a
#                           failed module build that prints the tail of make's
#                           own log instead of raising a bare CalledProcessError
#   0006  derive_kernel_footprint.py  the build-VM host guard
#   0007  devicedata.c      the KV device profile: this is the gate that makes
#                           the entry refuse anything but a Kindle Voyage on
#                           stock firmware 5.13.6
#   0008  helper.c, stage.c, devicedata.c
#                           the other two places the stock kernel is named, which
#                           patch 0007 does not reach: the helper's own
#                           stock_profile check and the handoff module's
#                           module_init, plus the PW3 profile that is no longer
#                           referenced and would otherwise stay in the bytes
#   0009  build_launcher.py tarfile extraction filters are not in every python3
#   0010  devicedata.c      dd_envelope compares what the driver compares
#   0011  helper.c          the Voyage 5.13.6 eips and init identities
#   0012  launcher-template.sh  the same eips identity in the fallback line
#   0013  build_entry.py    the restore program is compiled for this port's
#                           Android release. handoff-init/pw3-handoff-init.c
#                           refuses every kernel whose uname().release is not
#                           KERNEL_RELEASE, and its own default is the
#                           Paperwhite 3 one; left alone the program skips its
#                           whole handoff on a Voyage and the device boots with
#                           the panel in the state the suspend left it.
#
# Everything the entry is assembled from is produced here:
#
#   the payload manifest and the two packed images   scripts/make-kv-payload.py
#   the E101 screens                                 installer/screens/render_screens.py
#   the CA bundle and the zstd release               source-lock.json, by SHA-256
#   the export ramdisk                               scripts/extract-upstream-ramdisk.py
#
# The ramdisk is the one input this repository cannot build: the readom v0.1.0
# release publishes the system image and the entry, not a ramdisk, and
# build_entry.py cannot run without one. It is recovered from the published
# entry and checked with the upstream project's own pack.verify_ramdisk().
#
# Runs on a Linux host. It never touches a Kindle and names no block device.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)

WORK=${WORK:-$repo/build}
OUT=${OUT:-$repo/out}
ARTIFACTS=${ARTIFACTS:-$OUT/artifacts}
PORT=${PORT:-$repo/upstream_readom}
CACHE=${CACHE:-$repo/build/upstream-cache}
PROFILE=${PROFILE:-$repo/handoff_compile_check/voyage-5.13.6.json}
SYSTEM_RAW=${SYSTEM_RAW:-$WORK/kv-system.raw.img}
SYSTEM_PACKAGE=${SYSTEM_PACKAGE:-$ARTIFACTS/voyageros-system-kv-5.13.6.img.zst}
ENTRY_NAME=${ENTRY_NAME:-VoyagerOS.sh}
ENTRY_TITLE=${ENTRY_TITLE:-VoyagerOS}
PAYLOAD_VERSION=${PAYLOAD_VERSION:-kv-5.13.6}
DATA_FORMAT=${DATA_FORMAT:-1}
SYSTEM_PATH=${SYSTEM_PATH:-android/system.img}

# The published entry the export ramdisk is recovered from. Both values are the
# ones the upstream release publishes in its own SHA256SUMS.
UPSTREAM_ENTRY_URL=${UPSTREAM_ENTRY_URL:-https://github.com/hbyxabc/readom/releases/download/v0.1.0/Readom.sh}
UPSTREAM_ENTRY_SHA=${UPSTREAM_ENTRY_SHA:-20a7f7e86860ccdb35d05cadf9d7e15e8c3204e952bebff94c828e28401c8ac1}
UPSTREAM_ENTRY_BYTES=${UPSTREAM_ENTRY_BYTES:-7828380}

# The kernel's own host tools were built with these, and build_module.py hands
# them to make as command-line variables (patch 0005). They are the same
# defaults scripts/build_all_kv.sh uses.
HOSTCC=${HOSTCC:-gcc}
HOSTCFLAGS=${HOSTCFLAGS:--Wall -Wmissing-prototypes -Wstrict-prototypes -O2 -fomit-frame-pointer -fcommon -Wno-error}

if [ "$(uname -s)" != Linux ]; then
    echo "A case-sensitive Linux filesystem is required (not Windows NTFS)." >&2
    exit 1
fi

require_grep() {
    _file="$1"
    _pattern="$2"
    _what="$3"
    if ! grep -qF -- "$_pattern" "$_file"; then
        echo "$_what" >&2
        exit 1
    fi
}

require_absent() {
    _file="$1"
    _pattern="$2"
    _what="$3"
    if grep -qF -- "$_pattern" "$_file"; then
        echo "$_what" >&2
        exit 1
    fi
}

echo "[entry 1/8] what the entry build needs from the earlier steps"
for required in \
    "$ARTIFACTS/zImage" \
    "$ARTIFACTS/kernel.release" \
    "$ARTIFACTS/modules.tar.gz" \
    "$ARTIFACTS/pw3-testfile-init" \
    "$SYSTEM_RAW" \
    "$SYSTEM_PACKAGE" \
    "$PROFILE" \
    "$PORT/source-lock.json"
do
    if [ ! -f "$required" ]; then
        echo "missing input: $required" >&2
        exit 1
    fi
done
# The build-VM paths the upstream boot scripts open by absolute path. They are
# made by scripts/ensure-arm-musl.sh, which build-preinit.sh has already run;
# this is the safety net for a run where it was skipped.
#
# The specs file is checked alongside the wrapper. A wrapper that exists without
# the file it names compiles nothing, and the failure it produces -- "cannot
# read spec file" -- points at this path rather than at the step that should
# have built it, so it is cheaper to notice here.
if [ ! -x /home/builder/toolchains/musl-arm/bin/musl-gcc ] \
   || [ ! -f /home/builder/toolchains/musl-arm/lib/musl-gcc.specs ] \
   || [ ! -e /home/builder/toolchains/aosp-arm-gcc49/bin/arm-linux-androideabi-nm ] \
   || [ ! -e /home/builder/pw3-build/linux-android-core ] \
   || [ ! -e /home/builder/pw3-build/linux-stock ] \
   || [ ! -e /mnt/build-share/android-core-kernel ]; then
    bash "$here/ensure-arm-musl.sh"
fi
for required in \
    /home/builder/toolchains/musl-arm/bin/musl-gcc \
    /home/builder/toolchains/musl-arm/lib/musl-gcc.specs \
    /home/builder/toolchains/aosp-arm-gcc49/bin/arm-linux-androideabi-readelf \
    /home/builder/toolchains/aosp-arm-gcc49/bin/arm-linux-androideabi-nm \
    /home/builder/toolchains/aosp-arm-gcc49/bin/arm-linux-androideabi-objdump \
    /home/builder/toolchains/aosp-arm-gcc49/bin/arm-linux-androideabi-strip \
    /home/builder/toolchains/aosp-arm-gcc49/bin/arm-linux-androidkernel-gcc \
    /home/builder/pw3-entry \
    /home/builder/pw3-boot-module \
    /home/builder/pw3-build/linux-android-core \
    /home/builder/pw3-build/out-android-core \
    /home/builder/pw3-build/linux-stock \
    /home/builder/pw3-build/out-stock \
    /mnt/build-share/android-core-kernel
do
    if [ ! -e "$required" ]; then
        echo "the build-VM path $required is not there; scripts/ensure-arm-musl.sh did not create it" >&2
        exit 1
    fi
done
# The one binutils tool this step runs itself. It is the path the loop above
# already asserted, and it is the first candidate scripts/build_all_kv.sh's
# resolve_tool() tries, so both steps audit with the same readelf. The loop
# checks -e; check-module-relocations.py executes it, so -x is what has to hold
# here -- a non-executable file would otherwise surface as a Python
# PermissionError from inside a subprocess, naming neither the tool nor this step.
readelf=/home/builder/toolchains/aosp-arm-gcc49/bin/arm-linux-androideabi-readelf
if [ ! -x "$readelf" ]; then
    echo "$readelf is not executable; it cannot audit the entry's module" >&2
    exit 1
fi

echo "[entry 2/8] staging the readom tree and applying the KV patches"
stage="$WORK/entry"
rm -rf "$stage"
mkdir -p "$OUT" "$stage"
# The whole work tree, .git aside. This step used to copy the five directories
# and the one file the earlier steps happened to need and nothing else: 98 of
# the tree's 954 files. Whatever was not on that list was simply not there, and
# the step that read it stopped hours later with a FileNotFoundError naming the
# file and not the reason it was missing -- build_launcher.py:224 reads
# device/amazon/pw3/initcheck/BootReport.cpp, the sampler's property limit, and
# that directory was not on the list. A whitelist cannot be kept complete: the
# next step that reads something new fails the same way. So the tree is copied
# as it stands, and what is checked below is that the copy is whole.
#
# .git is the one thing left out. git apply below runs with a ceiling that
# stops it discovering this repository's own checkout, and a copied .git would
# be a second repository inside that ceiling.
tar -C "$PORT" --exclude=./.git -cf - . | tar -C "$stage" --no-same-owner -xpf -
if [ -e "$stage/.git" ]; then
    echo "the staged tree carries .git, which must not be copied" >&2
    exit 1
fi
# A partial extract would be the failure this step used to have, only silent.
staged_files=$(cd "$stage" && find . -type f | wc -l | tr -d '[:space:]')
source_files=$(cd "$PORT" && find . -path ./.git -prune -o -type f -print | wc -l | tr -d '[:space:]')
if [ "$staged_files" != "$source_files" ]; then
    echo "staged $staged_files files but $PORT has $source_files" >&2
    exit 1
fi
echo "  staged the whole tree: $staged_files files, no .git"
# upstream_readom/ is never written; every patch lands on this copy. The ceiling
# keeps git from discovering the checkout's own repository, which would prefix
# every patch path with this directory and silently skip patches whose path does
# not already start with the prefix.
#
# git apply is tried first because it is the stricter of the two, and patch(1)
# is the fallback for a hunk git refuses. Neither may fail silently: the first
# attempt's output goes to a log under $OUT, and when the fallback fails too
# the last 80 lines of that log go to stderr, so a patch that cannot be applied
# says why instead of leaving the step to die with no message.
for patch in "$repo"/patches-launcher/*.patch; do
    [ -f "$patch" ] || continue
    name=$(basename "$patch" .patch)
    echo "  applying $(basename "$patch")"
    apply_log="$OUT/entry-apply-$name.log"
    if ! GIT_CEILING_DIRECTORIES="$repo:$WORK" \
         git -C "$stage" apply -p1 "$patch" > "$apply_log" 2>&1; then
        if ! patch -p1 -d "$stage" --batch --forward < "$patch" >> "$apply_log" 2>&1; then
            echo "FAILED to apply $(basename "$patch")" >&2
            echo "--- last 80 lines of $apply_log ---" >&2
            tail -n 80 "$apply_log" >&2 || true
            echo "--- end of $apply_log ---" >&2
            exit 1
        fi
    fi
done
# A patch that silently did not apply would leave an upstream check in place,
# and the entry would be built with a branch nobody removed.
require_absent "$stage/boot/build_launcher.py" 'a.release_url and' \
    "patch 0001 did not land: --release-url is still required"
require_grep "$stage/installer/install/install.c" 'payload_origins <= 0' \
    "patch 0002 did not land: the installer still dereferences a NULL origin"
require_grep "$stage/boot/build_entry.py" 'KV_PROFILE' \
    "patch 0003 did not land: build_entry.py still reads the PW3 profile"
require_absent "$stage/boot/build_entry.py" "default=[], required=True" \
    "patch 0003 did not land: --release-url is still required by the entry build"
require_grep "$stage/installer/screens/render_screens.py" 'KV_BUILD_HOST' \
    "patch 0004 did not land: the screens still refuse to run off the build VM"
require_grep "$stage/boot/build_module.py" 'KV_BUILD_HOST' \
    "patch 0005 did not land: the module build still refuses to run off the build VM"
require_grep "$stage/boot/build_module.py" "KV_' + name" \
    "patch 0005 did not land: the module build still omits HOSTCC and HOSTCFLAGS"
require_grep "$stage/boot/build_module.py" 'last 80 lines' \
    "patch 0005 did not land: a failed module build would still say nothing about make"
require_grep "$stage/boot/handoff/derive_kernel_footprint.py" 'KV_BUILD_HOST' \
    "patch 0006 did not land: the footprint formula still refuses to run off the build VM"
require_grep "$stage/boot/devicedata/devicedata.c" 'dd_kv_5_13_6' \
    "patch 0007 did not land: there is no Kindle Voyage device profile"
require_grep "$stage/boot/launcher/helper.c" '&dd_kv_5_13_6' \
    "patch 0007 did not land: the helper still gates on the PW3 profile"
require_absent "$stage/boot/launcher/helper.c" '&dd_pw3_5_16_2_1_1' \
    "patch 0007 did not land: the helper still gates on the PW3 profile"
# Patch 0007 switched the three device-data calls; it did not touch the two
# other places the stock kernel is named, and both are compiled into what the
# entry ships. The helper refuses any kernel whose build string is not this
# port's (launcher/helper.c, CHECK_PROFILE == 1), and the handoff module
# refuses to load under one (handoff/stage.c, PWS_PROFILE == 1) -- so a Voyage
# on 5.13.6 would stop at "check=stock_profile" with the E101 screen, and the
# Paperwhite 3 string would still be in the helper's bytes, which is what
# [entry 8/8] and scripts/make-phase2-package.py refuse.
require_grep "$stage/boot/launcher/helper.c" '#2 PREEMPT Thu Apr 8 09:39:57 UTC 2021' \
    "patch 0008 did not land: the helper still requires the PW3 stock kernel"
require_absent "$stage/boot/launcher/helper.c" '#8 PREEMPT Tue Aug 1 12:49:59 UTC 2023' \
    "patch 0008 did not land: the helper still carries the PW3 stock kernel string"
require_grep "$stage/boot/handoff/stage.c" '#2 PREEMPT Thu Apr 8 09:39:57 UTC 2021' \
    "patch 0008 did not land: the handoff module still requires the PW3 stock kernel"
require_absent "$stage/boot/handoff/stage.c" '#8 PREEMPT Tue Aug 1 12:49:59 UTC 2023' \
    "patch 0008 did not land: the handoff module still carries the PW3 stock kernel string"
# The PW3 profile itself is gone as well. It is not referenced by anything this
# build compiles, but a definition left in the object file is still in the
# helper's bytes, and its kernel_version is the string the two gates above
# refuse. (A comment that names the string stays in the source; it is not in
# the binary, so this looks for the symbol and not for the text.)
require_absent "$stage/boot/devicedata/devicedata.c" 'dd_pw3_5_16_2_1_1' \
    "patch 0008 did not land: the PW3 device profile is still defined"
require_absent "$stage/boot/devicedata/devicedata.h" 'dd_pw3_5_16_2_1_1' \
    "patch 0008 did not land: the PW3 device profile is still declared"
require_grep "$stage/boot/build_launcher.py" 'data_filter' \
    "patch 0009 did not land: the zstd archive is still extracted without a filter fallback"
# Patch 0010 replaced the packer's whole-prefix comparison with the structural
# compatibility check the driver's android-core patch 0700 now performs, so a
# packer that still compares all 63 bytes would refuse this Voyage's envelope
# even though the driver would load it.
require_grep "$stage/boot/devicedata/devicedata.c" 'dd_structurally_compatible' \
    "patch 0010 did not land: dd_envelope still compares the whole prefix"
require_absent "$stage/boot/devicedata/devicedata.c" 'memcmp(wrf, panel, prefix)' \
    "patch 0010 did not land: dd_envelope still compares the whole prefix"
# Patches 0011 and 0012 carry the Voyage 5.13.6 identity values measured on the
# device. Both the helper and the launcher's own fallback line name eips, so a
# half-applied pair leaves a gate that refuses the device or a fallback that
# paints with a binary it never checked.
require_grep "$stage/boot/launcher/helper.c" '7916bee55c7ec9ab4d2da5859d5b27e3caee77dd971aa93d01fccc8b2fdd6259' \
    "patch 0011 did not land: the helper does not carry the Voyage eips hash"
require_grep "$stage/boot/launcher/helper.c" 'be0537c8b049831041a33e623f6bbcc9ccef8942c7f71f1f4e8a8354cfef8914' \
    "patch 0011 did not land: the helper does not carry the Voyage init hash"
require_absent "$stage/boot/launcher/helper.c" '73eb0d2532f9c899e98fb8feacb7a085ab0652f628f1c2c7b2e2d1cefae3f4ae' \
    "patch 0011 did not land: the helper still carries the PW3 eips hash"
require_absent "$stage/boot/launcher/helper.c" 'ad624cbad3090bf15e65c8420a4e451ee10fd067a40b1bfe662965e82d932d0a' \
    "patch 0011 did not land: the helper still carries the PW3 init hash"
require_grep "$stage/boot/launcher/launcher-template.sh" '7916bee55c7ec9ab4d2da5859d5b27e3caee77dd971aa93d01fccc8b2fdd6259' \
    "patch 0012 did not land: the launcher fallback does not carry the Voyage eips hash"
require_absent "$stage/boot/launcher/launcher-template.sh" '73eb0d2532f9c899e98fb8feacb7a085ab0652f628f1c2c7b2e2d1cefae3f4ae' \
    "patch 0012 did not land: the launcher fallback still carries the PW3 eips hash"
# Patch 0013 is the one that decides whether the device does the handoff at all.
# A half-applied patch leaves boot_programs() compiling the restore program with
# the Paperwhite 3 release its own source defaults to, and nothing else in this
# build would notice: the entry still packs, still carries no origin and still
# pins the right payload.
require_grep "$stage/boot/build_entry.py" 'KV_HANDOFF_RELEASE' \
    "patch 0013 did not land: the restore program is still compiled with the PW3 release"
require_grep "$stage/boot/build_entry.py" '-DKERNEL_RELEASE="%s"' \
    "patch 0013 did not land: build_entry.py still passes no -DKERNEL_RELEASE"
require_grep "$stage/boot/build_entry.py" 'programs = boot_programs(work, release)' \
    "patch 0013 did not land: boot_programs() is still called without the release"
echo "  all thirteen patches landed"

echo "[entry 3/8] the CA bundle and the zstd release source-lock.json pins"
lock_value() {
    python3 -c 'import json,sys
value = json.load(open(sys.argv[1]))
for key in sys.argv[2].split("."):
    value = value[key]
print(value)' "$PORT/source-lock.json" "$1"
}
CA_URL=$(lock_value installer_ca_bundle.source_url)
CA_SHA=$(lock_value installer_ca_bundle.sha256)
ZSTD_URL=$(lock_value installer_zstd.source_url)
ZSTD_SHA=$(lock_value installer_zstd.archive_sha256)
mkdir -p "$CACHE"
ca="$CACHE/$(basename "$CA_URL")"
if [ ! -f "$ca" ]; then
    curl -fL --retry 5 --retry-delay 5 -o "$ca.part" "$CA_URL"
    mv "$ca.part" "$ca"
fi
echo "$CA_SHA  $ca" | sha256sum -c -
zstd_tar="$CACHE/$(basename "$ZSTD_URL")"
if [ ! -f "$zstd_tar" ]; then
    curl -fL --retry 5 --retry-delay 5 -o "$zstd_tar.part" "$ZSTD_URL"
    mv "$zstd_tar.part" "$zstd_tar"
fi
echo "$ZSTD_SHA  $zstd_tar" | sha256sum -c -

echo "[entry 4/8] the offline payload: the manifest and the two packed images"
payload="$WORK/payload"
rm -rf "$payload"
# The system package is carried in rather than compressed again, and decompressed
# and hashed against the raw image it claims to hold. Compressing the same image
# twice is not guaranteed to give the same bytes -- zstd -T0 splits the input by
# the machine's thread count -- and the file the pipeline uploads has to be the
# one the manifest describes.
PORT="$PORT" python3 "$here/make-kv-payload.py" \
    --system-image "$SYSTEM_RAW" \
    --system-package "$SYSTEM_PACKAGE" \
    --version "$PAYLOAD_VERSION" \
    --data-format "$DATA_FORMAT" \
    --output "$payload"
DATA_BYTES=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["files"]["data"]["unpacked_bytes"])' \
    "$payload/manifest.json")
echo "  data image: $DATA_BYTES bytes"

echo "[entry 5/8] the E101 screens"
find_font() {
    _want="$1"
    _basename="$2"
    shift 2
    for _candidate in "$@"; do
        if [ -f "$_candidate" ]; then
            printf '%s\n' "$_candidate"
            return 0
        fi
    done
    if command -v fc-match > /dev/null 2>&1; then
        _found=$(fc-match -f '%{file}' "$_want" 2>/dev/null || true)
        case "$_found" in
            *"$_basename"*)
                if [ -f "$_found" ]; then
                    printf '%s\n' "$_found"
                    return 0
                fi
                ;;
        esac
    fi
    echo "no font for $_want; install fonts-noto-cjk and fonts-roboto" >&2
    return 1
}
cjk_font=$(find_font 'Noto Sans CJK SC:style=Regular' 'NotoSansCJK-Regular' \
    /usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc)
# fonts-roboto on Ubuntu 22.04 is a metapackage: what it installs is
# fonts-roboto-unhinted, and that package puts the family in
# .../roboto/unhinted/RobotoTTF/ -- one directory deeper than the paths this
# used to look at, which are the ones Debian's hinted package uses. Without the
# RobotoTTF candidates every hardcoded path misses and the run depends entirely
# on fc-match being installed and answering with a Roboto-Regular file.
latin_font=$(find_font 'Roboto:style=Regular' 'Roboto-Regular' \
    /usr/share/fonts/truetype/roboto/unhinted/RobotoTTF/Roboto-Regular.ttf \
    /usr/share/fonts/truetype/roboto/Roboto-Regular.ttf \
    /usr/share/fonts/truetype/roboto/hinted/Roboto-Regular.ttf \
    /usr/share/fonts/truetype/roboto/unhinted/Roboto-Regular.ttf)
latin_title_font=$(find_font 'Roboto:style=Medium' 'Roboto-Medium' \
    /usr/share/fonts/truetype/roboto/unhinted/RobotoTTF/Roboto-Medium.ttf \
    /usr/share/fonts/truetype/roboto/Roboto-Medium.ttf \
    /usr/share/fonts/truetype/roboto/hinted/Roboto-Medium.ttf \
    /usr/share/fonts/truetype/roboto/unhinted/Roboto-Medium.ttf)
echo "  $cjk_font"
echo "  $latin_font"
echo "  $latin_title_font"
screens="$WORK/screens"
rm -rf "$screens"
# render_screens.py checks that face 2 of the CJK collection is Noto Sans CJK SC
# and stops when it is not, so a wrong font here fails rather than shipping
# screens that name the wrong model.
KV_BUILD_HOST=ci python3 "$stage/installer/screens/render_screens.py" \
    --manifest "$payload/manifest.json" \
    --profile "$PROFILE" \
    --cjk-font "$cjk_font" \
    --latin-font "$latin_font" \
    --latin-title-font "$latin_title_font" \
    --output "$screens"

echo "[entry 6/8] the export ramdisk, recovered from the published entry"
entry_asset="$CACHE/$(basename "$UPSTREAM_ENTRY_URL")"
if [ ! -f "$entry_asset" ]; then
    curl -fL --retry 5 --retry-delay 5 -o "$entry_asset.part" "$UPSTREAM_ENTRY_URL"
    mv "$entry_asset.part" "$entry_asset"
fi
actual_bytes=$(stat -c %s "$entry_asset")
if [ "$actual_bytes" != "$UPSTREAM_ENTRY_BYTES" ]; then
    echo "the published entry is $actual_bytes bytes, the release says $UPSTREAM_ENTRY_BYTES" >&2
    exit 1
fi
echo "$UPSTREAM_ENTRY_SHA  $entry_asset" | sha256sum -c -
export_dir="$WORK/entry-export"
rm -rf "$export_dir"
mkdir -p "$export_dir"
python3 "$here/extract-upstream-ramdisk.py" \
    --entry "$entry_asset" \
    --entry-sha256 "$UPSTREAM_ENTRY_SHA" \
    --port "$stage" \
    --storage-entry "$ARTIFACTS/pw3-testfile-init" \
    --fstab "$PORT/device/amazon/pw3/rootdir/fstab.pw3" \
    --output "$export_dir/ramdisk.img" \
    --receipt "$export_dir/ramdisk-result.json"
# build_entry.py reads <export>/system.raw.img by name, and hands the same path
# to build_launcher.py as --system-image. A hard link keeps the 512 MiB image
# from being written a second time; a copy is the fallback across filesystems.
if ! ln "$SYSTEM_RAW" "$export_dir/system.raw.img" 2>/dev/null; then
    cp -f "$SYSTEM_RAW" "$export_dir/system.raw.img"
fi
python3 - "$export_dir" "$payload" <<'PY'
import datetime, hashlib, json, sys
from pathlib import Path

export = Path(sys.argv[1])
payload = Path(sys.argv[2])
raw = export / 'system.raw.img'
h = hashlib.sha256()
with raw.open('rb') as f:
    for block in iter(lambda: f.read(1 << 22), b''):
        h.update(block)
result = json.loads((payload / 'payload-result.json').read_text())
receipt = {
    'schema': 1,
    'built_utc': datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
    'build_completed': True,
    'private_firmware_injected': False,
    'ramdisk_structure_verified': True,
    'files': {'system.raw.img': {'bytes': raw.stat().st_size, 'sha256': h.hexdigest()}},
    'boot_image': {'files': result['boot_image_files'], 'sha256': result['boot_image_sha256']},
    'contains_device_data': False,
}
(export / 'build-result.json').write_text(json.dumps(receipt, indent=2) + '\n')
print(json.dumps(receipt['files'], indent=2))
PY

echo "[entry 7/8] building $ENTRY_NAME with no download origin"
entry_out="$WORK/entry-out"
rm -rf "$entry_out"
# build_module.py runs `make -C <module_kernel_source> O=<module_kernel_output>`,
# and Linux 3.0.35's top-level Makefile resolves O= with
#
#     KBUILD_OUTPUT := $(shell cd $(KBUILD_OUTPUT) && /bin/pwd)
#
# -- in make's own directory, which -C has already changed to the source tree.
# A relative pair therefore names a directory inside the kernel tree, and a
# relative source names one relative to whatever directory this script happens
# to be in: make then stops with `output directory "out" does not exist` and
# exit status 2, and the profile is the only thing that says why. Upstream's own
# profile carries absolute build-VM paths for both and so does this one; this is
# the check that says so before the module build rather than after it.
python3 - "$PROFILE" <<'PY'
import json, os, sys
from pathlib import Path

profile = json.loads(Path(sys.argv[1]).read_text(encoding='utf-8'))
problems = []
for key in ('module_kernel_source', 'module_kernel_output'):
    value = profile.get(key)
    if not isinstance(value, str) or not value:
        problems.append('%s is missing' % key)
        continue
    if not os.path.isabs(value):
        problems.append('%s is relative (%r); make -C resolves O= inside the kernel tree' % (key, value))
    elif not os.path.exists(value):
        problems.append('%s is %r, which is not there; scripts/ensure-arm-musl.sh did not link it' % (key, value))
    else:
        print('  %s = %s' % (key, value))
# The module is loaded into the stock kernel, so the tree it is built against
# has to be the stock tree. A profile that still named the Android tree would
# produce a module stamped with the Android release, which the stock kernel
# refuses with -ENOEXEC before module_init runs -- the run #14 failure.
source = profile.get('module_kernel_source') or ''
if 'linux-stock' not in source:
    problems.append('module_kernel_source is %r; the handoff module loads into the '
                    'stock kernel and must be built against the stock tree' % source)
if profile.get('stock_kernel_release') != '3.0.35-lab126':
    problems.append('stock_kernel_release is %r; the device runs 3.0.35-lab126'
                    % profile.get('stock_kernel_release'))
if problems:
    for line in problems:
        sys.stderr.write('the profile cannot be built from: ' + line + '\n')
    sys.exit(1)
PY
cd "$repo"
# --release-url is deliberately absent. With it the entry would carry an origin,
# and the installer would try to fetch the PW3 payload before falling back to
# the offline package.
run_entry_build() {
    KV_BUILD_HOST=ci \
    KV_PROFILE="$PROFILE" \
    KV_HOSTCC="$HOSTCC" \
    KV_HOSTCFLAGS="$HOSTCFLAGS" \
    python3 "$stage/boot/build_entry.py" \
        --export "$export_dir" \
        --kernel "$ARTIFACTS" \
        --output "$entry_out" \
        --system-path "$SYSTEM_PATH" \
        --data "android/data.img:$DATA_BYTES" \
        --name "$ENTRY_NAME" \
        --title "$ENTRY_TITLE" \
        --installer "$payload" \
        --screens "$screens" \
        --ca-bundle "$ca" \
        --zstd-archive "$zstd_tar"
}
# build_module.py writes make's whole output to <entry-out>/module/build.log and
# nothing else here looks at it, while the workflow uploads out/*.log only. So a
# failed step inside build_entry.py would leave the one file that explains it
# under build/, where no artifact picks it up. Copy what the failed step left
# behind into $OUT and print its tail, so the job log says what broke without
# anyone downloading anything.
collect_entry_logs() {
    [ -d "$entry_out" ] || return 0
    find "$entry_out" -type f -name '*.log' | while read -r log; do
        copied="$OUT/entry-$(printf '%s' "${log#"$entry_out"/}" | tr '/' '-')"
        cp -f "$log" "$copied" 2>/dev/null || true
        echo "--- last 80 lines of $log (copied to $copied) ---" >&2
        tail -n 80 "$log" >&2 || true
        echo "--- end of $log ---" >&2
    done
}
entry_status=0
run_entry_build || entry_status=$?
cd "$here"
if [ "$entry_status" != 0 ]; then
    collect_entry_logs
    echo "the entry build failed with exit status $entry_status" >&2
    exit "$entry_status"
fi

echo "[entry 8/8] the entry must carry no origin"
launcher_dir="$entry_out/launcher"
entry="$ARTIFACTS/$ENTRY_NAME"
if [ ! -f "$launcher_dir/$ENTRY_NAME" ]; then
    echo "the entry build produced no $ENTRY_NAME" >&2
    exit 1
fi
cp -f "$launcher_dir/$ENTRY_NAME" "$entry"
chmod 0755 "$entry"
cp -f "$launcher_dir/build-result.json" "$ARTIFACTS/launcher-build-result.json"
cp -f "$entry_out/build-result.json" "$ARTIFACTS/entry-tree-result.json"
cp -f "$export_dir/ramdisk-result.json" "$ARTIFACTS/ramdisk-result.json"
cp -f "$payload/manifest.json" "$ARTIFACTS/payload-manifest.json"
cp -f "$screens/build-result.json" "$ARTIFACTS/screens-result.json"

# Two modules live in out/handoff, and they are two different files.
#
# build_all_kv.sh's compile_check.py is a compile CHECK: it pins a placeholder
# footprint and the bare cmdline_base, so its pw3_first_kernel.ko is a different
# file from the one build_entry.py produces with the real footprint and the
# Android command line appended. Run #14 published the check's module as
# handoff/pw3_first_kernel.ko (33,248 bytes, ed0900ae...) while the device
# loaded the entry's own (33,344 bytes, ebed4da2...), so every receipt and
# document that named the archived digest described a file the Kindle never
# saw.
#
# The check's module is left exactly where compile_check.py put it, next to the
# compile-check-result.json, module-relocations.json and target-lock.h that
# describe THAT build. The entry's own module is archived beside it under its
# own name, and the gate below is what proves the entry carries the second one.
handoff_archive="$OUT/handoff"
entry_module="$entry_out/module/pw3_first_kernel.ko"
if [ ! -f "$entry_module" ]; then
    echo "the entry build produced no handoff module at $entry_module" >&2
    exit 1
fi
mkdir -p "$handoff_archive"
cp -f "$entry_module" "$handoff_archive/pw3_first_kernel.entry.ko"
# The entry's own sidecars are archived under their own names as well.
# target-lock.h and module-relocations.json sitting next to the check's module
# describe the check's build; overwriting them would leave the archive
# describing itself wrongly, which is the run #14 confusion in a new shape.
for sidecar in target-lock.h build-result.json module-relocations.json; do
    if [ -f "$entry_out/module/$sidecar" ]; then
        cp -f "$entry_out/module/$sidecar" \
            "$handoff_archive/${sidecar%.*}.entry.${sidecar##*.}"
    fi
done
echo "  archived the entry's own handoff module: $handoff_archive/pw3_first_kernel.entry.ko"

# The relocation audit for the module the device actually loads.
#
# build_all_kv.sh audits the compile check's own module, and that is a different
# build of the same sources: the check pins a placeholder footprint and the bare
# cmdline_base. Nothing has audited the one the entry embeds, which is the one
# the stock kernel's apply_relocate() will actually run -- so a relocation the
# 3.0 ARM loader cannot apply could reach a device behind a green build.
#
# The call and the follow-up read are the ones build_all_kv.sh makes, for the
# same reason. check-module-relocations.py exits non-zero when a relocation is
# outside the set arch/arm/kernel/module.c:apply_relocate supports, when readelf
# fails, and when it finds no module at all; that last one is the one that
# matters here, because a directory that lost its .ko would otherwise audit to
# an empty report and pass. Under `set -e` the non-zero exit stops this step,
# so the failure is not something a later step can step over.
#
# This runs after the sidecar loop on purpose. That loop would write
# module-relocations.entry.json if build_module.py ever produced a file by that
# name, and what has to be in that path is the audit's own output.
python3 "$repo/scripts/check-module-relocations.py" "$entry_out/module" \
    "$readelf" > "$handoff_archive/module-relocations.entry.json"
python3 - "$handoff_archive/module-relocations.entry.json" <<'PY'
import json, sys
from pathlib import Path

report = json.loads(Path(sys.argv[1]).read_text())
bad = []
for module in report.get('modules', []):
    unsupported = module.get('unsupported') or []
    if unsupported:
        bad.append('%s: %s' % (module.get('module'), ', '.join(unsupported)))
if bad:
    sys.stderr.write("the entry's handoff module has relocations this kernel "
                     'cannot apply: %s\n' % '; '.join(bad))
    raise SystemExit(1)
print('  relocations: 0 unsupported (%d module(s) audited)'
      % len(report.get('modules', [])))
PY

python3 - "$entry" "$ARTIFACTS/launcher-build-result.json" "$SYSTEM_PACKAGE" \
    "$handoff_archive/pw3_first_kernel.entry.ko" <<'PY'
import base64, hashlib, json, re, struct, sys
from pathlib import Path

entry = Path(sys.argv[1])
receipt = json.loads(Path(sys.argv[2]).read_text())
package = Path(sys.argv[3])
archived = Path(sys.argv[4])
marker = '\n__PW3_FIRST_KERNEL_HELPER_BASE64__\n'

# The vermagic the running stock kernel compares against, byte for byte. The
# device's own refusal, from its kernel log:
#   pw3_first_kernel: version magic '3.0.35-lab126-voyage-android81 preempt
#   mod_unload ARMv7 p2v8 ' should be '3.0.35-lab126 preempt mod_unload ARMv7 p2v8 '
# check_modinfo() in kernel/module.c returns -ENOEXEC on a mismatch, and it does
# so before module_init is called, so nothing in the module can work around it.
EXPECTED_VERMAGIC = b'vermagic=3.0.35-lab126 preempt mod_unload ARMv7 p2v8 '
FORBIDDEN_VERMAGIC = b'-voyage-android81'


def elf_sections(data):
    """Section headers of a 32-bit little-endian ELF object."""
    if data[:4] != b'\x7fELF' or data[4] != 1 or data[5] != 1:
        return None
    end = '<'
    e_shoff = struct.unpack_from(end + 'I', data, 32)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from(end + 'HHH', data, 46)
    if e_shoff + e_shnum * e_shentsize > len(data):
        return None
    sections = [struct.unpack_from(end + 'IIIIIIIIII', data, e_shoff + i * e_shentsize)
                for i in range(e_shnum)]
    shstr = sections[e_shstrndx]
    strings = data[shstr[4]:shstr[4] + shstr[5]]

    def name(offset):
        stop = strings.find(b'\0', offset)
        return strings[offset:stop].decode('utf-8', 'replace')

    return [(name(s[0]), s) for s in sections]


def module_tags(data):
    """(vermagic, has_versions) of a module, or (None, None) when unreadable."""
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
    """The pw3_first_kernel.ko the helper carries, by walking its inner ELF."""
    for start in range(len(helper) - 4):
        if helper[start:start + 4] != b'\x7fELF':
            continue
        inner = helper[start:]
        sections = elf_sections(inner)
        if not sections:
            continue
        names = [n for n, _ in sections]
        if '.modinfo' not in names or '.gnu.linkonce.this_module' not in names:
            continue
        e_shoff = struct.unpack_from('<I', inner, 32)[0]
        e_shentsize, e_shnum = struct.unpack_from('<HH', inner, 46)
        return inner[:e_shoff + e_shnum * e_shentsize]
    return None


data = entry.read_bytes()
text = data.decode('utf-8', 'replace')
problems = []
if text.count(marker) != 1:
    problems.append('the entry does not carry exactly one helper payload marker')
    helper = b''
    head = ''
else:
    head, encoded = text.split(marker, 1)
    helper = base64.b64decode(''.join(encoded.split()))

# ---- gate 1: the module the entry carries is stamped for the stock kernel ----
module = embedded_module(helper) if helper else None
if module is None:
    problems.append('the helper carries no ELF module the kernel would accept')
else:
    vermagic, has_versions = module_tags(module)
    if vermagic is None:
        problems.append('the embedded handoff module carries no vermagic= tag')
    elif vermagic != EXPECTED_VERMAGIC:
        problems.append('the embedded handoff module is stamped %r and the stock '
                        'kernel wants %r, so the loader refuses it with -ENOEXEC '
                        'before module_init runs' % (vermagic, EXPECTED_VERMAGIC))
    if vermagic is not None and FORBIDDEN_VERMAGIC in vermagic:
        problems.append('the embedded handoff module is stamped with the Android '
                        'release; it must be built against the stock tree')
    if has_versions:
        problems.append('the embedded handoff module carries a __versions section; '
                        'the stock kernel has CONFIG_MODVERSIONS off')
    if module is not None and not any(
            name == '.gnu.linkonce.this_module' for name, _ in elf_sections(module)):
        problems.append('the embedded handoff module has no .gnu.linkonce.this_module')

# ---- gate 2: the archived entry module is the very file the entry carries ----
# pw3_first_kernel.entry.ko, NOT the compile check's pw3_first_kernel.ko: the
# check's module is a different build of the same sources and is never loaded
# on a device. Naming the wrong one here is what run #14 shipped.
archived_bytes = archived.read_bytes()
if module is not None and archived_bytes != module:
    problems.append('the archived entry module %s (%d bytes, %s) is not the one '
                    'the entry carries (%d bytes, %s)'
                    % (archived.name, len(archived_bytes),
                       hashlib.sha256(archived_bytes).hexdigest(),
                       len(module), hashlib.sha256(module).hexdigest()))
archived_vermagic, archived_versions = module_tags(archived_bytes)
if archived_vermagic != EXPECTED_VERMAGIC:
    problems.append('the archived entry module %s is stamped %r and the stock '
                    'kernel wants %r' % (archived.name, archived_vermagic,
                                         EXPECTED_VERMAGIC))
if archived_versions:
    problems.append('the archived entry module %s carries a __versions section'
                    % archived.name)

# The marker was counted above and head/helper were taken there too; a second
# split here would raise on an entry that carries none, which is the one case
# already reported.
found = re.search(r'\[\s*"\$hash"\s*=\s*([0-9a-f]{64})\s*\]', head) if head else None
if not found:
    problems.append('the entry head carries no helper hash to check the payload against')
elif found.group(1) != hashlib.sha256(helper).hexdigest():
    problems.append('the helper does not hash to the value the entry head checks')
if '/mnt/us/android/logs/' not in head:
    problems.append('the entry is not a release entry; it carries no installer log prefix')

# The two-step lookup below is written `or {}` rather than `get(..., {})` on
# purpose. A receipt whose "installer" key is present but JSON null would make
# the second form return None and crash on .get() while this step is trying to
# report a problem; the first form treats that the same as a missing key and
# lets the `urls != []` check below say what is actually wrong.
installer = receipt.get('installer') or {}
urls = installer.get('payload_urls')
if urls != []:
    problems.append('the launcher was built with a download origin: %r' % (urls,))
# The head is plain shell; the payload is base64, which cannot contain "://",
# so an origin address can only appear in the head.
for pattern, what in ((r'https?://[^\s"\']*readom\.app', 'the readom.app origin'),
                      (r'https?://[^\s"\']*github\.com/[^\s"\']*/releases/download',
                       'a GitHub release origin')):
    hit = re.search(pattern, head)
    if hit:
        problems.append('the entry head still carries %s: %s' % (what, hit.group(0)[:90]))

packed = package.read_bytes()
package_sha = hashlib.sha256(packed).hexdigest()
payload = installer.get('payload') or {}
if payload.get('sha256') != package_sha:
    problems.append('the launcher receipt describes another payload than %s' % package.name)
if payload.get('bytes') != len(packed):
    problems.append('the launcher receipt describes another payload size than %s' % package.name)
# The payload's SHA-256 is compiled into the helper as 32 raw bytes, so what is
# searched for is the digest itself and not a hex string that is not there.
if bytes.fromhex(package_sha) not in helper:
    problems.append('the helper does not carry the SHA-256 of %s' % package.name)
# The device gate: the helper must carry this port's stock kernel build string
# and must not carry the Paperwhite 3 one it replaced.
if b'#2 PREEMPT Thu Apr 8 09:39:57 UTC 2021' not in helper:
    problems.append('the helper does not carry the Kindle Voyage stock kernel build string')
if b'#8 PREEMPT Tue Aug 1 12:49:59 UTC 2023' in helper:
    problems.append('the helper still carries the Paperwhite 3 stock kernel build string')
# The identity gate: the helper must carry the eips and init hashes measured on
# a Kindle Voyage 5.13.6 and must not carry the Paperwhite 3 ones they replaced.
# The launcher's own fallback line names eips too, so the head is checked as well;
# a head left on the PW3 value would stay silent on a Voyage whose helper failed.
KV_EIPS = b'7916bee55c7ec9ab4d2da5859d5b27e3caee77dd971aa93d01fccc8b2fdd6259'
KV_INIT = b'be0537c8b049831041a33e623f6bbcc9ccef8942c7f71f1f4e8a8354cfef8914'
PW3_EIPS = b'73eb0d2532f9c899e98fb8feacb7a085ab0652f628f1c2c7b2e2d1cefae3f4ae'
PW3_INIT = b'ad624cbad3090bf15e65c8420a4e451ee10fd067a40b1bfe662965e82d932d0a'
if KV_EIPS not in helper:
    problems.append('the helper does not carry the Kindle Voyage /usr/sbin/eips hash')
if KV_INIT not in helper:
    problems.append('the helper does not carry the Kindle Voyage /sbin/init hash')
if PW3_EIPS in helper:
    problems.append('the helper still carries the Paperwhite 3 /usr/sbin/eips hash')
if PW3_INIT in helper:
    problems.append('the helper still carries the Paperwhite 3 /sbin/init hash')
if KV_EIPS.decode() not in head:
    problems.append('the entry head fallback does not carry the Kindle Voyage eips hash')
if PW3_EIPS.decode() in head:
    problems.append('the entry head fallback still carries the Paperwhite 3 eips hash')

result = {
    'schema': 'kv-readom-phase2-entry-build-v2',
    'entry': {'name': entry.name, 'bytes': len(data),
              'sha256': hashlib.sha256(data).hexdigest()},
    'helper': {'bytes': len(helper), 'sha256': hashlib.sha256(helper).hexdigest()},
    'offline_package': {'name': package.name, 'bytes': len(packed), 'sha256': package_sha},
    'online_origins': urls if isinstance(urls, list) else None,
    'offline_only': urls == [],
    'kv_device_profile': 'dd_kv_5_13_6',
    'kv_identity_gate': (KV_EIPS in helper and KV_INIT in helper
                         and PW3_EIPS not in helper and PW3_INIT not in helper
                         and KV_EIPS.decode() in head and PW3_EIPS.decode() not in head),
    'handoff_module': {
        'bytes': len(module) if module else None,
        'sha256': hashlib.sha256(module).hexdigest() if module else None,
        'vermagic': vermagic.decode('utf-8', 'replace') if vermagic else None,
        'expected_vermagic': EXPECTED_VERMAGIC.decode(),
        'has_versions_section': has_versions,
        'archived_name': archived.name,
        'archived_bytes': len(archived_bytes),
        'archived_sha256': hashlib.sha256(archived_bytes).hexdigest(),
        'archived_is_entry_module': module is not None and archived_bytes == module,
    },
    'problems': problems,
    'device_flashing_performed': False,
}
(entry.parent / 'entry-build-result.json').write_text(json.dumps(result, indent=2) + '\n')
print(json.dumps({'entry': result['entry'], 'offline_only': result['offline_only'],
                  'problems': problems}, indent=2))
if problems:
    for line in problems:
        sys.stderr.write('entry build: ' + line + '\n')
    sys.exit(1)
PY

# The two gates the first KV run on a device failed, checked on the entry's own
# bytes rather than on a receipt.
#
# Neither refusal is visible from anything the build above produces: the entry
# packs, carries no origin and pins the right payload, and the device still
# stops -- once in the restore program, which refuses a kernel whose
# uname().release is not the one it was compiled for, and once in pw3-preinit,
# which refuses a data image carrying a feature Linux 3.0.35 does not define.
# Both are bytes inside the helper, so this opens the entry and reads them back.
#
# scripts/check-entry-handoff.py exits non-zero when either gate fails, and
# under `set -e` that stops this step, so a refused entry is not something the
# packaging step can step over.
python3 "$repo/scripts/check-entry-handoff.py" \
    --entry "$entry" \
    --output "$ARTIFACTS/entry-handoff-check.json"

echo "KV entry complete: $entry"
