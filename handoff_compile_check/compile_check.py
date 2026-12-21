#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Compile-check the handoff module against a candidate profile.

boot/build_module.py does this for real inside the upstream build VM, and it
refuses to run anywhere else: it requires the host to be lima-pw3, the lock file
to be at /mnt/port, the toolchain at /home/builder/toolchains, and it derives the
decompressor footprint with a script that has the same gate. None of that exists
on a CI runner.

What does not need the VM is the part that answers the question this phase asks:
does the candidate profile satisfy the module's own parser, and does the module
still compile against a kernel built from this tree? So target_lock() -- the one
function that consumes a profile -- is imported from build_module.py and called
unchanged, the generated header is written next to the sources, and the module
is built with the same Makefile recipe and the same flags.

The footprint is a placeholder. Nothing produced here may be loaded on a device.
"""
import argparse
import gzip
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import build_module as bm  # noqa: E402  the profile parser under test

# Every key build_module.main() reads, so that a profile missing one is caught
# here rather than in the VM.
MAIN_KEYS = ['description', 'module_profile', 'footprint_profile', 'machine',
             'identity_limit', 'device_archive_max', 'atag_kinds', 'ram', 'forbidden',
             'module_kernel_source', 'module_kernel_output']
PLACEHOLDER_FOOTPRINT = {'start': 0x80000000, 'bytes': 0x1000, 'end': 0x80001000}
PLACEHOLDER_NOTE = (
    '\n/* KV phase 1.5 compile check: the footprint above is a PLACEHOLDER\n'
    ' * (0x80000000 + 0x1000). derive_kernel_footprint.py has not run, so the\n'
    ' * envelope is not the real one. This module must not be loaded on a device.\n'
    ' */\n')

# The stock profile compiles these; pw3_qemu_pm.o and stack.o are profile 2 only.
STOCK_UNITS = ['stage.c', 'sha256.c', 'pw3_plan.c', 'backend.c',
               'transition.S', 'cache-ops.S']
VIRTUAL_EXTRA_UNITS = ['stack.S', 'qemu-pm.c']


def sha(data):
    return hashlib.sha256(data).hexdigest()


def resolve_tool(tool, cross_compile):
    """Find a binutils tool the way scripts/build_all_kv.sh does.

    The AOSP prebuilt ships two prefixes: arm-linux-androidkernel- is a trimmed
    wrapper subset carrying what kbuild calls (gcc, as, ld, ar, nm, objcopy,
    objdump, strip) but not the inspection tools, so the prefixed readelf does
    not exist while arm-linux-androideabi-readelf does. Asking for the prefixed
    name and handing it to a subprocess raises FileNotFoundError deep inside a
    script, so it is resolved here and reported before anything runs.
    """
    candidates = []
    if cross_compile:
        bindir = Path(cross_compile).parent
        candidates.append(str(bindir / ('arm-linux-androideabi-' + tool)))
        candidates.append(cross_compile + tool)
    candidates.append(tool)
    for candidate in candidates:
        if '/' in candidate or '\\' in candidate:
            if os.access(candidate, os.X_OK):
                return candidate
        else:
            found = shutil.which(candidate)
            if found:
                return found
    return None


def strip_comments(text):
    text = re.sub(r'/\*.*?\*/', lambda m: '\n' * m.group(0).count('\n'), text, flags=re.S)
    return re.sub(r'//[^\n]*', '', text)


def profile_regions(lines, pws):
    """Active line ranges for #if PWS_PROFILE == N, with #else handled."""
    regions = []
    stack = []
    for i, raw in enumerate(lines, 1):
        s = raw.strip()
        m = re.match(r'#\s*if\s+PWS_PROFILE\s*==\s*(\d)', s)
        if m:
            stack.append([i, int(m.group(1)), False])
            continue
        if re.match(r'#\s*else\b', s) and stack:
            start, val, _ = stack[-1]
            regions.append((start, i - 1, val == pws))
            stack[-1] = [i + 1, val, True]
            continue
        if re.match(r'#\s*endif\b', s) and stack:
            start, val, in_else = stack.pop()
            regions.append((start, i, (val != pws) if in_else else (val == pws)))
    return regions


