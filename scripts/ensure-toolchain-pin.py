#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Materialize the pinned aosp-arm-gcc49 cross compiler, and record which pin held.

Upstream's tools/ensure-toolchain.py checks a *tar archive* against
source-lock.json's cross_compiler.archive_sha256, and reads that lock from
/mnt/port/source-lock.json. Neither works here: this repository is not mounted at
/mnt/port, and the archive that hash names was produced inside the upstream
build VM and cannot be recreated byte for byte from the AOSP git repository.

So the default pin here is the git revision instead, which is a stronger
statement than a tar hash: the revision names exactly one tree, and that tree's
own SHA-1 is recorded in the receipt. If the upstream archive is available, pass
--archive and its SHA-256 is checked exactly as upstream does; the receipt then
says archive_sha256_matched: true.

Either way the same two gates run afterwards: every prefix the project uses must
exist in bin/, and the kernel compiler must start.
"""
import argparse
import hashlib
import json
import os
import subprocess
import sys
import tarfile
from pathlib import Path


def run(command, **kwargs):
    return subprocess.run(command, check=True, text=True, capture_output=True, **kwargs)


def digest(path):
    h = hashlib.sha256()
    with open(path, 'rb') as handle:
        for block in iter(lambda: handle.read(1 << 20), b''):
            h.update(block)
    return h.hexdigest()


def extract(archive, target):
    """Upstream's safety checks: no absolute paths, no escapes, no special files."""
    with tarfile.open(archive) as tar:
        for member in tar.getmembers():
            path = Path(member.name)
            if path.is_absolute() or '..' in path.parts:
                raise SystemExit('Unsafe compiler archive path: ' + member.name)
            if member.issym() or member.islnk():
                link = Path(member.linkname)
                resolved = (target / path.parent / link).resolve()
                if target.resolve() not in resolved.parents:
                    raise SystemExit('Compiler archive link leaves its tree: ' + member.name)
            if member.isdev() or member.isfifo():
                raise SystemExit('Unexpected special compiler archive entry: ' + member.name)
        tar.extractall(target)


def git_pin(url, revision, target):
    if not (target / '.git').exists():
        try:
            run(['git', 'clone', '--filter=blob:none', '--no-checkout', url, str(target)])
        except subprocess.CalledProcessError:
            print('partial clone refused; falling back to a full clone', file=sys.stderr)
            run(['git', 'clone', '--no-checkout', url, str(target)])
    run(['git', '-C', str(target), 'checkout', '--detach', revision])
    head = run(['git', '-C', str(target), 'rev-parse', 'HEAD']).stdout.strip()
    if head != revision:
        raise SystemExit('toolchain checkout is %s, not the pinned %s' % (head, revision))
    tree = run(['git', '-C', str(target), 'rev-parse', 'HEAD^{tree}']).stdout.strip()
    return head, tree


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--lock', type=Path, required=True)
    parser.add_argument('--target', type=Path, required=True)
    parser.add_argument('--archive', type=Path,
                        help='the upstream aosp-arm-gcc49-0390252.tar.gz, if you have it')
    parser.add_argument('--receipt', type=Path)
    args = parser.parse_args()

    lock = json.loads(args.lock.read_text())
    compiler = lock['cross_compiler']
    target = args.target
    target.mkdir(parents=True, exist_ok=True)

    receipt = {
        'schema': 'kv-readom-phase1.5-toolchain-receipt-v1',
        'repository': compiler['repository'],
        'revision': compiler['revision'],
        'source_tag': compiler['source_tag'],
        'archive_sha256_expected': compiler['archive_sha256'],
    }

    if args.archive:
        observed = digest(args.archive)
        if observed != compiler['archive_sha256']:
            raise SystemExit('Compiler archive checksum mismatch: ' + observed)
        extract(args.archive, target)
        receipt['mode'] = 'archive-pin'
        receipt['archive_sha256_matched'] = True
        receipt['archive_sha256_observed'] = observed
    else:
        head, tree = git_pin(compiler['repository'], compiler['revision'], target)
        receipt['mode'] = 'git-revision-pin'
        receipt['archive_sha256_matched'] = False
        receipt['git_head'] = head
        receipt['git_tree'] = tree
        receipt['note'] = ('the upstream tar archive is not reproducible from the git '
                           'repository, so the revision and its tree are the pin')

    prefixes = lock['toolchain_required_prefixes']
    missing = [p for p in prefixes if not (target / 'bin' / (p + 'gcc')).exists()]
    if missing:
        raise SystemExit('toolchain is missing required prefixes: %s' % ', '.join(missing))
    receipt['required_prefixes'] = prefixes
    receipt['prefixes_present'] = True

    gcc = target / 'bin' / (compiler['prefix'] + 'gcc')
    receipt['gcc_version'] = run([str(gcc), '--version']).stdout.splitlines()[0]

    out = args.receipt or (target / 'toolchain-receipt.json')
    out.write_text(json.dumps(receipt, indent=2) + '\n')
    print(json.dumps(receipt, indent=2))


if __name__ == '__main__':
    main()
