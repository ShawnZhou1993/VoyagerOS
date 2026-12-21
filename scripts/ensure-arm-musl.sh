#!/usr/bin/env bash
# Materialize a static ARM cross-compilation environment on an Ubuntu 22.04
# runner, so the readom boot programs and the port's own helper really compile
# here instead of stopping on a missing build-VM path.
#
# Nothing here is invented: every input is either pinned by the readom tree's
# own source-lock.json (musl) or comes out of the signed Ubuntu archive (the C
# compiler). No third-party prebuilt tarball is used, because a hash for one
# could only be quoted, never verified from this tree.
#
#   musl-gcc        upstream hardcodes /home/builder/toolchains/musl-arm/bin/
#                   musl-gcc in build_entry.py, build_launcher.py and
#                   build_unpack.py. That path is created here, so the upstream
#                   scripts run unpatched.
#   binutils        build_entry.py, build_module.py, audit_cache_boundary.py and
#                   derive_kernel_footprint.py all open
#                   /home/builder/toolchains/aosp-arm-gcc49/bin/. The pinned AOSP
#                   gcc 4.9 toolchain is linked there under both of its prefixes.
#   build-VM paths  /home/builder/pw3-entry, /home/builder/pw3-boot-module and
#                   the kernel tree, kernel output and exported kernel the
#                   footprint formula reads by absolute path.
#
# There is deliberately no libcrypto step. PreInit.c needs SHA-256 and gets it
# from src/openssl-shim/openssl/sha.h, which wraps the public-domain
# implementation this repository already ships and that the upstream launcher
# helper is itself linked against. The step that used to build a static ARM
# libcrypto.a here had to run OpenSSL's Configure, and that is what failed:
#
#   Ubuntu 22.04 ships OpenSSL 3.0.2. Its Configure has no "quic" in
#   @disablables -- QUIC only arrives in OpenSSL 3.2 -- so "no-quic" lands in
#   %unsupported_options and Configure dies with
#       ***** Unsupported options: no-quic
#   Configure is a Perl program and a Perl die exits 255, which is exactly the
#   exit code the run died with. Every byte of that message went into
#   build/openssl-configure.log, which the workflow's "Upload build logs" step
#   does not collect, so the job showed no error at all.
#
# Removing the dependency removes the failure mode. Tuning the option list
# would only move it to the next OpenSSL release.
#
# There is deliberately no hand-written musl-gcc either. An earlier version of
# this script wrote a one-line wrapper that pointed at
# $MUSL_PREFIX/lib/musl-gcc.specs and did so unconditionally, so the wrapper
# existed even when musl had built no specs file for it to name. That is what
# produced
#
#   arm-linux-gnueabihf-gcc: fatal error: cannot read spec file
#   '.../build/toolchain/musl-arm/lib/musl-gcc.specs': No such file or directory
#
# at [preinit 4/7], two scripts later. musl's configure decides whether to build
# the wrapper at all, and on the default "auto" it decides by compiling a
# program that includes <stdlib.h> -- which the cross libc headers, a Recommends
# rather than a Depends of gcc-arm-linux-gnueabihf, used not to provide under
# --no-install-recommends. configure then wrote an empty ALL_TOOLS and TOOL_LIBS
# into config.mak, overriding the Makefile's own defaults, and make install
# produced a prefix with no specs file in it while reporting success.
#
# The wrapper is musl's own now, asked for by name with --enable-wrapper=gcc,
# the package that supplies the probe's header is named explicitly, and step 6
# compiles and runs a program through both paths upstream opens before this
# script is allowed to finish.
#
# Every command whose output is captured writes its log under $OUT, which the
# workflow uploads, and a failure prints the last 80 lines to stderr as well.
#
# Runs on a Linux host. It never touches a Kindle and names no block device.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)
PORT=${PORT:-$repo/upstream_readom}
WORK=${WORK:-$repo/build}
OUT=${OUT:-$repo/out}
ARTIFACTS=${ARTIFACTS:-$OUT/artifacts}
TOOLCHAIN=${TOOLCHAIN:-$repo/build/toolchain}
# The pinned AOSP gcc 4.9 toolchain the kernel itself was built with. It is a
# different directory from TOOLCHAIN above, which holds only the ARM static
# environment this script builds.
KERNEL_TOOLCHAIN=${KERNEL_TOOLCHAIN:-$repo/toolchain}
MUSL_PREFIX="$TOOLCHAIN/musl-arm"
CACHE=${CACHE:-$repo/build/upstream-cache}

