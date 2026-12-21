#!/usr/bin/env bash
# Cross-compile the ramdisk-side preinit, the device-side installer objects and
# the port's own pressure-key helper, with the corrected C-01 release check
# applied, and run the C-01 regression test and the SHA-256 known-answer test
# against the binaries that were just built.
#
# Runs on a case-sensitive Linux host (a GitHub Actions runner). It never
# touches a Kindle and never names a block device.
#
# Everything here is built with musl-gcc -static. That is not a preference:
#
#   * Ubuntu 22.04's glibc 2.35 tags every binary it links with an
#     NT_GNU_ABI_TAG of 3.2.0, and the kernel this program runs under is
#     3.0.35-lab126-voyage-android81. Linux refuses a binary whose tag asks for
#     a newer kernel than the running one with "FATAL: kernel too old", before
#     the program ever executes. qemu-arm-static on the runner does not
#     reproduce that, because the host kernel is new enough -- a glibc build
#     would pass every check here and then not boot.
#   * The static ARM libcrypto.a this used to link against came from OpenSSL's
#     Configure, and OpenSSL 3.0.2 rejects the no-quic option this passed, so
#     the step died with a Perl exit status of 255 and no visible output.
#
# SHA-256 comes from src/openssl-shim/openssl/sha.h, which wraps
# handoff_compile_check/handoff/sha256.c -- the public-domain implementation
# this repository already ships and that the upstream launcher helper is itself
# linked against. A known-answer test proves the substitution before the run
# continues.
#
# Three things are built here:
#
#   pw3-testfile-init   device/amazon/pw3/preinit/PreInit.c, the ramdisk
#                       program that parses /pw3-preinit.conf. It runs after
#                       the handoff, under the NEW kernel, so it is compiled
#                       with -DREADOM_EXPECTED_RELEASE_SUFFIX set to the port's
#                       own suffix. The upstream default (-pw3-android81) stays
#                       in the source, so a build that forgets the -D is a
#                       compile-time no-op rather than a silent behaviour
#                       change on the PW3 line.
#
#   installer objects    installer/install/{install,kindle,screen,fatcheck}.c,
#                        compiled to objects for build_launcher.py to link.
#
# The toolchain comes from scripts/ensure-arm-musl.sh, and the kernel UAPI
# headers come from the tree scripts/build_all_kv.sh already built, installed
# exactly the way upstream's boot/build_entry.py boot_programs() does it.
# upstream_readom/ is never written: the tree is copied into the build
# directory and the patch is applied to the copy.
#
# Every command whose output is captured writes its log under $OUT, which the
# workflow uploads, and a failure prints the last 80 lines to stderr as well.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)

WORK=${WORK:-$repo/build}
OUT=${OUT:-$repo/out}
ARTIFACTS=${ARTIFACTS:-$OUT/artifacts}
PORT=${PORT:-$repo/upstream_readom}
TOOLCHAIN=${TOOLCHAIN:-$repo/build/toolchain}
MUSL=${MUSL:-$TOOLCHAIN/musl-arm/bin/musl-gcc}
# The specs file the wrapper names by absolute path. A wrapper without it
# compiles nothing, and the error it produces -- "cannot read spec file" -- names
# this path rather than the step that failed to build it, so both are checked
# before anything here tries to compile.
MUSL_SPECS=${MUSL_SPECS:-$TOOLCHAIN/musl-arm/lib/musl-gcc.specs}
# The tree scripts/build_all_kv.sh unpacked and patched. headers_install reads
# it; the output directory is a fresh one, the way upstream's boot_programs()
# does it, so nothing in the kernel build is disturbed.
KERNEL_SOURCE=${KERNEL_SOURCE:-$WORK/linux-android-core}
EXPECTED_RELEASE_SUFFIX=${EXPECTED_RELEASE_SUFFIX:--voyage-android81}
SHA256_DIR=${SHA256_DIR:-$repo/handoff_compile_check/handoff}
SHIM=${SHIM:-$repo/src/openssl-shim}

