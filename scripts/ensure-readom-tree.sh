#!/usr/bin/env bash
# Materialize the pinned readom upstream tree the phase 2 steps read.
#
# build-preinit.sh and build-kv-system-image.sh take boot/, installer/,
# tools/preinit-pack/ and device/amazon/pw3/ out of $PORT (default:
# <repo>/upstream_readom), and build-kv-entry.sh stages the whole tree minus
# .git -- it used to copy the same four directories and stopped at
# build_launcher.py:224, which reads device/amazon/pw3/initcheck/BootReport.cpp.
# That tree is upstream's, is 25 MiB and 954 files, and is deliberately not
# committed here -- the GPL kernel archive is handled the same way, fetched and
# verified rather than vendored.
#
# What is verified, and why it is enough:
#
#   HEAD              the pinned commit. A git commit name is a hash over the
#                     tree and its history, so this is not a quoted checksum.
#   HEAD^{tree}       the pinned tree object. Asserting it as well means a
#                     server that served the right commit name with different
#                     contents would still be caught.
#   status --porcelain  the checkout is clean, so the files on disk are the
#                     files the object names, with no local edit on top.
#   ls-files count    the tree has the number of tracked files the lock says.
#
# The four values live in config/kv-build-lock.json, next to the GPL archive
# and the cross compiler, so a pin change is a lock change and not an edit
# scattered across scripts.
#
# A tree that is already there and already correct is left alone; a tree that
# is there, clean and at another commit is moved to the pinned one; a tree with
# local modifications is refused rather than overwritten, because that is
# somebody's work.
#
# Runs on a Linux host. It never touches a Kindle and names no block device.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)
lock="$repo/config/kv-build-lock.json"

PORT=${PORT:-$repo/upstream_readom}
OUT=${OUT:-$repo/out}
ARTIFACTS=${ARTIFACTS:-$OUT/artifacts}

lock_value() {
    python3 - "$lock" "$1" <<'PY'
import json, sys
value = json.load(open(sys.argv[1]))
for key in sys.argv[2].split('.'):
    value = value[key]
print(value)
PY
}

url=$(lock_value readom_upstream.url)
commit=$(lock_value readom_upstream.commit)
tree=$(lock_value readom_upstream.tree)
files=$(lock_value readom_upstream.files)

echo "[readom] the pinned readom tree at $commit"
echo "  $url"

if [ -d "$PORT/.git" ]; then
    head=$(git -C "$PORT" rev-parse HEAD 2>/dev/null || true)
    dirty=$(git -C "$PORT" status --porcelain 2>/dev/null || true)
    if [ -n "$dirty" ]; then
        echo "$PORT has local modifications; refusing to overwrite them." >&2
        echo "Move it aside, or point PORT at a clean checkout." >&2
        exit 1
    fi
    if [ "$head" = "$commit" ]; then
        echo "  already at the pinned commit"
    else
        echo "  at $head; moving to the pinned commit"
        git -C "$PORT" fetch --quiet --tags origin
        git -C "$PORT" checkout --quiet --detach "$commit"
    fi
elif [ -e "$PORT" ]; then
    echo "$PORT exists and is not a git checkout; refusing to replace it." >&2
    exit 1
else
    git clone --quiet "$url" "$PORT"
    git -C "$PORT" checkout --quiet --detach "$commit"
    echo "  cloned"
fi

head=$(git -C "$PORT" rev-parse HEAD)
actual_tree=$(git -C "$PORT" rev-parse 'HEAD^{tree}')
dirty=$(git -C "$PORT" status --porcelain)
actual_files=$(git -C "$PORT" ls-files | wc -l | tr -d ' ')

if [ "$head" != "$commit" ]; then
    echo "HEAD is $head, the lock says $commit" >&2
    exit 1
fi
if [ "$actual_tree" != "$tree" ]; then
    echo "the tree object is $actual_tree, the lock says $tree" >&2
    exit 1
fi
if [ -n "$dirty" ]; then
    echo "the checkout is not clean after the checkout:" >&2
    echo "$dirty" >&2
    exit 1
fi
if [ "$actual_files" != "$files" ]; then
    echo "the tree tracks $actual_files files, the lock says $files" >&2
    exit 1
fi
echo "  commit $head"
echo "  tree   $actual_tree"
echo "  $actual_files tracked files, clean"

# The paths the three phase 2 steps open by name. Checking them here turns a
# missing file into a message that names it, instead of a failure twenty
# minutes into a build.
for required in \
    source-lock.json \
    boot/build_entry.py \
    boot/build_launcher.py \
    boot/build_module.py \
    boot/handoff/derive_kernel_footprint.py \
    boot/handoff/audit_cache_boundary.py \
    boot/devicedata/devicedata.c \
    boot/launcher/helper.c \
    boot/handoff-init/pw3-handoff-init.c \
    tools/preinit-pack/pack.py \
    installer/screens/render_screens.py \
    installer/install/install.c \
    installer/build_unpack.py \
    device/amazon/pw3/preinit/PreInit.c \
    device/amazon/pw3/report/ReportStop.h \
    device/amazon/pw3/rootdir/fstab.pw3
do
    if [ ! -f "$PORT/$required" ]; then
        echo "the pinned tree has no $required" >&2
        exit 1
    fi
done
echo "  every path the phase 2 steps open is there"

mkdir -p "$ARTIFACTS"
python3 - "$ARTIFACTS" "$PORT" "$url" "$head" "$actual_tree" "$actual_files" <<'PY'
import json, sys
from pathlib import Path

artifacts, port, url, head, tree, files = sys.argv[1:7]
receipt = {
    'schema': 'kv-readom-phase2-readom-tree-v1',
    'url': url,
    'path': port,
    'commit': head,
    'tree': tree,
    'tracked_files': int(files),
    'clean': True,
    'device_flashing_performed': False,
}
Path(artifacts, 'readom-tree-result.json').write_text(
    json.dumps(receipt, indent=2) + '\n')
print(json.dumps(receipt, indent=2))
PY

echo "readom tree ready: $PORT"