if [ "$(uname -s)" != Linux ]; then
    echo "A case-sensitive Linux filesystem is required (not Windows NTFS)." >&2
    exit 1
fi
if [ "$(id -u)" = 0 ]; then SUDO=""; else SUDO="sudo"; fi

mkdir -p "$WORK" "$TOOLCHAIN" "$CACHE" "$OUT"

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

# ---------------------------------------------------------------- packages --
echo "[toolchain 1/6] the ARM C compiler from the signed Ubuntu archive"
# The archive's own Release signature and per-package SHA-256 are the integrity
# anchor here; they are stronger than a hash quoted for a tarball from a
# third-party host, because apt verifies them on every fetch.
#
# libc6-dev-armhf-cross is named explicitly and not left to a Recommends. musl's
# configure decides whether to build the gcc wrapper by compiling
#
#     #include <stdlib.h>
#     #if ! __GLIBC__
#     #error no
#     #endif
#
# with $CC, and that header comes from this package. Without it the probe fails,
# configure prints "checking for toolchain wrapper to build... none", and
# lib/musl-gcc.specs is never built. See the step below.
#
# This script is run again by the entry step, which only needs the build-VM
# paths; the packages are already there then, and a second apt-get update would
# cost a minute for nothing.
need_packages=0
command -v arm-linux-gnueabihf-gcc > /dev/null 2>&1 || need_packages=1
command -v qemu-arm-static > /dev/null 2>&1 || need_packages=1
dpkg -s libc6-dev-armhf-cross > /dev/null 2>&1 || need_packages=1
if [ "$need_packages" = 1 ]; then
    run_logged apt-update.log $SUDO apt-get update
    run_logged apt-install.log $SUDO apt-get install -y --no-install-recommends \
        build-essential gcc-arm-linux-gnueabihf binutils-arm-linux-gnueabihf \
        libc6-dev-armhf-cross qemu-user-static ca-certificates curl
fi

CROSS_GCC=$(command -v arm-linux-gnueabihf-gcc)
CROSS_AR=$(command -v arm-linux-gnueabihf-ar)
CROSS_RANLIB=$(command -v arm-linux-gnueabihf-ranlib)
CROSS_NM=$(command -v arm-linux-gnueabihf-nm)
echo "  $CROSS_GCC"
"$CROSS_GCC" --version | head -1

# --------------------------------------------------------------------- musl --
echo "[toolchain 2/6] musl, from the tarball source-lock.json pins"
# The version, URL and SHA-256 are read out of the tree rather than written
# here, so a lock update cannot leave this script building an older musl.
MUSL_URL=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["test_libc"]["source_url"])' \
    "$PORT/source-lock.json")
MUSL_SHA=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["test_libc"]["archive_sha256"])' \
    "$PORT/source-lock.json")
MUSL_VERSION=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["test_libc"]["version"])' \
    "$PORT/source-lock.json")
musl_tar="$CACHE/$(basename "$MUSL_URL")"
if [ ! -f "$musl_tar" ]; then
    curl -fL --retry 5 --retry-delay 5 -o "$musl_tar.part" "$MUSL_URL"
    mv "$musl_tar.part" "$musl_tar"
fi
echo "$MUSL_SHA  $musl_tar" | sha256sum -c -

# Both files are required, not just the wrapper. A wrapper whose specs file is
# missing is exactly the state this step used to leave behind, and it fails much
# later -- in build-preinit.sh, as
#
#   arm-linux-gnueabihf-gcc: fatal error: cannot read spec file
#   '.../build/toolchain/musl-arm/lib/musl-gcc.specs': No such file or directory
#
if [ ! -x "$MUSL_PREFIX/bin/musl-gcc" ] || [ ! -f "$MUSL_PREFIX/lib/musl-gcc.specs" ]; then
    musl_src="$WORK/musl-$MUSL_VERSION"
    rm -rf "$musl_src"
    mkdir -p "$musl_src"
    tar -xzf "$musl_tar" -C "$musl_src" --strip-components=1
    cd "$musl_src"
    # --enable-wrapper=gcc, not the default.
    #
    # musl's configure leaves the wrapper on "auto" and decides by compiling
    #
    #     #include <stdlib.h>
    #     #if ! __GLIBC__
    #     #error no
    #     #endif
    #
    # with $CC. When that fails it prints "checking for toolchain wrapper to
    # build... none" and leaves gcc_wrapper unset, so
    #
    #     tools="$tools obj/musl-gcc"
    #     tool_libs="$tool_libs lib/musl-gcc.specs"
    #
    # never run -- and config.mak then writes an EMPTY ALL_TOOLS and TOOL_LIBS,
    # which overrides the Makefile's own defaults. make builds no wrapper, make
    # install installs no lib/musl-gcc.specs, and the build still "succeeds".
    #
    # The probe fails whenever the cross libc headers are absent, which is what
    # --no-install-recommends used to cause: libc6-dev-armhf-cross is a
    # Recommends of gcc-arm-linux-gnueabihf, not a Depends. It is named in the
    # package list above now, and asking for the wrapper by name removes the
    # probe from the path entirely.
    run_logged musl-configure.log env CC="$CROSS_GCC" AR="$CROSS_AR" \
        RANLIB="$CROSS_RANLIB" NM="$CROSS_NM" \
        ./configure --target=arm-linux-musleabihf --prefix="$MUSL_PREFIX" \
            --disable-shared --enable-static --enable-wrapper=gcc
    run_logged musl-make.log make -j"$(nproc)"
    run_logged musl-install.log make install
    cd "$here"