# The kernel's own host tools were built with these, and Linux 3.0's top-level
# Makefile assigns HOSTCC and HOSTCFLAGS with a plain '=', so an exported
# variable loses to the makefile: they only take effect as make command-line
# variables. scripts/build_all_kv.sh uses the same two.
HOSTCC=${HOSTCC:-gcc}
HOSTCFLAGS=${HOSTCFLAGS:--Wall -Wmissing-prototypes -Wstrict-prototypes -O2 -fomit-frame-pointer -fcommon -Wno-error}

if [ "$(uname -s)" != Linux ]; then
    echo "A case-sensitive Linux filesystem is required (not Windows NTFS)." >&2
    exit 1
fi
if [ "$(id -u)" = 0 ]; then SUDO=""; else SUDO="sudo"; fi

mkdir -p "$WORK" "$OUT" "$ARTIFACTS"

if [ ! -d "$PORT/device/amazon/pw3/preinit" ]; then
    echo "no preinit sources under $PORT; set PORT to the readom checkout" >&2
    exit 1
fi

# Run a command with its output captured, and never lose that output.
#
# The log goes under $OUT so the workflow's "Upload build logs" step picks it
# up; the last 80 lines also go to stderr on failure, so the job log says what
# broke without anyone downloading an artifact. The exit status is the command's
# own, so a caller under `set -e` still stops.
run_logged() {
    _log="$OUT/$1"
    shift
    _status=0
    "$@" > "$_log" 2>&1 || _status=$?
    if [ "$_status" != 0 ]; then
        echo "FAILED (exit $_status): $*" >&2
        echo "--- last 80 lines of $_log ---" >&2
        tail -n 80 "$_log" >&2 || true
        echo "--- end of $_log ---" >&2
    fi
    return "$_status"
}

echo "[preinit 1/7] the ARM static cross-compilation environment"
if [ ! -x "$MUSL" ] || [ ! -f "$MUSL_SPECS" ]; then
    bash "$here/ensure-arm-musl.sh"
fi
if [ ! -x "$MUSL" ]; then
    echo "no musl-gcc at $MUSL after ensure-arm-musl.sh" >&2
    exit 1
fi
if [ ! -f "$MUSL_SPECS" ]; then
    echo "no $MUSL_SPECS after ensure-arm-musl.sh" >&2
    echo "musl-gcc names this file with -specs and every compilation through it" >&2
    echo "would stop with 'cannot read spec file'" >&2
    exit 1
fi
readelf_bin=$(command -v arm-linux-gnueabihf-readelf || true)
if [ -z "$readelf_bin" ]; then
    readelf_bin=$(command -v readelf || true)
fi
if [ -z "$readelf_bin" ]; then
    echo "no readelf on PATH; the ABI gate cannot run" >&2
    exit 1
fi
# qemu-user-static runs the two tests: the binaries under test are ARM static
# executables, and the paths they exercise are pure C, so the answer is the same
# on the host as it is on the device.
if ! command -v qemu-arm-static > /dev/null 2>&1; then
    $SUDO apt-get install -y --no-install-recommends qemu-user-static
fi
qemu=$(command -v qemu-arm-static || true)
if [ -z "$qemu" ]; then
    echo "qemu-arm-static is not available; the tests cannot run" >&2
    exit 1
fi
echo "  musl-gcc : $MUSL"
echo "  readelf  : $readelf_bin"
echo "  qemu     : $qemu"

echo "[preinit 2/7] this kernel's UAPI headers"
# musl ships no <linux/*.h> at all -- that is by design, so the headers have to
# come from the kernel. PreInit.c needs <linux/fs.h> for BLKROGET, BLKROSET and
# BLKGETSIZE64, and TestFileInit.h needs the same header.
#
# This is exactly what upstream's boot/build_entry.py boot_programs() does:
#   make -C KERNEL_SOURCE O=<fresh> ARCH=arm headers_install INSTALL_HDR_PATH=<dir>
#   ... musl-gcc ... -isystem <dir>/include
# The fresh O= is upstream's own choice, and the two host-tool variables are
# this repository's: without them Linux 3.0's host tools are rebuilt with the
# makefile's own flags and fail on a current gcc.
UAPI="$WORK/uapi"
if [ ! -f "$UAPI/include/linux/fs.h" ]; then
    if [ ! -d "$KERNEL_SOURCE" ]; then
        echo "no kernel tree at $KERNEL_SOURCE; scripts/build_all_kv.sh must run first" >&2
        exit 1
    fi
    rm -rf "$UAPI" "$WORK/headers-build"
    mkdir -p "$UAPI" "$WORK/headers-build"
    run_logged kernel-headers-install.log make -C "$KERNEL_SOURCE" \
        O="$WORK/headers-build" ARCH=arm \
        HOSTCC="$HOSTCC" HOSTCFLAGS="$HOSTCFLAGS" \
        headers_install INSTALL_HDR_PATH="$UAPI"
