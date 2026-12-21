#!/usr/bin/env bash
# Build the Kindle Voyage 5.13.6 android-core kernel, compile the handoff
# module against the official profile, and check the module set the port needs.
#
# Runs on a case-sensitive Linux host (a GitHub Actions runner). It never
# touches a Kindle: nothing is flashed, no boot data is read or written, and no
# block device is named anywhere in this script or in its output.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)
lock="$repo/config/kv-build-lock.json"

# Phase 2 makes the handoff module mandatory. It used to be optional, and
# KV_REQUIRE_HANDOFF=1 turned the record-and-continue path back into a
# failure; now there is no record-and-continue path left, so the variable is
# no longer consulted. It is still exported, because a workflow that sets it to
# 0 and expects a green run without a module should be told it is wrong rather
# than quietly getting one.
if [ "${KV_REQUIRE_HANDOFF:-1}" != "1" ]; then
    echo "KV_REQUIRE_HANDOFF must be 1 in phase 2; the handoff module is no longer optional." >&2
    exit 1
fi
export KV_REQUIRE_HANDOFF=1

JOBS=${JOBS:-6}
WORK=${WORK:-$repo/build}
OUT=${OUT:-$repo/out}
ARTIFACTS=${ARTIFACTS:-$OUT/artifacts}
HANDOFF_OUT=${HANDOFF_OUT:-$OUT/handoff}
GPL_DIR=${GPL_DIR:-$repo/gpl_sources}
TOOLCHAIN=${TOOLCHAIN:-$repo/toolchain}

if [ "$(uname -s)" != Linux ]; then
    echo "A case-sensitive Linux filesystem is required (not Windows NTFS)." >&2
    exit 1
fi

# The 5.13.6 tree has 13 groups of paths that differ only by case; a
# case-insensitive filesystem would silently merge them.
case_dir=$(mktemp -d)
trap 'rm -rf "$case_dir"' EXIT
: > "$case_dir/xt_connmark_h_lower"
if [ -e "$case_dir/XT_CONNMARK_H_LOWER" ]; then
    echo "Filesystem is case-insensitive; refusing to unpack Linux 3.0.35 here." >&2
    exit 1
fi

lock_value() {
    python3 - "$lock" "$1" <<'PY'
import json, sys
value = json.load(open(sys.argv[1]))
for key in sys.argv[2].split('.'):
    value = value[key]
print(value)
PY
}

defconfig=$(lock_value defconfig)
gpl_url=$(lock_value gpl_archive.url)
gpl_sha=$(lock_value gpl_archive.sha256)
gpl_inner=$(lock_value gpl_archive.inner_member)
gpl_inner_sha=$(lock_value gpl_archive.inner_sha256)
cross_prefix=$(lock_value cross_compiler.prefix)
build_user=$(lock_value kbuild_env.user)
build_host=${KV_BUILD_HOST:-$(lock_value kbuild_env.host)}
build_version=$(lock_value kbuild_env.version)
build_timestamp=$(lock_value kbuild_env.timestamp)
kcflags=$(lock_value kbuild_env.kcflags)

mkdir -p "$WORK" "$OUT" "$ARTIFACTS" "$HANDOFF_OUT" "$GPL_DIR"

echo "[1/8] the official 5.13.6 GPL archive (fetched, never committed)"
gpl="$GPL_DIR/$(basename "$gpl_url")"
if [ ! -f "$gpl" ]; then
    curl -fL --retry 5 --retry-delay 5 -o "$gpl.part" "$gpl_url"
    mv "$gpl.part" "$gpl"
fi
echo "$gpl_sha  $gpl" | sha256sum -c -

echo "[2/8] unpacking the kernel tree"
inner="$WORK/$gpl_inner"
if [ ! -f "$inner" ]; then
    tar -xzf "$gpl" -C "$WORK" "$gpl_inner"
fi
echo "$gpl_inner_sha  $inner" | sha256sum -c -
SRC="$WORK/linux-android-core"
if [ ! -d "$SRC" ]; then
    mkdir -p "$SRC"
    tar --no-same-owner -xzf "$inner" -C "$SRC"
fi
# Before anything is patched: is this tree byte-for-byte the archive phase 1 read?
python3 "$repo/scripts/verify_tree_hash.py" --lock "$lock" --source "$SRC" --expect before