fi

# The wrapper is musl's own: obj/musl-gcc, installed by install-tools, and it
# names the specs file by the libdir configure computed, so the two cannot drift
# apart the way a wrapper written here can.
#
# This step used to write its own one-line wrapper unconditionally. That is what
# produced the failure above: the wrapper was created whether or not the specs
# file it points at existed, so a build with no wrapper support still looked
# complete, and the mistake surfaced two scripts later as a fatal error with no
# context. Nothing is written here now; a missing file is an error.
if [ ! -x "$MUSL_PREFIX/bin/musl-gcc" ]; then
    echo "musl's make install did not produce $MUSL_PREFIX/bin/musl-gcc" >&2
    echo "configure was given --enable-wrapper=gcc, so the wrapper is not optional;" >&2
    echo "read $OUT/musl-configure.log for the 'toolchain wrapper to build' line" >&2
    exit 1
fi
if [ ! -f "$MUSL_PREFIX/lib/musl-gcc.specs" ]; then
    echo "musl's make install did not produce $MUSL_PREFIX/lib/musl-gcc.specs" >&2
    echo "bin/musl-gcc exists and names this file by absolute path, so every" >&2
    echo "compilation through the wrapper would fail with 'cannot read spec file'" >&2
    exit 1
fi
echo "  $MUSL_PREFIX/bin/musl-gcc"
echo "  $MUSL_PREFIX/lib/musl-gcc.specs"

# --------------------------------------------------- the path upstream wants --
echo "[toolchain 3/6] the build-VM paths upstream hardcodes"
# build_entry.py, build_launcher.py and build_unpack.py all open
# /home/builder/toolchains/musl-arm/bin/musl-gcc, and build_entry.py,
# build_module.py, boot/handoff/audit_cache_boundary.py and
# boot/handoff/derive_kernel_footprint.py all open
# /home/builder/toolchains/aosp-arm-gcc49/bin/arm-linux-androideabi-*. Making
# those paths exist is cheaper and safer than patching four upstream scripts,
# and it keeps every patch this port carries about behaviour rather than about
# where the build VM keeps its files.
$SUDO mkdir -p /home/builder/toolchains
if [ ! -e /home/builder/toolchains/musl-arm ]; then
    $SUDO ln -s "$MUSL_PREFIX" /home/builder/toolchains/musl-arm
fi
$SUDO mkdir -p /home/builder/toolchains/aosp-arm-gcc49/bin \
    /home/builder/pw3-entry /home/builder/pw3-build /home/builder/pw3-boot-module
$SUDO chmod 0777 /home/builder/pw3-entry /home/builder/pw3-build /home/builder/pw3-boot-module
echo "  /home/builder/toolchains/musl-arm -> $MUSL_PREFIX"

# ----------------------------------------------------------------- binutils --
echo "[toolchain 4/6] the AOSP binutils prefix the boot scripts open"
# The kernel build already materializes the pinned AOSP gcc 4.9 toolchain; the
# boot scripts want its binutils under the build VM's own directory. They are
# linked rather than copied, so the toolchain pin stays the single source of
# truth. arm-linux-androidkernel- is the trimmed wrapper subset kbuild itself
# calls, and build_module.py hands that prefix to make as CROSS_COMPILE.
bindir=/home/builder/toolchains/aosp-arm-gcc49/bin
for tool in gcc as ld ar nm objcopy objdump strip readelf; do
    for prefix in arm-linux-androideabi- arm-linux-androidkernel-; do
        target="$KERNEL_TOOLCHAIN/bin/$prefix$tool"
        if [ -x "$target" ]; then
            $SUDO ln -sf "$target" "$bindir/$prefix$tool"
        fi
    done