fi
if [ ! -f "$UAPI/include/linux/fs.h" ]; then
    echo "headers_install produced no $UAPI/include/linux/fs.h" >&2
    exit 1
fi
echo "  $UAPI/include"

echo "[preinit 3/7] staging the preinit tree and applying the corrected C-01"
# The copy keeps the upstream layout, because the patch names its target by the
# upstream path: device/amazon/pw3/preinit/PreInit.c. A flatter staging
# directory would leave that path absent, and both git apply and patch would
# abort on a perfectly good tree.
stage="$WORK/preinit"
rm -rf "$stage"
mkdir -p "$stage/device/amazon/pw3" "$ARTIFACTS"
cp -a "$PORT/device/amazon/pw3/preinit" "$stage/device/amazon/pw3/preinit"
cp -a "$PORT/device/amazon/pw3/report" "$stage/device/amazon/pw3/report"
preinit_dir="$stage/device/amazon/pw3/preinit"

# The copy is made a repository of its own first. git apply resolves patch
# paths against the repository root it discovers, and run from a subdirectory
# of this checkout it would prefix every path with that subdirectory and then
# silently skip -- exit status 0 -- any path that does not already carry the
# prefix. Making the copy its own root removes that failure mode entirely.
git -C "$stage" init -q 2>/dev/null || true
git -C "$stage" apply -p1 \
    "$repo/patches-preinit/0001-preinit-expected-release-suffix-from-build.patch" \
    2>/dev/null || patch -p1 -d "$stage" \
    < "$repo/patches-preinit/0001-preinit-expected-release-suffix-from-build.patch"

# The patch must have landed, and it must have landed exactly once. A patch
# that applied to the wrong copy, or silently did not apply, would leave the
# hardcoded -pw3-android81 in place and the build would succeed while the
# device refused to boot.
if ! grep -q 'READOM_EXPECTED_RELEASE_SUFFIX' "$preinit_dir/PreInit.c"; then
    echo "the C-01 patch did not land in $preinit_dir/PreInit.c" >&2
    exit 1
fi
if grep -q '!strstr(eq, "-pw3-android81")' "$preinit_dir/PreInit.c"; then
    echo "the hardcoded -pw3-android81 check is still in PreInit.c" >&2
    exit 1
fi
printf '%s\n' "$EXPECTED_RELEASE_SUFFIX" > "$ARTIFACTS/expected-release-suffix.txt"