# The handoff module is loaded INTO THE STOCK KERNEL the device is already
# running -- 3.0.35-lab126 -- and never into the Android kernel this script
# builds. kbuild stamps the release it is built against into the module's
# .modinfo as `vermagic=`, and the running kernel refuses a module whose
# vermagic is not its own: check_modinfo() in kernel/module.c compares the two
# strings with strcmp() and returns -ENOEXEC, which the loader reports as
# errno 8 before module_init runs at all.
#
# Building the module against the Android tree therefore produced a module
# stamped `3.0.35-lab126-voyage-android81 preempt mod_unload ARMv7 p2v8 `
# that the stock kernel rejected with
#
#     pw3_first_kernel: version magic '...-voyage-android81 ...' should be
#     '3.0.35-lab126 preempt mod_unload ARMv7 p2v8 '
#
# -- the verbatim refusal from a Kindle Voyage on 5.13.6. So the module needs
# its own tree: the same archive, the same defconfig, and NO functional patch.
#
# This is a second extraction of the same archive rather than a copy of $SRC,
# because $SRC carries the 85 patches and the module must be built against the
# tree the device's kernel was built from. Only two patches are applied here
# and both are host-side build tooling -- kernel/timeconst.pl is a Perl script
# that no kernel image contains, and scripts/Kbuild.include is a make fragment
# that no compiled object contains. Neither can move a struct layout, a symbol
# name, or the vermagic string.
STOCK_SRC="$WORK/linux-stock"
STOCK_OUT="$WORK/out-stock"
if [ ! -d "$STOCK_SRC" ]; then
    mkdir -p "$STOCK_SRC"
    tar --no-same-owner -xzf "$inner" -C "$STOCK_SRC"
fi
# The same check the Android tree gets, on the same lock value: this tree is the
# archive as phase 1 read it, with nothing applied yet.
python3 "$repo/scripts/verify_tree_hash.py" --lock "$lock" --source "$STOCK_SRC" --expect before

# What the two build-tool patches may change is measured, not assumed. The digest
# below leaves out exactly the files those patches rewrite, so it can be compared
# with itself -- before the patches and after them -- and with nothing else.
#
# It is deliberately NOT compared with the lock's `before`. That digest covers
# all 42,058 files and this one covers 42,056, so the two can never be equal.
# Run #15 failed at this step for exactly that reason: the check took the
# 42,056-file number and compared it with the 42,058-file lock value.
#
# The baseline is taken BEFORE the patches land, because "the tree is the archive
# except for these two files" is only provable when the archive state was
# measured first. Taken afterwards it would compare the patched tree with itself.
STOCK_EXCL_BASELINE="$WORK/stock-tree-excl.before.json"
stock_excl_digest() {
    python3 - "$@" <<'PY'
import argparse, hashlib, json, os, re, sys
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('--source', type=Path, required=True)
parser.add_argument('--lock', type=Path, required=True)
parser.add_argument('--write-baseline', type=Path)
parser.add_argument('--baseline', type=Path)
parser.add_argument('patches', nargs='+', type=Path)
args = parser.parse_args()

if (args.write_baseline is None) == (args.baseline is None):
    sys.stderr.write('exactly one of --write-baseline and --baseline is required\n')
    raise SystemExit(1)

EXCLUDED = {'.pw3-applied-patches.json', '.pw3-applied-patches.tmp'}


def walk(root):
    for base, dirs, files in os.walk(root):
        dirs[:] = [d for d in dirs if d != '.git']
        for name in files:
            path = Path(base) / name
            if path.is_symlink() or not path.is_file():
                continue
            if name in EXCLUDED and path.parent == root:
                continue
            yield path.relative_to(root).as_posix(), path


def digest(root, skip):
    acc = hashlib.sha256()
    count = total = 0
    for rel, path in sorted(walk(root)):
        if rel in skip:
            continue
        data = path.read_bytes()
        count += 1
        total += len(data)
        acc.update(rel.encode('utf-8'))
        acc.update(b'\0')
        acc.update(hashlib.sha256(data).digest())
    return acc.hexdigest(), count, total


# The files the two patches touch, taken from the patches themselves rather than
# from a list written here: a third patch added to this step would show up.
touched = set()
for patch in args.patches:
    for line in patch.read_text(encoding='utf-8', errors='replace').splitlines():
        m = re.match(r'^\+\+\+ b/(\S+)', line) or re.match(r'^\+\+\+ (\S+)', line)
        if m and m.group(1) != '/dev/null':
            touched.add(m.group(1))
if not touched:
    sys.stderr.write('no +++ header was found in the patches, so there is nothing '
                     'to exclude and nothing to check\n')
    raise SystemExit(1)

actual, count, total = digest(args.source, touched)
excluded = sorted(touched)

if args.write_baseline is not None:
    files_before = json.loads(args.lock.read_text())['tree_hashes'].get('files_before')
    if files_before is None:
        sys.stderr.write('the lock carries no tree_hashes.files_before\n')
        raise SystemExit(1)
    # 42,058 - 2 = 42,056. A third patch added to this step, or one that creates
    # a file instead of rewriting it, moves this number and fails here rather
    # than silently weakening the check below.
    if count != files_before - len(touched):
        sys.stderr.write('excluding %s leaves %d files and the archive has %d; the '
                         'two patches do not touch exactly those files\n'
                         % (', '.join(excluded), count, files_before))
        raise SystemExit(1)
    record = {
        'schema': 'kv-readom-stock-tree-excl-v1',
        'what': 'the stock tree as the archive unpacked it, minus the files the '
                'two build-tool patches rewrite',
        'patched_files_excluded': excluded,
        'files': count,
        'bytes': total,
        'sha256': actual,
    }
    args.write_baseline.write_text(json.dumps(record, indent=2) + '\n')
    print(json.dumps(record, indent=2))
else:
    baseline = json.loads(args.baseline.read_text())
    if baseline.get('patched_files_excluded') != excluded:
        sys.stderr.write('the baseline was taken over %s and this run excludes %s\n'
                         % (baseline.get('patched_files_excluded'), excluded))
        raise SystemExit(1)
    report = {
        'schema': 'kv-readom-stock-tree-excl-v1',
        'what': 'the stock tree, with the two build-tool patches applied',
        'patched_files_excluded': excluded,
        'files': count,
        'bytes': total,
        'before_sha256': baseline['sha256'],
        'after_sha256': actual,
        'match': actual == baseline['sha256'],
    }
    print(json.dumps(report, indent=2))
    if actual != baseline['sha256']:
        sys.stderr.write('the stock tree differs from the archive in files the two '
                         'build-tool patches do not touch\n')
        raise SystemExit(1)
PY
}
stock_excl_digest --source "$STOCK_SRC" --lock "$lock" \
    --write-baseline "$STOCK_EXCL_BASELINE" \
    "$repo/patches/0001-timeconst-current-perl.patch" \
    "$repo/patches/android-core/0490-kbuild-gnu-make-hash-escape.patch"