done
# readelf, nm, objdump and strip are the four the boot scripts name directly,
# and the AOSP prebuilt does not carry every one of them under both prefixes.
# The Ubuntu cross binutils read the same ELF, so they fill the gaps.
for tool in readelf nm objdump strip; do
    if [ ! -e "$bindir/arm-linux-androideabi-$tool" ]; then
        fallback=$(command -v "arm-linux-gnueabihf-$tool" || true)
        if [ -n "$fallback" ]; then
            $SUDO ln -sf "$fallback" "$bindir/arm-linux-androideabi-$tool"
        fi
    fi
    if [ ! -e "$bindir/arm-linux-androideabi-$tool" ]; then
        echo "no $bindir/arm-linux-androideabi-$tool; the kernel toolchain step must run first" >&2
        exit 1
    fi
done
if [ ! -e "$bindir/arm-linux-androidkernel-gcc" ]; then
    echo "no $bindir/arm-linux-androidkernel-gcc; build_module.py hands that prefix to make" >&2
    exit 1
fi
echo "  $bindir"

# ------------------------------------------------- the kernel tree and export --
echo "[toolchain 5/6] the kernel tree and export the footprint formula reads"
# build_entry.py and boot/handoff/derive_kernel_footprint.py both open
# /home/builder/pw3-build/linux-android-core, and the footprint formula reads
# the kernel's own output directory and the exported kernel from fixed paths as
# well. Those three are this repository's real directories; linking them is
# what lets the upstream formula run here without editing it.
#
# A link is only made when the target already exists: this script also runs
# before the kernel build, and a dangling link there would be worse than none.
link_build_vm_path() {
    _link="$1"
    _target="$2"
    if [ ! -e "$_target" ]; then
        echo "  $_target does not exist yet; $_link is left for the step that creates it"
        return 0
    fi
    if [ -e "$_link" ] && [ ! -L "$_link" ]; then
        echo "  $_link exists and is not a link; leaving it alone" >&2
        return 0
    fi
    $SUDO rm -f "$_link"
    $SUDO ln -s "$_target" "$_link"
    echo "  $_link -> $_target"
}
$SUDO mkdir -p /mnt/build-share
link_build_vm_path /home/builder/pw3-build/linux-android-core "$WORK/linux-android-core"
link_build_vm_path /home/builder/pw3-build/out-android-core "$OUT"
# The handoff module's own tree. boot/profiles/voyage-5.13.6.json names
# linux-stock as module_kernel_source because the module is loaded into the
# STOCK kernel the device is already running, and kbuild stamps the release it
# was built against into the module's vermagic. A module built against the
# Android tree is stamped with the Android release and the stock kernel refuses
# it with -ENOEXEC before module_init runs.
link_build_vm_path /home/builder/pw3-build/linux-stock "$WORK/linux-stock"
link_build_vm_path /home/builder/pw3-build/out-stock "$WORK/out-stock"
link_build_vm_path /mnt/build-share/android-core-kernel "$ARTIFACTS"

# ------------------------------------------------------------ the gate itself --
echo "[toolchain 6/6] the toolchain gate"
# Every earlier step is satisfied by a file existing. That is not the same as
# the toolchain working, and the difference is what cost the last run: a wrapper
# was present, the specs file it names was not, and nothing here noticed until a
# later script tried to compile with it.
#
# So this step compiles and runs a program through both paths upstream opens --
# the prefix itself and the build-VM link -- and asserts the three files the
# wrapper and the static link depend on. A failure here stops this script, with
# its output in $OUT and its last 80 lines on stderr, rather than surfacing as a
# fatal error from a compiler three scripts later.
for required in \
    "$MUSL_PREFIX/lib/musl-gcc.specs" \
    "$MUSL_PREFIX/lib/libc.a" \
    "$MUSL_PREFIX/lib/crt1.o"
do
    if [ ! -f "$required" ]; then
        echo "the toolchain is incomplete: $required is missing" >&2
        exit 1
    fi
    echo "  $required"
done

qemu=$(command -v qemu-arm-static || true)
if [ -z "$qemu" ]; then
    echo "qemu-arm-static is not available; the toolchain gate cannot run" >&2
    exit 1