# The flags are Android.mk's, plus the port's release suffix. -Werror stays:
# upstream compiles this with -Wall -Wextra -Werror and the port does not relax
# it.
#
# -Wno-deprecated-declarations is gone. It existed only because Ubuntu's
# OpenSSL 3.x marks SHA256_Init/Update/Final OSSL_DEPRECATEDIN_3_0 while
# upstream links BoringSSL, which does not. There is no OpenSSL here any more.
#
# -Wno-error=format-truncation is the one GCC 11 diagnostic this build cannot
# satisfy, and it is demoted rather than silenced so the warning still reaches
# preinit-compile.log. GCC 11.4 turns -Wformat-truncation=1 on with -Wall, and
# at level 1 it warns about a bounded call whose result is unused when the
# output will "most likely" be truncated -- "most likely" being measured against
# the declared size of the source array, not against what the code writes.
# TestFileInit.h:435 is that case:
#
#     char reportnode[128];                                  (TestFileInit.h:215)
#     static char report_node[64];                           (PreInit.c:133)
#     snprintf(report_node, sizeof(report_node), "%s", reportnode);
#
# reportnode is filled by testfile_mapped_node(), which writes a path under
# /dev/block/ assembled from a device-mapper name -- fourteen bytes on this
# device. GCC only knows the array is 128 wide, so it reports a truncation into
# a region of size 64 that cannot happen. This is upstream's own code and this
# repository does not patch it, so the diagnostic is demoted here and every
# other one stays fatal: -Werror is not relaxed, only this one warning stops
# the build, and it still prints.
# -D_GNU_SOURCE is NOT passed on the command line, and must not be. PreInit.c
# already carries its own feature-test macro, on its second line:
#
#     #define _GNU_SOURCE          (PreInit.c:2)
#     #define _FILE_OFFSET_BITS 64 (PreInit.c:3)
#
# GCC turns -D_GNU_SOURCE into "#define _GNU_SOURCE 1". A later bare
# "#define _GNU_SOURCE" in the source is a redefinition with a different
# replacement list, which is not the benign kind C11 6.10.3p2 allows, so
# -Werror makes it fatal:
#
#     PreInit.c:2: error: "_GNU_SOURCE" redefined [-Werror]
#     <command-line>: note: this is the location of the previous definition
#
# -D_FILE_OFFSET_BITS=64 IS still passed and is harmless: the source defines it
# to the same 64, and a redefinition with an identical replacement list is the
# one case the standard does permit, so GCC says nothing. It stays because
# sha256.c is a second translation unit in the same command and has no such
# define of its own, and because the installer objects are compiled with it
# and never define it themselves.
#
# This build depends on the source-side _GNU_SOURCE staying bare-and-first.
# A bare define is enough: all 134 places musl tests _GNU_SOURCE use
# defined() or #ifdef, and none tests its value, so the GNU extensions
# PreInit.c asks for (MS_*, BLKROGET and friends) are exposed exactly as they
# were under -D_GNU_SOURCE. The check below proves the define is still there
# rather than trusting that it is.
preinit_flags="-std=gnu11 -Wall -Wextra -Werror -Wno-unused-function"
preinit_flags="$preinit_flags -Wno-error=format-truncation"
preinit_flags="$preinit_flags -D_FILE_OFFSET_BITS=64"

# Guard the two assumptions the flags above rest on. If upstream ever guards
# its own define with #ifndef, or drops it, the command line would have to
# change with it -- and a silent drop here would only show up as a missing
# MS_* macro in a later compile error, far from the cause.
if ! grep -qE '^[[:space:]]*#[[:space:]]*define[[:space:]]+_GNU_SOURCE[[:space:]]*$' \
        "$preinit_dir/PreInit.c"; then
    echo "PreInit.c no longer has a bare '#define _GNU_SOURCE' of its own;" >&2
    echo "build-preinit.sh deliberately does not pass -D_GNU_SOURCE because of it." >&2
    echo "Read the flags comment in build-preinit.sh before changing either side." >&2
    exit 1
fi
if grep -qE '^[[:space:]]*#[[:space:]]*ifndef[[:space:]]+_GNU_SOURCE' \
        "$preinit_dir/PreInit.c"; then
    echo "PreInit.c now guards its _GNU_SOURCE with #ifndef, so passing" >&2
    echo "-D_GNU_SOURCE on the command line would stop being a redefinition." >&2
    echo "Re-read the flags comment in build-preinit.sh and update both sides." >&2
    exit 1
fi
echo "  PreInit.c defines _GNU_SOURCE itself; no -D_GNU_SOURCE on the command line"

echo "[preinit 4/7] compiling pw3-testfile-init with musl"
# shellcheck disable=SC2086
run_logged preinit-compile.log "$MUSL" -static -O2 $preinit_flags \
    -DREADOM_EXPECTED_RELEASE_SUFFIX="\"$EXPECTED_RELEASE_SUFFIX\"" \
    -isystem "$UAPI/include" \
    -I "$preinit_dir" -I "$stage/device/amazon/pw3" \
    -I "$SHIM" -I "$SHA256_DIR" \
    "$preinit_dir/PreInit.c" "$SHA256_DIR/sha256.c" \
    -o "$ARTIFACTS/pw3-testfile-init"