# The two build-tool patches, and only those two. A functional patch here would
# be a second, invisible source of ABI drift: this tree is the contract with the
# kernel already on the device.
GIT_CEILING_DIRECTORIES="$WORK:$repo" \
    python3 "$repo/scripts/apply-patch-series.py" "$STOCK_SRC" \
    "$repo/patches/0001-timeconst-current-perl.patch" \
    "$repo/patches/android-core/0490-kbuild-gnu-make-hash-escape.patch"
# After those two, the tree must still be the archive except for the two files
# they touch. That is the baseline again, over the same file set -- not the
# lock's `before`, which covers two more files than this digest does.
stock_excl_digest --source "$STOCK_SRC" --lock "$lock" \
    --baseline "$STOCK_EXCL_BASELINE" \
    "$repo/patches/0001-timeconst-current-perl.patch" \
    "$repo/patches/android-core/0490-kbuild-gnu-make-hash-escape.patch"
echo "[2/8] the stock tree for the handoff module is ready: $STOCK_SRC"

echo "[3/8] applying the patch series in upstream order"
set -- "$repo"/patches/*.patch
set -- "$@" "$repo"/patches/android-core/*.patch
# `git apply` run from a subdirectory of a git repository prefixes every patch
# path with that subdirectory, and then *skips* -- silently, exit status 0 --
# every patch whose path does not already start with the prefix. The tree lives
# at build/linux-android-core inside the checkout, so the 6 patches that carry a
# `diff --git` header were being dropped while the ledger recorded them as
# applied, and 1054-wifi-data-frame-filters.patch then failed because
# 0334-ipv6-accept-ra-rt-table.patch had never landed. Keeping git from
# discovering the checkout's repository makes the tree a plain directory, so
# every path resolves from the tree root and nothing can be skipped.
git_ceiling="$WORK:$repo"
prefix=$(GIT_CEILING_DIRECTORIES="$git_ceiling" \
    git -C "$SRC" rev-parse --show-prefix 2>/dev/null || true)
if [ -n "$prefix" ]; then
    echo "refusing to patch: git would resolve patch paths under '$prefix', not at the tree root" >&2
    exit 1
fi
GIT_CEILING_DIRECTORIES="$git_ceiling" \
    python3 "$repo/scripts/apply-patch-series.py" "$SRC" "$@"
# And after: is this the tree phase 1 ended up with? This is what turns
# "the script printed Applied 85 times" into a verified tree.
python3 "$repo/scripts/verify_tree_hash.py" --lock "$lock" --source "$SRC" --expect after

echo "[4/8] the pinned cross compiler"
python3 "$repo/scripts/ensure-toolchain-pin.py" --lock "$lock" --target "$TOOLCHAIN"
CROSS_COMPILE="$TOOLCHAIN/bin/$cross_prefix"
export ARCH=arm
export CROSS_COMPILE
export KBUILD_BUILD_USER="$build_user"
export KBUILD_BUILD_HOST="$build_host"
export KBUILD_BUILD_VERSION="$build_version"
export KBUILD_BUILD_TIMESTAMP="$build_timestamp"
export KCFLAGS="$kcflags"
# The host tools (kconfig, modpost, genksyms) are built with the runner's own
# gcc, not with the pinned cross compiler, and Linux 3.0 kbuild and a current
# host gcc do not always agree.
#
# Linux 3.0's top-level Makefile assigns HOSTCC and HOSTCFLAGS with a plain
# '=', so an exported environment variable loses to the makefile and these two
# knobs would do nothing at all. They only take effect as make command-line
# variables, which is why every make below goes through make_kv.
#
# The default keeps the makefile's own flags and adds -fcommon (gcc 10 and later
# default to -fno-common, which turns the tentative definitions in these old host
# tools into "multiple definition" link errors) and -Wno-error. If a host tool
# still fails to compile, add -std=gnu89 to HOSTCFLAGS: the host tools were
# written when gcc defaulted to gnu89. It is deliberately not the default here,
# because it also makes any C99 construct in them a hard error.
hostcc=${HOSTCC:-gcc}
hostcflags=${HOSTCFLAGS:--Wall -Wmissing-prototypes -Wstrict-prototypes -O2 -fomit-frame-pointer -fcommon -Wno-error}

make_kv() {
    make -C "$SRC" O="$OUT" HOSTCC="$hostcc" HOSTCFLAGS="$hostcflags" "$@"
}

"${CROSS_COMPILE}gcc" --version > "$ARTIFACTS/gcc49-version.txt"

# Every host tool the kernel build calls, checked before the long build rather
# than after it, so a missing one costs a minute instead of a full run.
# mkimage is what scripts/mkuboot.sh shells out to (arch/arm/boot/Makefile sets
# MKIMAGE := $(srctree)/scripts/mkuboot.sh), gzip is the CONFIG_KERNEL_GZIP
# payload compressor, and /sbin/depmod is hardcoded in the top-level Makefile
# and handed to scripts/depmod.sh by modules_install.
echo "[preflight] host tools"
missing_tools=""
for tool in awk bison depmod flex gcc gzip make mkimage perl python3 tar; do
    if ! command -v "$tool" > /dev/null 2>&1; then
        missing_tools="$missing_tools $tool"
    fi
done
if [ -n "$missing_tools" ]; then
    echo "missing host tools:$missing_tools" >&2
    exit 1
fi
# The AOSP prebuilt ships two prefixes. arm-linux-androidkernel- is a trimmed
# wrapper subset that carries what kbuild itself calls -- gcc, as, ld, ar, nm,
# objcopy, objdump, strip -- but not the inspection tools, so
# arm-linux-androidkernel-readelf does not exist while
# arm-linux-androideabi-readelf does. Asking for the prefixed name and handing
# it to a script is therefore not enough: it has to be resolved to a file that
# is actually there, and it has to be resolved before the long build rather than
# after it.
#
# Order: the androideabi prefix first (it is the complete binutils), then the
# CROSS_COMPILE prefix (what kbuild used), then whatever is on PATH.
resolve_tool() {
    _tool="$1"
    for _candidate in \
        "$TOOLCHAIN/bin/arm-linux-androideabi-$_tool" \
        "${CROSS_COMPILE}$_tool" \
        "$_tool"
    do
        case "$_candidate" in
            */*)
                if [ -x "$_candidate" ]; then
                    printf '%s\n' "$_candidate"
                    return 0
                fi
                ;;
            *)
                if _found=$(command -v "$_candidate" 2>/dev/null); then
                    printf '%s\n' "$_found"
                    return 0
                fi
                ;;
        esac
    done
    return 1
}

