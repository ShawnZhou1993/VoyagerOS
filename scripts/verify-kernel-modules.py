#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check the built module set against config/models/voyage-modules.json.

Three questions, answered from the build output rather than from a log:

  1. Did the kernel build produce exactly the expected number of loadable
     objects?
  2. Is every module the port cannot boot without actually there?
  3. Does every one of them carry the vermagic of the release this kernel
     calls itself?

The vermagic matters more than it looks. The reused AOSP system image looks
for its modules under a directory named after the release, and the loader
refuses a module whose vermagic does not match the running kernel. A module
built in a second pass with a different LOCALVERSION would be present, would
be counted, and would still fail to load on the device.

Nothing here touches a device. The module set is read from a modules_install
staging tree and from the .ko files themselves.
"""
import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
MANIFEST = REPO / 'config/models/voyage-modules.json'
VERMAGIC = re.compile(rb'vermagic=([^\x00]+)\x00')


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def vermagic_of(path):
    """The vermagic string inside a .ko, read from its own bytes.

    modinfo is not assumed to be present on the runner, and a module's
    .modinfo section is a plain NUL-separated key=value list, so the string
    is there whether or not a tool is installed to print it.
    """
    data = path.read_bytes()
    found = VERMAGIC.search(data)
    if not found:
        return None
    return found.group(1).decode('ascii', 'replace').strip()


def collect(stage):
    """Every .ko under the staging tree, keyed by file name."""
    found = {}
    for path in sorted(stage.rglob('*.ko')):
        name = path.name
        # A module built into two directories would be a build-tree artefact,
        # not a deliverable; keep the first and record the collision.
        if name in found:
            found[name]['duplicates'].append(str(path))
            continue
        found[name] = {'path': str(path), 'bytes': path.stat().st_size,
                       'sha256': sha(path), 'duplicates': []}
    return found


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--stage', type=Path, required=True,
                        help='the modules_install staging tree')
    parser.add_argument('--release', type=Path, required=True,
                        help='a file holding the kernel release, one line')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()

    manifest = json.loads(MANIFEST.read_text())
    release = args.release.read_text().strip()
    if release != manifest['kernel_release']:
        sys.exit('the built kernel calls itself %r but the manifest expects %r; '
                 'config/models/voyage.config and this manifest disagree'
                 % (release, manifest['kernel_release']))

    built = collect(args.stage)
    problems = []

    expected = manifest['expected_count']
    if len(built) != expected:
        problems.append('the build produced %d loadable objects, the manifest '
                        'expects %d' % (len(built), expected))

    required = {entry['name']: entry for entry in manifest['required']}
    for name in sorted(required):
        if name not in built:
            problems.append('required module is missing from the build: %s (%s)'
                            % (name, required[name]['config']))

    for name in sorted(manifest.get('must_not_contain', []), key=lambda e: e['name']):
        if name['name'] in built:
            problems.append('forbidden module was built: %s -- %s'
                            % (name['name'], name['why']))

    # Every module, not just the required ones: a single object built against a
    # different release would fail to load and the failure would be on the
    # device, not here.
    bad_vermagic = []
    for name in sorted(built):
        magic = vermagic_of(Path(built[name]['path']))
        built[name]['vermagic'] = magic
        if magic is None:
            bad_vermagic.append('%s carries no vermagic' % name)
        elif not magic.startswith(release + ' '):
            bad_vermagic.append('%s vermagic %r does not start with %r'
                                % (name, magic, release + ' '))
    if bad_vermagic:
        problems.append('vermagic mismatch: ' + '; '.join(bad_vermagic))

    for name, entry in sorted(built.items()):
        if entry['duplicates']:
            problems.append('%s exists at %d paths; the staging tree is not clean'
                            % (name, len(entry['duplicates']) + 1))

    report = {
        'schema': 'kv-readom-phase2-module-check-v1',
        'manifest': str(MANIFEST.relative_to(REPO)).replace('\\', '/'),
        'manifest_sha256': sha(MANIFEST),
        'kernel_release': release,
        'expected_count': expected,
        'built_count': len(built),
        'required_count': len(required),
        'required_present': sorted(n for n in required if n in built),
        'required_missing': sorted(n for n in required if n not in built),
        'forbidden_present': sorted(e['name'] for e in manifest.get('must_not_contain', [])
                                    if e['name'] in built),
        'modules': {name: {'bytes': entry['bytes'], 'sha256': entry['sha256'],
                           'vermagic': entry.get('vermagic')}
                    for name, entry in sorted(built.items())},
        'problems': problems,
        'ok': not problems,
    }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2) + '\n')

    print(json.dumps({'built': len(built), 'expected': expected,
                      'required_present': len(report['required_present']),
                      'required_missing': report['required_missing'],
                      'ok': report['ok']}, indent=2))
    if problems:
        for line in problems:
            sys.stderr.write('module check: ' + line + '\n')
        sys.stderr.write('the built list is in %s; reconcile '
                         'config/models/voyage-modules.json against it\n' % args.output)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