echo "  $ARTIFACTS/pw3-testfile-init"

echo "[preinit 5/7] the C-01 regression and the SHA-256 known-answer test"
# src/kv-preinit-release-test.c includes PreInit.c with main renamed and calls
# the real parse_config(). Four C-01 cases: the port kernel is accepted, the
# stock kernel is refused, the upstream PW3 suffix is refused, and a release
# safe_release() rejects is refused. Then six FIPS 180-2 SHA-256 vectors
# through both the one-shot and the incremental entry point, because the
# SHA-256 here is a wrapper around a different implementation than the one
# PreInit.c was written against.
# shellcheck disable=SC2086
run_logged preinit-test-compile.log "$MUSL" -static -O2 $preinit_flags \
    -DREADOM_EXPECTED_RELEASE_SUFFIX="\"$EXPECTED_RELEASE_SUFFIX\"" \
    -isystem "$UAPI/include" \
    -I "$preinit_dir" -I "$stage/device/amazon/pw3" \
    -I "$SHIM" -I "$SHA256_DIR" \
    "$repo/src/kv-preinit-release-test.c" "$SHA256_DIR/sha256.c" \
    -o "$ARTIFACTS/kv-preinit-release-test"

"$qemu" "$ARTIFACTS/kv-preinit-release-test" | tee "$ARTIFACTS/c01-release-check.txt"
if ! grep -q 'c01_release_check=PASSED' "$ARTIFACTS/c01-release-check.txt"; then
    echo "the C-01 regression test did not pass" >&2
    exit 1
fi
if ! grep -q 'sha256_kat=PASSED' "$ARTIFACTS/c01-release-check.txt"; then
    echo "the SHA-256 known-answer test did not pass; the shim is wrong" >&2
    exit 1
fi
echo "  the stock release is still refused, the port release is accepted,"
echo "  and SHA-256 matches the published FIPS 180-2 vectors"

echo "[preinit 6/7] compiling the installer objects"
# There is no pressure-key helper any more. Patch 1058 leaves fsr_keypad's
# event_enable set, so the pads report as soon as the module is insmod'ed and
# nothing has to open /dev/keypad -- which on the device the helper could not
# do anyway: /dev/keypad falls to the default u:object_r:device:s0 and no rule
# in the policy grants the pw3_init_check domain chr_file
# { open read write ioctl } on it, so open() returned EACCES.
#
# src/kv-fsr-enable.c is left in the tree, unreferenced, as the record of what
# the port used to ship. Nothing builds it, injects it or checks for it.