echo "[preflight] binutils resolution"
for tool in readelf nm objdump strip; do
    if ! resolved=$(resolve_tool "$tool"); then
        echo "cannot resolve '$tool' as arm-linux-androideabi-$tool," \
             "${CROSS_COMPILE}$tool or on PATH" >&2
        exit 1
    fi
    printf '  %-8s %s\n' "$tool" "$resolved"
done
readelf=$(resolve_tool readelf)
nm=$(resolve_tool nm)

# The Makefile hardcodes DEPMOD = /sbin/depmod with a plain '=', so an exported
# environment variable cannot redirect it; a command-line variable can.
depmod=${DEPMOD:-/sbin/depmod}
if [ ! -x "$depmod" ]; then
    depmod=$(command -v depmod || true)
fi
if [ -z "$depmod" ] || [ ! -x "$depmod" ]; then
    echo "depmod is neither executable at /sbin/depmod nor on PATH" >&2
    exit 1
fi

echo "[5/8] $defconfig and the requested Kconfig options"
make_kv "$defconfig" 2>&1 | tee "$OUT/configure.log"
python3 "$repo/config/merge-kconfig.py" "$OUT/.config" \
    "$repo/config/android-core.config" "$repo/config/models/voyage.config"
make_kv oldnoconfig 2>&1 | tee "$OUT/oldconfig.log"
python3 "$repo/config/merge-kconfig.py" --check "$OUT/.config" \
    "$repo/config/android-core.config" "$repo/config/models/voyage.config"