def is_active(line_no, regions):
    for start, end, on in regions:
        if start <= line_no <= end:
            return on
    return True


def missing_lock_symbols(lock, pws):
    """TARGET_*/target_* names used in active code that the lock does not define.

    This is the check that turns "make failed with five undeclared identifiers"
    into the actual reason. target_lock() emits TARGET_PM_SHOW_BYTES and the
    four target_outer_*/target_pm_show_* objects only when the profile carries
    stock_functions, and native-handoff.h references all five unconditionally
    inside #if PWS_PROFILE == 1.
    """
    defined = set(re.findall(r'^\s*#define\s+([A-Za-z_]\w*)', lock, re.M))
    defined |= set(re.findall(r'^\s*static\s+const\s+[\w\s\*\[\]]*?([a-z_]\w*)\s*(?:\[|=|;)',
                              lock, re.M))

    sources = HERE / 'handoff'
    texts = {p.name: strip_comments(p.read_text(encoding='utf-8', errors='replace'))
             for p in sources.iterdir()}
    texts['target-lock.h'] = strip_comments(lock)

    units = STOCK_UNITS + ([] if pws == 1 else VIRTUAL_EXTRA_UNITS)
    missing = {}
    for unit in units:
        seen, queue = [], [unit]
        while queue:
            name = queue.pop(0)
            if name in seen or name not in texts:
                continue
            seen.append(name)
            queue.extend(re.findall(r'#\s*include\s*"([^"]+)"', texts[name]))

        # A name defined anywhere in this translation unit is not something the
        # lock has to provide: native-handoff.h defines target_matches() and
        # stage.c calls it. Preprocessor regions are still evaluated per file,
        # because that is where #if PWS_PROFILE is written.
        tu_local = set()
        for name in seen:
            tu_local |= set(re.findall(r'^\s*#\s*define\s+([A-Za-z_]\w*)', texts[name], re.M))
            tu_local |= set(re.findall(r'^\s*static\s+[\w\s\*]*?\b([a-z_]\w*)\s*(?:\(|=|\[|;)',
                                        texts[name], re.M))

        for name in seen:
            lines = texts[name].split('\n')
            regions = profile_regions(lines, pws)
            for i, raw in enumerate(lines, 1):
                if not is_active(i, regions):
                    continue
                for sym in (set(re.findall(r'\bTARGET_[A-Z0-9_]+\b', raw))
                            | set(re.findall(r'\btarget_[a-z0-9_]+\b', raw))):
                    if sym in defined or sym in tu_local:
                        continue
                    missing.setdefault(sym, []).append('%s:%d' % (name, i))
    return missing


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--profile', type=Path, required=True)
    parser.add_argument('--kernel', type=Path, required=True)
    parser.add_argument('--cmdline', type=Path, required=True)
    parser.add_argument('--kernel-source', type=Path, required=True)
    parser.add_argument('--kernel-output', type=Path, required=True)
    parser.add_argument('--cross-compile', required=True)
    parser.add_argument('--readelf',
                        help='already-resolved readelf; resolved the same way when omitted')
    parser.add_argument('--allow-blocked', action='store_true',
                        help='exit 0 when the profile cannot produce a compilable module '
                             'because device data is missing; the reason is still written '
                             'to compile-check-result.json and STATUS.txt')
    parser.add_argument('--hostcc',
                        help='HOSTCC for this make, as a command-line variable')
    parser.add_argument('--hostcflags',
                        help='HOSTCFLAGS for this make, as a command-line variable')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()

    profile = json.loads(args.profile.read_text())
    missing = [key for key in MAIN_KEYS if key not in profile]
    if missing:
        raise SystemExit('profile is missing keys build_module.py reads: %s' % ', '.join(missing))
    if profile['footprint_profile'] != 'pw3':
        raise SystemExit('footprint_profile must stay "pw3": derive_kernel_footprint.py '
                         'accepts only pw3 and vexpress')

    readelf = args.readelf or resolve_tool('readelf', args.cross_compile)
    if not readelf:
        raise SystemExit('cannot resolve readelf as arm-linux-androideabi-readelf, '
                         + args.cross_compile + 'readelf, or on PATH')
    tools = {'readelf': readelf}
    for tool in ('nm', 'objdump', 'strip'):
        found = resolve_tool(tool, args.cross_compile)
        if not found:
            raise SystemExit('cannot resolve %s as arm-linux-androideabi-%s, %s%s, or on PATH'
                             % (tool, tool, args.cross_compile, tool))
        tools[tool] = found

    kernel = args.kernel.read_bytes()
    if kernel[0x24:0x28] != bytes.fromhex('18286f01'):
        raise SystemExit('not a zImage: ' + str(args.kernel))
    public = gzip.compress(b'kv-readom-phase1.5-placeholder\n', mtime=0)
    cmdline = args.cmdline.read_text().rstrip('\n')
    if not cmdline or len(cmdline) >= 1024 or '\n' in cmdline:
        raise SystemExit('invalid command line')

    args.output.mkdir(parents=True, exist_ok=True)
    work = args.output / 'work'
    if work.exists():
        shutil.rmtree(work)
    work.mkdir(parents=True)
    for name in bm.SOURCES:
        shutil.copyfile(HERE / 'handoff' / name, work / name)
    lock = bm.target_lock(profile, kernel, public, cmdline, PLACEHOLDER_FOOTPRINT)
    (work / 'target-lock.h').write_text(lock + PLACEHOLDER_NOTE)

    # Before running make: does the generated header define everything the active
    # code references? target_lock() emits TARGET_PM_SHOW_BYTES and the four
    # target_outer_*/target_pm_show_* objects only when the profile carries
    # stock_functions, and native-handoff.h uses all five unconditionally inside
    # #if PWS_PROFILE == 1. Without them make would stop on five undeclared
    # identifiers, which reads like a toolchain problem and is not one.
    pws = profile['module_profile']
    undefined = missing_lock_symbols(lock, pws)
    if undefined:
        detail = {name: sorted(set(where)) for name, where in sorted(undefined.items())}
        blocked = profile.get('_blocked_fields', {}).get('stock_functions')
        reason = ('target_lock() emits these only when the profile carries stock_functions, '
                  'and the profile does not: %s' % ', '.join(sorted(undefined)))
        if blocked:
            reason += '. The profile records why: ' + blocked
        receipt = {
            'schema': 'kv-readom-phase1.5-handoff-compile-check-v1',
            'status': 'blocked',
            'blocked_on': 'stock_functions',
            'reason': reason,
            'undefined_symbols': detail,
            'profile': profile.get('description'),
            'profile_sha256': sha(args.profile.read_bytes()),
            'module_profile': pws,
            'parser_compatibility': {
                'target_lock_consumed_profile': True,
                'main_keys_present': MAIN_KEYS,
                'main_keys_missing': missing,
            },
            'binutils': tools,
            'kernel': {'bytes': len(kernel), 'sha256': sha(kernel)},
            'target_lock_sha256': sha((work / 'target-lock.h').read_bytes()),
            'contains_device_data': False,
            'device_load_forbidden': True,
        }
        (args.output / 'compile-check-result.json').write_text(
            json.dumps(receipt, indent=2) + '\n')
        (args.output / 'STATUS.txt').write_text(
            'blocked: the handoff module cannot be compiled without stock_functions\n'
            + reason + '\nundefined: ' + ', '.join(sorted(undefined)) + '\n')
        message = ('handoff module cannot be compiled: %d symbol(s) the generated '
                   'target-lock.h does not define: %s'
                   % (len(undefined), ', '.join(sorted(undefined))))
        if not args.allow_blocked:
            raise SystemExit(message + '\npass --allow-blocked to record this and continue')
        print(message)
        print('recorded as blocked in ' + str(args.output / 'compile-check-result.json'))
        return 0

    stock = profile['module_profile'] == 1
    make = 'obj-m := pw3_first_kernel.o' + ('' if stock else ' pw3_qemu_pm.o') + '\n'
    make += ('pw3_first_kernel-y := stage.o sha256.o pw3_plan.o backend.o transition.o cache-ops.o'
             + ('' if stock else ' stack.o') + '\n')
    if not stock:
        make += 'pw3_qemu_pm-y := qemu-pm.o\n'
    make += ('ccflags-y += -fno-pic -fno-pie -Werror -DPWS_PROFILE=%d -DPW3_CONTROLLED_HANDOFF'
             ' -DPW3_TRANSITION_BUILD_FOR_REVIEW\n'
             'asflags-y += -DPW3_CONTROLLED_HANDOFF -DPW3_TRANSITION_BUILD_FOR_REVIEW\n'
             ) % profile['module_profile']
    (work / 'Makefile').write_text(make)

    # The kernel is asked to build an external module, so ARCH, CROSS_COMPILE and
    # M are command-line variables; M is an absolute path, which
    # scripts/Makefile.build handles through
    # `kbuild-dir := $(if $(filter /%,$(src)),$(src),$(srctree)/$(src))`.
    #
    # HOSTCC and HOSTCFLAGS are passed the same way build_all_kv.sh passes them
    # to the kernel build, and for the same reason: the top-level Makefile
    # assigns both with a plain '=', so an exported environment variable loses
    # to the makefile. Without them the stored .cmd files of the already-built
    # host tools (scripts/basic/fixdep, scripts/mod/modpost) no longer match
    # the command make would run, arg-check fires, and they get rebuilt with
    # the makefile's own flags -- which on gcc 10+ means -fno-common and the
    # usual "multiple definition" link errors.
    command = ['make', '-C', str(args.kernel_source), 'O=' + str(args.kernel_output),
               'ARCH=arm', 'CROSS_COMPILE=' + args.cross_compile, 'M=' + str(work),
               'modules']
    if args.hostcc:
        command.append('HOSTCC=' + args.hostcc)
    if args.hostcflags:
        command.append('HOSTCFLAGS=' + args.hostcflags)
    log_path = args.output / 'build.log'
    with log_path.open('w') as log:
        status = subprocess.run(command, stdout=log, stderr=subprocess.STDOUT).returncode
    if status != 0:
        # The interesting part is at the end of the log, and the log is uploaded
        # as an artifact only when the job fails; print it so the failure is
        # visible in the step output without downloading anything.
        tail = log_path.read_text(errors='replace').splitlines()[-40:]
        sys.stderr.write('\n'.join(tail) + '\n')
        raise SystemExit('make exited with status %d; full log: %s' % (status, log_path))

    modules = ['pw3_first_kernel'] + ([] if stock else ['pw3_qemu_pm'])
    for name in modules:
        shutil.copyfile(work / (name + '.ko'), args.output / (name + '.ko'))
    shutil.copyfile(work / 'target-lock.h', args.output / 'target-lock.h')

    receipt = {
        'schema': 'kv-readom-phase1.5-handoff-compile-check-v1',
        'status': 'compiled',
        'profile': profile.get('description'),
        'profile_sha256': sha(args.profile.read_bytes()),
        'module_profile': profile['module_profile'],
        'parser_compatibility': {
            'target_lock_consumed_profile': True,
            'main_keys_present': MAIN_KEYS,
            'main_keys_missing': missing,
        },
        'binutils': tools,
        'kernel': {'bytes': len(kernel), 'sha256': sha(kernel)},
        'public_initramfs': {'placeholder': True, 'bytes': len(public), 'sha256': sha(public)},
        'cmdline': {'bytes': len(cmdline), 'sha256': sha(cmdline.encode())},
        'footprint': {'placeholder': True, 'verified': False, **PLACEHOLDER_FOOTPRINT},
        'sources_sha256': {n: sha((HERE / 'handoff' / n).read_bytes()) for n in bm.SOURCES},
        'modules_sha256': {n: sha((args.output / (n + '.ko')).read_bytes()) for n in modules},
        'target_lock_sha256': sha((args.output / 'target-lock.h').read_bytes()),
        'contains_device_data': False,
        'device_load_forbidden': True,
    }
    (args.output / 'compile-check-result.json').write_text(json.dumps(receipt, indent=2) + '\n')
    print(json.dumps({k: receipt[k] for k in ('module_profile', 'modules_sha256',
                                              'footprint', 'device_load_forbidden')}, indent=2))


if __name__ == '__main__':
    main()