if [ -d "$PORT/installer/install" ]; then
    installer_stage="$WORK/installer"
    rm -rf "$installer_stage"
    cp -a "$PORT/installer/install" "$installer_stage"
    # The include path is upstream's own, minus the two directories that do not
    # exist yet: build_launcher.py passes -I out -I <screens> -I <zstd lib>, and
    # all three are produced by the payload step, which runs after this script.
    # The three that do exist are the ones build_launcher.py names for the
    # installer specifically -- installer/unpack, device/amazon/pw3/preinit and
    # the report directory.
    #
    # No kernel headers are passed on purpose: that is what upstream does, and
    # fatcheck.c's own __has_include fallback is what makes it compile without
    # them.
    installer_dirs="$installer_stage"
    for extra in "$PORT/installer/unpack" "$PORT/device/amazon/pw3/report" \
                 "$PORT/device/amazon/pw3/preinit"; do
        if [ -d "$extra" ]; then
            installer_dirs="$installer_dirs $extra"
        fi
    done
    installer_includes=""
    for dir in $installer_dirs; do
        installer_includes="$installer_includes -I $dir"
    done

    # Two of the four sources cannot be compiled at this point in the pipeline
    # and never could be. kindle.c includes screen.h, which includes screens.h;
    # screen.c includes screens-data.h and zstd.h. All three headers are written
    # by the payload step -- screens.h and screens-data.h into the screens
    # directory, zstd.h by unpacking the pinned archive -- so asking for them
    # here fails on a header that is not missing by mistake. build_launcher.py
    # compiles all four itself, with those directories on the include path, so
    # deferring them loses nothing: this step is a compile check of what can be
    # checked here, and the objects it produces are not linked by anything.
    for source in install.c kindle.c screen.c fatcheck.c; do
        if [ ! -f "$installer_stage/$source" ]; then
            echo "  skipping $source (not in this checkout)"
            continue
        fi
        case "$source" in
            kindle.c) needs="screens.h" ;;
            screen.c) needs="screens-data.h zstd.h" ;;
            *)        needs="" ;;
        esac
        deferred=""
        for header in $needs; do
            found=0
            for dir in $installer_dirs; do
                if [ -f "$dir/$header" ]; then
                    found=1
                    break
                fi
            done
            [ "$found" = 1 ] || deferred="$deferred $header"
        done
        if [ -n "$deferred" ]; then
            echo "  deferring $source to build-kv-entry.sh: it needs$deferred,"
            echo "  which the payload step generates after this script runs"
            continue
        fi
        # Only -D_FILE_OFFSET_BITS=64 here, and no -D_GNU_SOURCE: install.c and
        # fatcheck.c both carry a bare '#define _GNU_SOURCE' on their own
        # second line, exactly as PreInit.c does, so passing it here would be
        # the same redefinition error this step already avoids above. Nothing
        # in these two sources defines _FILE_OFFSET_BITS, so that one is the
        # only definition they get.
        # shellcheck disable=SC2086
        run_logged "installer-$source.log" "$MUSL" -std=gnu11 -O2 \
            -Wall -Wextra -Werror -c \
            -D_FILE_OFFSET_BITS=64 \
            $installer_includes \
            "$installer_stage/$source" \
            -o "$ARTIFACTS/installer-$source.o"
        echo "  compiled $source"
    done
else
    echo "  no installer sources under $PORT; skipping" >&2
fi

echo "[preinit 7/7] the ABI gate"
# A binary that has to run on a 3.0.35 kernel must be a plain static ARM
# executable. Each of these is a failure that would otherwise only show up on
# the device, after a flash:
#
#   no INTERP          a program with a PT_INTERP needs a dynamic loader, and
#                      the ramdisk this runs in has none.
#   no NT_GNU_ABI_TAG  glibc tags every binary with the minimum kernel it
#                      needs, 3.2.0 since glibc 2.34. Linux 3.0.35 refuses such
#                      a binary with "FATAL: kernel too old" before it runs, and
#                      qemu on the runner does not reproduce that because the
#                      host kernel is new enough.
#   ET_EXEC            musl-gcc links Scrt1.o, which is not a self-relocating
#                      start file -- that is rcrt1.o -- so a static ET_DYN
#                      would not start. Checked on the two binaries that go to
#                      the device; the test binary only ever runs under qemu.
check_abi() {
    _bin="$1"
    _device="$2"
    _hdr=$("$readelf_bin" -h "$_bin")
    if ! printf '%s\n' "$_hdr" | grep -qE '^[[:space:]]*Machine:[[:space:]]+ARM'; then
        echo "$_bin is not an ARM executable" >&2
        return 1
    fi
    if [ "$_device" = device ]; then
        if ! printf '%s\n' "$_hdr" | grep -qE '^[[:space:]]*Type:[[:space:]]+EXEC'; then
            echo "$_bin is not ET_EXEC; musl-gcc links Scrt1.o, which does not" >&2
            echo "self-relocate, so a static ET_DYN would not start on the device" >&2
            return 1
        fi
    fi
    if "$readelf_bin" -lW "$_bin" | grep -qE '^[[:space:]]*INTERP[[:space:]]'; then
        echo "$_bin carries a PT_INTERP; it is not a static executable" >&2
        return 1
    fi
    _notes=$("$readelf_bin" -n "$_bin" 2>/dev/null || true)
    case "$_notes" in
        *NT_GNU_ABI_TAG*|*"OS: Linux, ABI:"*)
            echo "$_bin carries an NT_GNU_ABI_TAG note, so it was linked against glibc." >&2
            echo "glibc 2.35 asks for kernel 3.2.0 and this device runs 3.0.35:" >&2
            echo "the kernel refuses it with \"FATAL: kernel too old\" before it runs." >&2
            return 1 ;;
    esac
    echo "  $(basename "$_bin"): ARM, no INTERP, no NT_GNU_ABI_TAG"
    return 0
}