# The stock tree is configured from the defconfig ALONE. No fragment is merged
# into it: config/models/voyage.config sets CONFIG_LOCALVERSION to the Android
# release, and merging that here is exactly what made the module unloadable.
# The release this tree names is the one the device reports -- 3.0.35-lab126 --
# and the step below refuses to go on if it is anything else.
# make_kv reaches ARCH and CROSS_COMPILE through the environment exported above;
# they are handed to the stock tree as command-line variables so the two builds
# cannot drift apart if this step ever moves above those exports. HOSTCC and
# HOSTCFLAGS are make_kv's own, unchanged: Linux 3.0's top-level Makefile assigns
# both with a plain '=', so only a command-line variable wins, and the host tools
# this step builds have to be the ones the module build then finds up to date.
if [ -z "${ARCH:-}" ] || [ -z "${CROSS_COMPILE:-}" ]; then
    echo "ARCH and CROSS_COMPILE must be exported before the stock tree is configured" >&2
    exit 1
fi
make_stock() {
    make -C "$STOCK_SRC" O="$STOCK_OUT" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" \
        HOSTCC="$hostcc" HOSTCFLAGS="$hostcflags" "$@"
}
mkdir -p "$STOCK_OUT"
echo "[5b/8] the stock tree: $defconfig and nothing else"
make_stock "$defconfig" 2>&1 | tee "$STOCK_OUT/configure.log"
make_stock oldnoconfig 2>&1 | tee "$STOCK_OUT/oldconfig.log"
# include/config/kernel.release is NOT written by a config target: a defconfig
# and an oldnoconfig only settle .config. The file is a prerequisite of prepare3
#
#     prepare: prepare0 -> archprepare -> prepare1 -> prepare2 -> prepare3
#     prepare3: include/config/kernel.release
#     include/config/kernel.release: include/config/auto.conf FORCE
#
# and `modules_prepare: prepare scripts` is what pulls that chain in, so the file
# only exists once modules_prepare has run. Reading it before this point is what
# run #16 died on.
#
# The same step is also what produces everything an external module needs and
# does not build for itself: include/generated/utsrelease.h (vermagic.h reads
# UTS_RELEASE from it), include/generated/autoconf.h, include/config/auto.conf,
# and the host tools scripts/basic/fixdep and scripts/mod/modpost. In an
# external-module build both `prepare` and `scripts` are dummies (`prepare: ;`,
# `scripts: ;` under KBUILD_EXTMOD) and KERNELRELEASE is read straight out of the
# file this step leaves behind -- so that file IS the value the module is
# stamped with, and it has to be the stock one.
#
# The full vmlinux build is deliberately NOT run against the stock tree: the
# module's vermagic comes from this configured tree's UTS_RELEASE and its four
# Kconfig flags, and the symbols it imports are resolved against the kernel the
# device runs. Rebuilding a second vmlinux would cost an hour to prove nothing
# the vermagic gate at the end does not already assert.
make_stock -j"$JOBS" modules_prepare 2>&1 | tee "$STOCK_OUT/prepare.log"
stock_release=$(cat "$STOCK_OUT/include/config/kernel.release")
echo "  the stock tree names itself $stock_release"
# scripts/setlocalversion is what could append anything beyond CONFIG_LOCALVERSION,
# and it cannot append here:
#
#   - CONFIG_LOCALVERSION_AUTO is "not set" in imx60_wario_defconfig, so the
#     script takes the else branch and only appends '+' when `scm_version --short`
#     prints something.
#   - scm_version does `cd "$srctree"` and then guards on `test -d .git` IN THAT
#     DIRECTORY. It does not walk up to a parent repository, so the checkout's own
#     git tree is out of reach: $STOCK_SRC is a tar extraction with no .git, no
#     .hg, no .scmversion and no svn working copy, scm_version prints nothing, and
#     ${scm:++} expands to nothing.
#   - The archive carries no top-level localversion* file either (patches/
#     localversion is not matched by that glob).
#
# Passing LOCALVERSION="" would suppress the scm call outright, but the module
# build does not pass it and does not regenerate the file -- `prepare` and
# `scripts` are dummies under KBUILD_EXTMOD -- so the two would disagree in
# exactly the case the guard exists for. The assertion below is the guard: a '+'
# or a '-g<hash>' fails the build here rather than reaching a module.
if [ "$stock_release" != "3.0.35-lab126" ]; then
    echo "the stock tree names itself $stock_release; the handoff module must be" \
         "built against 3.0.35-lab126, the kernel the device runs" >&2
    exit 1