fi

gate_src="$WORK/toolchain-gate.c"
cat > "$gate_src" <<'EOF'
int main(void) { return 0; }
EOF

# The second path is the one build_entry.py and build_launcher.py hardcode, so
# it is tested rather than assumed to be the same file reached another way.
gate_index=0
for wrapper in "$MUSL_PREFIX/bin/musl-gcc" /home/builder/toolchains/musl-arm/bin/musl-gcc; do
    gate_index=$((gate_index + 1))
    if [ ! -x "$wrapper" ]; then
        echo "no $wrapper to test" >&2
        exit 1
    fi
    gate_bin="$WORK/toolchain-gate-$gate_index"
    echo "  $wrapper"
    run_logged "toolchain-gate-$gate_index-compile.log" \
        "$wrapper" -static -O2 "$gate_src" -o "$gate_bin"
    # qemu exits with the program's own status, so a program that compiled and
    # linked but cannot start -- a wrong ABI, a missing interpreter -- fails here
    # instead of on the device.
    run_logged "toolchain-gate-$gate_index-run.log" "$qemu" "$gate_bin"
    echo "    compiled and ran under qemu-arm-static, exit 0"
done

python3 - "$TOOLCHAIN" "$MUSL_VERSION" "$MUSL_SHA" <<'PY'
import json, os, sys
from pathlib import Path

toolchain, musl_version, musl_sha = sys.argv[1], sys.argv[2], sys.argv[3]
receipt = {
    'schema': 'kv-readom-phase2-arm-toolchain-v3',
    'cross_gcc': os.path.realpath(os.popen('command -v arm-linux-gnueabihf-gcc').read().strip() or ''),
    'musl_version': musl_version,
    'musl_archive_sha256': musl_sha,
    'musl_prefix': str(Path(toolchain) / 'musl-arm'),
    'musl_wrapper': 'musl\'s own obj/musl-gcc, installed by install-tools; no wrapper is written '
                    'by this repository, because one that names a specs file which was never '
                    'built fails later with "cannot read spec file" and no context',
    'musl_wrapper_configure_flag': '--enable-wrapper=gcc',
    'musl_wrapper_why': 'configure\'s default is auto, and it decides by compiling a program that '
                        'includes <stdlib.h>; without libc6-dev-armhf-cross the probe fails, '
                        'gcc_wrapper stays unset, and config.mak writes an empty ALL_TOOLS and '
                        'TOOL_LIBS that overrides the Makefile defaults, so no specs file is ever '
                        'built or installed while the build still reports success',
    'toolchain_gate': {
        'asserted': ['lib/musl-gcc.specs', 'lib/libc.a', 'lib/crt1.o'],
        'compiled_and_ran': ['<prefix>/bin/musl-gcc', '/home/builder/toolchains/musl-arm/bin/musl-gcc'],
        'under': 'qemu-arm-static, exit status of the program itself',
        'program': 'int main(void) { return 0; }',
    },
    'sha256_implementation': 'handoff_compile_check/handoff/sha256.c (Brad Conte, public domain), '
                             'wrapped by src/openssl-shim/openssl/sha.h',
    'openssl_linked': False,
    'openssl_note': 'the static ARM libcrypto.a step was removed; OpenSSL 3.0.2 Configure rejects '
                    'no-quic and a Perl die exits 255 with its output in a log nothing collected',
    'upstream_musl_path_materialized': '/home/builder/toolchains/musl-arm/bin/musl-gcc',
    'upstream_binutils_prefix_materialized':
        '/home/builder/toolchains/aosp-arm-gcc49/bin/arm-linux-androideabi-',
    'upstream_build_vm_paths': [
        '/home/builder/pw3-entry',
        '/home/builder/pw3-build',
        '/home/builder/pw3-boot-module',
        '/home/builder/pw3-build/linux-android-core',
        '/home/builder/pw3-build/out-android-core',
        '/home/builder/pw3-build/linux-stock',
        '/home/builder/pw3-build/out-stock',
        '/mnt/build-share/android-core-kernel',
    ],
    'logs': 'every captured command writes to $OUT; a failure prints the last 80 lines to stderr',
    'device_flashing_performed': False,
}
Path(toolchain, 'arm-toolchain-result.json').write_text(json.dumps(receipt, indent=2) + '\n')
print(json.dumps(receipt, indent=2))
PY

echo "ARM static cross-compilation environment ready."
