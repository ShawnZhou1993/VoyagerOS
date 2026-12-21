#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check an extracted kernel tree against the digest the lock pins.

`before` is the archive as phase 1 read it, and it has not changed. `after` is
the tree this repository's own 85 patches produce: phase 1 measured it, and the
lock's value was re-measured locally when 0700-device-bound-wbf-wrf-envelope.patch
was changed for KV 5.13.6 (see tree_hashes.note). Either way the check does the
same job -- it turns "the script printed Applied 85 times" into "the tree is
byte-for-byte the tree the lock pins".

That distinction matters: `git apply` run from a subdirectory of a git
repository *skips* every patch whose path does not start with the subdirectory
prefix, exits 0, and changes nothing. A ledger built on exit status records
those patches as applied. The digest cannot be fooled that way.

The digest is sha256 over sorted(path + NUL + sha256(content)), over regular
files only, keyed by the path relative to the tree root. The archive carries
42058 regular files, one symlink and no hardlinks, so symlinks are excluded
here as they were there. The patch ledger that apply-patch-series.py writes
into the tree root is excluded as well.
"""
import argparse
import hashlib
import json
import os
import sys
from pathlib import Path

EXCLUDED_NAMES = {'.pw3-applied-patches.json', '.pw3-applied-patches.tmp'}


def walk(source):
    for root, dirs, files in os.walk(source):
        dirs[:] = [d for d in dirs if d != '.git']
        for name in files:
            path = Path(root) / name
            if path.is_symlink():
                continue
            if name in EXCLUDED_NAMES and path.parent == source:
                continue
            if not path.is_file():
                continue
            yield path.relative_to(source).as_posix(), path


def digest(source):
    entries = list(walk(source))
    accumulator = hashlib.sha256()
    total = 0
    for rel, path in sorted(entries):
        data = path.read_bytes()
        total += len(data)
        accumulator.update(rel.encode('utf-8'))
        accumulator.update(b'\0')
        accumulator.update(hashlib.sha256(data).digest())
    return accumulator.hexdigest(), len(entries), total


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--source', type=Path, required=True)
    parser.add_argument('--lock', type=Path, required=True)
    parser.add_argument('--expect', choices=('before', 'after'), required=True,
                        help='which phase 1 digest this tree must match')
    args = parser.parse_args()

    lock = json.loads(args.lock.read_text())
    hashes = lock.get('tree_hashes')
    if not hashes or args.expect not in hashes:
        print('the lock carries no tree_hashes.%s digest' % args.expect, file=sys.stderr)
        return 1
    expected = hashes[args.expect]

    if not args.source.is_dir():
        print('no such tree: %s' % args.source, file=sys.stderr)
        return 1

    actual, count, total = digest(args.source)
    report = {
        'schema': 'kv-readom-phase1.5-tree-hash-v1',
        'expect': args.expect,
        'algorithm': hashes.get('algorithm'),
        'files': count,
        'bytes': total,
        'expected_sha256': expected,
        'actual_sha256': actual,
        'match': actual == expected,
    }
    print(json.dumps(report, indent=2))
    if actual != expected:
        print('', file=sys.stderr)
        print('The tree does not match the digest the lock pins (%s).' % args.expect,
              file=sys.stderr)
        if args.expect == 'before':
            print('Nothing has been patched yet, so the extraction itself differs from '
                  'the archive phase 1 read: a file is missing, extra, or has different '
                  'content. Compare the file count above with the archive (42058 regular '
                  'files, one symlink, no hardlinks).', file=sys.stderr)
        else:
            print('The extraction matched, so the patch series did not land the way the '
                  'lock expects. The usual cause is a patch that was silently skipped: '
                  '`git apply` run from a subdirectory of a git repository ignores patches '
                  'whose paths do not start with the subdirectory prefix, and still exits 0. '
                  'The other cause is a patch whose bytes differ from the lock: verify_repo.py '
                  'checks the series against it before anything is built.', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