fi
# The four Kconfig choices the stock vermagic is made of, read from the tree that
# was actually configured rather than from the defconfig file. vermagic.h
# assembles VERMAGIC_STRING from UTS_RELEASE plus these, so a module built
# against this tree can only be loaded by a kernel built from it.
for option in CONFIG_SMP CONFIG_PREEMPT CONFIG_MODULE_UNLOAD CONFIG_MODVERSIONS; do
    if grep -q "^$option=y" "$STOCK_OUT/.config"; then
        printf '  %s=y\n' "$option"
    elif grep -q "^# $option is not set" "$STOCK_OUT/.config"; then
        printf '  %s is not set\n' "$option"
    else
        echo "$option is in neither state in the stock .config" >&2
        exit 1
    fi
done

echo "[6/8] what derive_kernel_footprint.py pins in the source"
python3 "$repo/scripts/verify_footprint_locks.py" --lock "$lock" \
    --source "$SRC" --config "$OUT/.config"

echo "[7/8] vmlinux + modules (parallel), then zImage and uImage (serial)"
compile_h="$OUT/include/generated/compile.h"
if [ -f "$compile_h" ] && ! grep -qF " $KBUILD_BUILD_TIMESTAMP\"" "$compile_h"; then
    rm -f "$compile_h"
fi
# arch/arm/Makefile declares zImage and uImage as two independent top-level
# goals and descends into arch/arm/boot once per goal:
#
#     zImage Image xipImage bootpImage uImage: vmlinux
#     	$(Q)$(MAKE) $(build)=$(boot) MACHINE=$(MACHINE) $(boot)/$@
#
# Asking for both in one `make -j` therefore runs two sub-makes inside
# arch/arm/boot at the same time, and both of them build
# arch/arm/boot/compressed/head.o through scripts/Makefile.build:341
# ($(call if_changed_dep,as_o_S)). if_changed_dep writes the fixdep output to a
# fixed scratch name -- scripts/Kbuild.include:225 does
# `fixdep ... > $(dot-target).tmp; mv -f $(dot-target).tmp $(dot-target).cmd`
# -- so the loser of the race gets
# `mv: cannot stat 'arch/arm/boot/compressed/.head.o.tmp'` and make exits 2 even
# though every C file compiled cleanly.
#
# vmlinux and modules never enter arch/arm/boot, so they keep the full -j. The
# two boot images are then built one goal at a time with -j1. vmlinux is already
# linked by then, so each step is only the gzip + objcopy (+ mkimage) tail.
make_kv -j"$JOBS" vmlinux modules 2>&1 | tee "$OUT/build.log"
make_kv -j1 zImage 2>&1 | tee -a "$OUT/build.log"
make_kv -j1 uImage 2>&1 | tee -a "$OUT/build.log"

echo "[8/8] collecting artifacts (no device involved)"
# The tree is built out of source with O=$OUT, so every product lives under $OUT
# and nothing under $SRC: arch/arm/boot/{uImage,zImage}, .config, System.map and
# Module.symvers are all $OUT paths. Copying them before the relocation audit
# means a failure in that audit still leaves the kernel itself uploaded.
cp "$OUT/arch/arm/boot/uImage" "$ARTIFACTS/uImage"
cp "$OUT/arch/arm/boot/zImage" "$ARTIFACTS/zImage"
cp "$OUT/.config" "$ARTIFACTS/kernel.config"
cp "$OUT/System.map" "$ARTIFACTS/System.map"
cp "$OUT/Module.symvers" "$ARTIFACTS/Module.symvers"
python3 "$repo/scripts/check-module-relocations.py" "$OUT" "$readelf" \
    > "$ARTIFACTS/module-relocations.json"
stage=$(mktemp -d "$WORK/modules.XXXXXX")
# Everything lands under $stage: MODLIB is $(INSTALL_MOD_PATH)/lib/modules/...,
# and scripts/depmod.sh adds `-b "$INSTALL_MOD_PATH"`, so nothing is written to
# /lib/modules and no privilege is needed. DEPMOD is passed on the command line
# because the Makefile assigns it with a plain '='.
make_kv INSTALL_MOD_PATH="$stage" DEPMOD="$depmod" modules_install \
    > "$OUT/modules-install.log" 2>&1
