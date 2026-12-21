#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check this repository against the lock it ships, before anything is built.

The first step of the workflow, and useful locally after any edit. It answers
one question: is what is committed the same thing the phase 1 receipts verified?
That covers the patch series byte for byte, the two Kconfig fragments and their
option count, the size and line-ending rules, shell syntax, and the absence of
device-path literals in everything this repository authors itself.
"""
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
LOCK = json.loads((REPO / 'config/kv-build-lock.json').read_text())
MAX_FILE = 2 * 1024 * 1024
MAX_TOTAL = 10 * 1024 * 1024
TEXT_SUFFIXES = {'.sh', '.yml', '.yaml', '.py', '.json', '.md', '.config',
                 '.c', '.h', '.S', '.patch', '.txt'}
SENSITIVE = [r'mmc' + r'blk', r'/dev/' + r'sd[a-z]', r'/dev/' + r'mmc',
             r'/dev/' + r'mtd', r'root=' + r'/dev/', r'\bdm' + r'-\d',
             r'/dev/' + r'loop\d']
# The patterns are assembled from fragments so that this file, which the scan
# also covers, does not itself contain the literals it forbids.


def sha(data):
    return hashlib.sha256(data).hexdigest()


def settings(path):
    out = []
    for line in path.read_text(encoding='utf-8').splitlines():
        match = re.fullmatch(r'(CONFIG_[A-Z0-9_]+)=(.*)', line)
        if match:
            out.append((match.group(1), match.group(2)))
            continue
        match = re.fullmatch(r'# (CONFIG_[A-Z0-9_]+) is not set', line)
        if match:
            out.append((match.group(1), 'n'))
    return out


def main():
    import argparse
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--skip-shell-syntax', action='store_true',
                        help='do not run bash -n / sh -n; a Windows host resolves '
                             'bash to the WSL launcher')
    args = parser.parse_args()
    problems = []
    warnings = []
    # Directories this repository never commits: the workflow's own output, and
    # the two trees it fetches at build time -- the GPL kernel archive and the
    # pinned readom upstream tree. They are excluded so this check stays
    # runnable after a build has happened inside the checkout: counting 25 MiB
    # of fetched upstream sources against the 10 MiB limit would fail a
    # repository that is exactly what it should be, and scanning upstream's own
    # sources for device-path literals would flag code this port does not
    # author. Their integrity is asserted where they are fetched --
    # scripts/ensure-readom-tree.sh checks the commit and the tree object, and
    # scripts/build_all_kv.sh checks the archive by SHA-256.
    skip_dirs = {'build', 'out', 'gpl_sources', 'toolchain', 'upstream_readom'}
    files = sorted(p for p in REPO.rglob('*')
                   if p.is_file() and '.git' not in p.parts
                   and not skip_dirs.intersection(p.relative_to(REPO).parts))
    total = 0
    for path in files:
        data = path.read_bytes()
        total += len(data)
        name = str(path.relative_to(REPO)).replace('\\', '/')
        if len(data) >= MAX_FILE:
            problems.append('%s is %d bytes (limit %d)' % (name, len(data), MAX_FILE))
        if path.suffix in TEXT_SUFFIXES:
            if data.startswith(b'\xef\xbb\xbf'):
                problems.append(name + ' starts with a UTF-8 BOM')
            if b'\r\n' in data:
                # A patch is pinned by hash; rewriting it would break the pin.
                (warnings if path.suffix == '.patch' else problems).append(
                    name + ' contains CRLF')
    if total >= MAX_TOTAL:
        problems.append('repository is %d bytes (limit %d)' % (total, MAX_TOTAL))

    for name, expected in sorted(LOCK['patch_series']['sha256'].items()):
        path = REPO / name
        if not path.is_file():
            problems.append('missing patch: ' + name)
        elif sha(path.read_bytes()) != expected:
            problems.append('patch does not match the lock: ' + name)
    found = sorted(str(p.relative_to(REPO)).replace('\\', '/')
                   for p in (REPO / 'patches').rglob('*.patch'))
    if len(found) != LOCK['patch_series']['count']:
        problems.append('patch series has %d files, the lock says %d'
                        % (len(found), LOCK['patch_series']['count']))

    keys = []
    for fragment in LOCK['kconfig']['fragments']:
        path = REPO / fragment
        if not path.is_file():
            problems.append('missing Kconfig fragment: ' + fragment)
            continue
        entries = settings(path)
        if len(entries) != LOCK['kconfig']['counts'][fragment]:
            problems.append('%s requests %d options, the lock says %d'
                            % (fragment, len(entries), LOCK['kconfig']['counts'][fragment]))
        keys += [k for k, _ in entries]
    if len(keys) != len(set(keys)):
        problems.append('an option is requested by both Kconfig fragments')
    if len(keys) != LOCK['kconfig']['requested_options']:
        problems.append('fragments request %d options, the lock says %d'
                        % (len(keys), LOCK['kconfig']['requested_options']))

    candidate = REPO / 'handoff_compile_check/voyage-5.13.6.candidate.json'
    pending = REPO / 'handoff_compile_check/CANDIDATE_PENDING.md'
    official = REPO / 'handoff_compile_check/voyage-5.13.6.json'
    if candidate.exists() and pending.exists():
        problems.append('both a candidate profile and CANDIDATE_PENDING.md are present')
    if not candidate.exists() and not pending.exists():
        problems.append('neither a candidate profile nor CANDIDATE_PENDING.md is present')
    # Phase 2 ships the official profile and builds from it. build_all_kv.sh
    # refuses to run without it, so a missing one is caught here first, where
    # the message can say what it is rather than failing halfway through a
    # kernel build.
    if not official.exists():
        problems.append('the official profile handoff_compile_check/voyage-5.13.6.json is absent')
    else:
        import json as _json
        profile = _json.loads(official.read_text(encoding='utf-8'))
        functions = profile.get('stock_functions') or {}
        if not functions:
            problems.append('the official profile carries no stock_functions; '
                            'target_lock() would not emit the five identifiers '
                            'native-handoff.h references')
        for name in ('pm_test_show', 'l2x0_flush_all', 'l2x0_disable', 'l2x0_inv_all'):
            entry = functions.get(name)
            if not entry or not entry.get('bytes') or not entry.get('sha256'):
                problems.append('the official profile has no usable stock_functions.%s' % name)
        # boot/build_module.py runs `make -C <module_kernel_source>
        # O=<module_kernel_output>`, and Linux 3.0.35's top-level Makefile
        # resolves O= with `$(shell cd $(KBUILD_OUTPUT) && /bin/pwd)` -- in
        # make's own directory, which -C has already changed to the source tree.
        # A relative pair therefore names a directory inside the kernel tree and
        # make stops with `output directory "out" does not exist` and exit
        # status 2, which says nothing about the profile. Upstream's own profile
        # carries absolute build-VM paths and so must this one; they are the two
        # links scripts/ensure-arm-musl.sh [toolchain 5/6] makes.
        #
        # They name the STOCK tree, not the Android one. The module is loaded
        # into the kernel the device is already running, and kbuild stamps the
        # release it was built against into the module's vermagic; a module built
        # against the Android tree is stamped with the Android release and the
        # stock kernel refuses it with -ENOEXEC from check_modinfo(), before
        # module_init runs. Upstream's pw3 profile names linux-stock for the
        # same reason.
        for key, want in (('module_kernel_source', '/home/builder/pw3-build/linux-stock'),
                          ('module_kernel_output', '/home/builder/pw3-build/out-stock')):
            got = profile.get(key)
            if got != want:
                problems.append('the official profile has %s = %r; it must be %r, or make -C '
                                'resolves O= inside the kernel tree, or the module would be '
                                'stamped with a release the stock kernel refuses'
                                % (key, got, want))
        # The vermagic the module must carry, stated where every other step that
        # checks it can be traced back to. scripts/build_all_kv.sh,
        # scripts/build-kv-entry.sh and scripts/make-phase2-package.py each
        # compare against the same string; this is the one that says what it is
        # and why, so a future edit that changes one of them has something to
        # contradict.
        want_vermagic = '3.0.35-lab126 preempt mod_unload ARMv7 p2v8 '
        got_vermagic = profile.get('module_kernel_vermagic')
        if got_vermagic != want_vermagic:
            problems.append('the official profile has module_kernel_vermagic = %r; the '
                            'kernel the device runs wants %r' % (got_vermagic, want_vermagic))
        if profile.get('stock_kernel_release') != '3.0.35-lab126':
            problems.append('the official profile has stock_kernel_release = %r; the device '
                            'runs 3.0.35-lab126' % profile.get('stock_kernel_release'))
    manifest = REPO / 'config/models/voyage-modules.json'
    if not manifest.exists():
        problems.append('config/models/voyage-modules.json is absent; the module '
                        'set would not be checked')

    if args.skip_shell_syntax:
        warnings.append('shell syntax not checked here (--skip-shell-syntax)')
    else:
        for path in files:
            if path.suffix != '.sh':
                continue
            name = path.relative_to(REPO).as_posix()
            for shell in ('bash', 'sh'):
                try:
                    result = subprocess.run([shell, '-n', name], cwd=REPO,
                                            capture_output=True, text=True)
                except FileNotFoundError:
                    warnings.append('%s not available; %s syntax not checked' % (shell, name))
                    continue
                if result.returncode:
                    problems.append('%s -n %s: %s' % (shell, name, result.stderr.strip()))

    authored = [p for p in files
                if str(p.relative_to(REPO)).replace('\\', '/') not in LOCK['copied_upstream']]
    for path in authored:
        try:
            text = path.read_text(encoding='utf-8')
        except UnicodeDecodeError:
            continue
        for pattern in SENSITIVE:
            if re.search(pattern, text):
                problems.append('%s contains a device-path literal (%s)'
                                % (path.relative_to(REPO).as_posix(), pattern))

    report = {
        'schema': 'kv-readom-phase1.5-repo-check-v1',
        'files': len(files),
        'total_bytes': total,
        'patches': len(found),
        'kconfig_options': len(keys),
        'candidate_profile_present': candidate.exists(),
        'warnings': warnings,
        'problems': problems,
        'ok': not problems,
    }
    print(json.dumps(report, indent=2))
    if problems:
        sys.exit(1)


if __name__ == '__main__':
    main()