check_abi "$ARTIFACTS/pw3-testfile-init" device
check_abi "$ARTIFACTS/kv-preinit-release-test" host

# The entry's ramdisk is checked by the upstream project's own
# pack.verify_ramdisk(), which requires the storage entry to carry exactly one
# of the reviewed contract strings, and boot/build_entry.py refuses a storage
# entry that does not carry the current one. Both of those run in
# scripts/build-kv-entry.sh, steps 6 and 7, hours after this one -- so the same
# requirement is checked here, against the binary that was just built, and read
# from the same library rather than from a copy of the string.
python3 - "$ARTIFACTS/pw3-testfile-init" "$PORT/tools/preinit-pack/pack.py" <<'PY'
import importlib.util
import sys
from pathlib import Path

binary = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location('pack', Path(sys.argv[2]))
pack = importlib.util.module_from_spec(spec)
sys.modules['pack'] = pack
spec.loader.exec_module(pack)
data = binary.read_bytes()
carried = [m.decode() for m in pack.TESTFILE_CONTRACTS if m in data]
if len(carried) != 1:
    sys.exit('%s carries %d reviewed entry contract strings (%s); pack.verify_ramdisk() '
             'requires exactly one' % (binary.name, len(carried), ', '.join(carried) or 'none'))
if pack.CURRENT_TESTFILE_CONTRACT not in data:
    sys.exit('%s carries a contract string, but not the current one build_entry.py '
             'requires' % binary.name)
print('  pw3-testfile-init carries exactly one reviewed entry contract string')
PY

python3 - "$ARTIFACTS" "$EXPECTED_RELEASE_SUFFIX" "$UAPI" <<'PY'
import hashlib, json, sys
from pathlib import Path

artifacts = Path(sys.argv[1])
suffix = sys.argv[2]
uapi = sys.argv[3]
wanted = ('pw3-testfile-init', 'kv-preinit-release-test')
files = {}
for path in sorted(artifacts.iterdir()):
    if not path.is_file():
        continue
    if path.suffix == '.o' or path.name in wanted:
        files[path.name] = {'bytes': path.stat().st_size,
                            'sha256': hashlib.sha256(path.read_bytes()).hexdigest()}
result = {
    'schema': 'kv-readom-phase2-preinit-build-v3',
    'expected_release_suffix': suffix,
    'c01_patch_applied': True,
    'hardcoded_pw3_suffix_removed': True,
    'c01_regression': 'ran the compiled parse_config() under qemu-arm-static: '
                      'port release accepted, stock release refused, PW3 suffix refused, '
                      'unsafe release refused',
    'sha256_kat': 'six FIPS 180-2 vectors through the one-shot and the incremental entry '
                  'points, compared with the published digests',
    'sha256_implementation': 'handoff_compile_check/handoff/sha256.c wrapped by '
                             'src/openssl-shim/openssl/sha.h',
    'openssl_linked': False,
    'libc': 'musl 1.2.5, static',
    'uapi_headers': uapi,
    'abi_gate': {
        'checked': ['pw3-testfile-init', 'kv-preinit-release-test'],
        'requires': ['Machine: ARM', 'no PT_INTERP', 'no NT_GNU_ABI_TAG',
                     'ET_EXEC on the device binary'],
        'why': 'glibc 2.35 tags binaries with NT_GNU_ABI_TAG 3.2.0 and Linux 3.0.35 '
               'refuses them with "FATAL: kernel too old"; qemu on the runner does '
               'not reproduce that because the host kernel is new enough',
    },
    'artifacts': files,
    'device_flashing_performed': False,
}
(artifacts / 'preinit-build-result.json').write_text(json.dumps(result, indent=2) + '\n')
print(json.dumps({'built': sorted(files), 'suffix': suffix}, indent=2))
PY

echo "preinit, helper and installer objects built. Artifacts: $ARTIFACTS"