release=$(cat "$OUT/include/config/kernel.release")
rm -f "$stage/lib/modules/$release/build" "$stage/lib/modules/$release/source"
tar -czf "$ARTIFACTS/modules.tar.gz" -C "$stage" lib
printf '%s\n' "$release" > "$ARTIFACTS/kernel.release"

echo "[post] what derive_kernel_footprint.py pins in the built kernel"
python3 "$repo/scripts/verify_footprint_locks.py" --lock "$lock" \
    --source "$SRC" --config "$OUT/.config" \
    --zimage "$OUT/arch/arm/boot/zImage" --image "$OUT/arch/arm/boot/Image" \
    --system-map "$OUT/System.map" \
    --compressed-vmlinux "$OUT/arch/arm/boot/compressed/vmlinux" \
    --nm "$nm"

candidate="$repo/handoff_compile_check/voyage-5.13.6.candidate.json"
official="$repo/handoff_compile_check/voyage-5.13.6.json"
# Phase 2: the official profile is required. The candidate is kept as the
# phase 1.5 record of what was blocked and why, but it is never built from --
# a build that silently fell back to it would produce a module whose
# target-lock.h does not define the five stock identifiers, and the failure
# would surface as five undeclared identifiers in make rather than as "you
# built against the wrong profile".
if [ ! -f "$official" ]; then
    echo "KV_REQUIRE_HANDOFF=1 but the official profile $official is absent" >&2
    exit 1
fi
echo "[handoff] compiling the handoff module against the official profile"
python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["cmdline_base"])' \
    "$official" > "$OUT/cmdline.txt"
# --allow-blocked is gone. With it, a profile that could not produce a
# compilable module wrote the reason to compile-check-result.json and the build
# continued to a green run with no module in it. The port has the four stock
# function bodies measured on the device now, so there is nothing left to
# record-and-continue past: either the module compiles or the run fails.
#
# The module is BUILT against the STOCK tree, and the kernel it PINS in
# target-lock.h is the Android zImage this script just built -- that is the
# kernel the handover jumps TO, and stage.c checks the payload slot against
# target_kernel_sha256. The two are different kernels and the distinction is the
# whole point: the module runs inside the stock kernel but carries the Android
# kernel's digest.
#
# Both arguments used to point at the Android tree, which is what produced a
# module stamped with the Android release and therefore unloadable on the
# device. Only --kernel-source and --kernel-output move; --kernel does not.
python3 "$repo/handoff_compile_check/compile_check.py" \
    --profile "$official" \
    --kernel "$OUT/arch/arm/boot/zImage" \
    --cmdline "$OUT/cmdline.txt" \
    --kernel-source "$STOCK_SRC" \
    --kernel-output "$STOCK_OUT" \
    --cross-compile "$CROSS_COMPILE" \
    --readelf "$readelf" \
    --hostcc "$hostcc" \
    --hostcflags "$hostcflags" \
    --output "$HANDOFF_OUT"
if [ ! -f "$HANDOFF_OUT/pw3_first_kernel.ko" ]; then
    echo "no handoff module was produced; see $HANDOFF_OUT/compile-check-result.json" >&2
    exit 1
fi
# The vermagic gate, on the artifact itself and not on the tree it came from.
# This is the check that would have stopped run #14: the module must be stamped
# with the kernel the device runs, byte for byte, trailing space included. The
# running kernel compares this string with strcmp() and returns -ENOEXEC on any
# difference, before module_init is ever called, so a mismatch is not a warning
# the device can work around -- it is the module not loading at all.
python3 - "$HANDOFF_OUT/pw3_first_kernel.ko" <<'PY'
import struct, sys
from pathlib import Path

EXPECTED = b'vermagic=3.0.35-lab126 preempt mod_unload ARMv7 p2v8 '

data = Path(sys.argv[1]).read_bytes()
if data[:4] != b'\x7fELF' or data[4] != 1 or data[5] != 1:
    sys.stderr.write('the handoff module is not a 32-bit little-endian ELF object\n')
    raise SystemExit(1)
end = '<'
# Elf32_Ehdr: e_shoff at 32, e_shentsize at 46, e_shnum at 48, e_shstrndx at 50.
e_shoff = struct.unpack_from(end + 'I', data, 32)[0]
e_shentsize, e_shnum, e_shstrndx = struct.unpack_from(end + 'HHH', data, 46)
sections = [struct.unpack_from(end + 'IIIIIIIIII', data, e_shoff + i * e_shentsize)
            for i in range(e_shnum)]
shstr = sections[e_shstrndx]
strings = data[shstr[4]:shstr[4] + shstr[5]]


def name(offset):
    stop = strings.find(b'\0', offset)
    return strings[offset:stop].decode('utf-8', 'replace')


found = None
has_versions = False
for section in sections:
    if name(section[0]) == '__versions':
        has_versions = True
    if name(section[0]) == '.modinfo':
        for item in data[section[4]:section[4] + section[5]].split(b'\0'):
            if item.startswith(b'vermagic='):
                found = item
if found is None:
    sys.stderr.write('the handoff module carries no vermagic= tag\n')
    raise SystemExit(1)
if found != EXPECTED:
    sys.stderr.write('the handoff module is stamped\n  %r\nand the kernel the '
                     'device runs wants\n  %r\nso the loader will refuse it with '
                     '-ENOEXEC before module_init runs\n' % (found, EXPECTED))
    raise SystemExit(1)
if has_versions:
    sys.stderr.write('the handoff module carries a __versions section; the stock '
                     'kernel has CONFIG_MODVERSIONS off, so the two disagree about '
                     'what a symbol version is\n')
    raise SystemExit(1)
print('  vermagic = %s' % found.decode())
print('  __versions = absent')
PY
python3 "$repo/scripts/check-module-relocations.py" "$HANDOFF_OUT" \
    "$readelf" > "$HANDOFF_OUT/module-relocations.json"
python3 - "$HANDOFF_OUT/module-relocations.json" <<'PY'
import json, sys
from pathlib import Path

report = json.loads(Path(sys.argv[1]).read_text())
bad = []
for module in report.get('modules', []):
    unsupported = module.get('unsupported') or []
    if unsupported:
        bad.append('%s: %s' % (module.get('module'), ', '.join(unsupported)))
if bad:
    sys.stderr.write('the handoff module has relocations this kernel cannot '
                     'apply: %s\n' % '; '.join(bad))
    raise SystemExit(1)
print('  relocations: 0 unsupported')
PY
# The module is compiled with -Werror (compile_check.py's ccflags-y); this
# asserts the flag is still there rather than trusting a comment, because a
# future edit that dropped it would turn every warning back into a shipped
# module.
if ! grep -q -- '-Werror' "$HANDOFF_OUT/build.log" \
   && ! grep -q -- '-Werror' "$repo/handoff_compile_check/compile_check.py"; then
    echo "the handoff module was not compiled with -Werror" >&2
    exit 1
fi

echo "[modules] the built module set against config/models/voyage-modules.json"
python3 "$repo/scripts/verify-kernel-modules.py" \
    --stage "$stage" \
    --release "$ARTIFACTS/kernel.release" \
    --output "$ARTIFACTS/module-check.json"

python3 - "$repo" "$ARTIFACTS" "$HANDOFF_OUT" "$lock" "$@" <<'PY'
import hashlib, json, sys
from pathlib import Path

repo = Path(sys.argv[1])
artifacts = Path(sys.argv[2])
handoff = Path(sys.argv[3])
lock = json.loads(Path(sys.argv[4]).read_text())
patches = [Path(name) for name in sys.argv[5:]]

files = {}
for name in ('uImage', 'zImage', 'kernel.config', 'kernel.release', 'System.map',
             'Module.symvers', 'modules.tar.gz', 'module-relocations.json'):
    path = artifacts / name
    files[name] = {'bytes': path.stat().st_size,
                   'sha256': hashlib.sha256(path.read_bytes()).hexdigest()}

check = handoff / 'compile-check-result.json'
if check.exists():
    handoff_status = json.loads(check.read_text())
else:
    status = handoff / 'STATUS.txt'
    handoff_status = {'status': status.read_text().strip() if status.exists() else 'not run'}

result = {
    'schema': 'kv-readom-phase1.5-cloud-kernel-build-v1',
    'model': lock['model'],
    'firmware': lock['firmware'],
    'defconfig': lock['defconfig'],
    'kbuild_env': {k: v for k, v in lock['kbuild_env'].items() if not k.endswith('_note')},
    'patch_count': len(patches),
    'patches': {str(p.relative_to(repo)): hashlib.sha256(p.read_bytes()).hexdigest()
                for p in patches},
    'kconfig_requested_options': lock['kconfig']['requested_options'],
    'artifacts': files,
    'handoff_compile_check': handoff_status,
    'footprint_envelope_derived': False,
    'device_flashing_performed': False,
    'device_boot_verified': False,
    'android_runtime_verified': False,
}
(artifacts / 'build-result.json').write_text(json.dumps(result, indent=2) + '\n')
print(json.dumps({'artifacts': sorted(files), 'patch_count': len(patches),
                  'flashing': False}, indent=2))
PY

echo "KV kernel build complete. Artifacts: $ARTIFACTS"
