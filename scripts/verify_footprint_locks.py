#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check what boot/handoff/derive_kernel_footprint.py pins, without its VM gate.

That script refuses to run anywhere but the upstream build VM, so the footprint
envelope itself is not derived here and stays unverified. What can be checked
without the VM is everything it requires first, and those checks are worth
having on every build: a decompressor source that changed, a Kconfig setting that
stopped being true, or a zImage whose header and link layout are not what the
formula assumes would each make the stage 2 derivation refuse to run.

Before the build: the two locked decompressor sources and the Kconfig settings.
After the build: the zImage header, the gzip payload against arch/arm/boot/Image,
the compressed link layout and the kernel's _stext.
"""
import argparse
import hashlib
import json
import struct
import subprocess
import sys
import zlib
from pathlib import Path


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def symbols(nm, path):
    text = subprocess.check_output([nm, '-an', str(path)], text=True)
    out = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) == 3:
            try:
                out[parts[2]] = int(parts[0], 16)
            except ValueError:
                pass
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--lock', type=Path, required=True)
    parser.add_argument('--source', type=Path, required=True)
    parser.add_argument('--config', type=Path, required=True)
    parser.add_argument('--zimage', type=Path)
    parser.add_argument('--image', type=Path)
    parser.add_argument('--system-map', type=Path)
    parser.add_argument('--compressed-vmlinux', type=Path)
    parser.add_argument('--nm')
    args = parser.parse_args()

    locks = json.loads(args.lock.read_text())['footprint_locks']
    problems = []
    report = {'schema': 'kv-readom-phase1.5-footprint-preconditions-v1',
              'footprint_envelope_derived': False}

    sources = {}
    for name, expected in sorted(locks['source_sha256'].items()):
        path = args.source / name
        observed = sha(path) if path.is_file() else None
        sources[name] = {'expected': expected, 'observed': observed,
                         'match': observed == expected}
        if observed != expected:
            problems.append('locked source changed: ' + name)
    report['locked_sources'] = sources

    config = args.config.read_text().splitlines()
    required = {line: (line in config) for line in locks['config_required']}
    forbidden = {line: (line not in config) for line in locks['config_forbidden']}
    report['config_required'] = required
    report['config_forbidden'] = forbidden
    problems += ['config no longer sets: ' + k for k, ok in required.items() if not ok]
    problems += ['config now sets: ' + k for k, ok in forbidden.items() if not ok]

    if args.zimage:
        zimage = args.zimage.read_bytes()
        header = struct.unpack_from('<III', zimage, 0x24)
        want = (int(locks['zimage_header'], 16), 0, len(zimage))
        report['zimage_header'] = {'observed': [hex(v) for v in header],
                                   'expected': [hex(v) for v in want],
                                   'match': header == want}
        if header != want:
            problems.append('zImage header is not what the footprint formula assumes')

    if args.system_map:
        stext = None
        for line in args.system_map.read_text().splitlines():
            parts = line.split()
            if len(parts) == 3 and parts[2] == '_stext':
                stext = int(parts[0], 16)
        want = int(locks['kernel_stext'], 16)
        report['kernel_stext'] = {'observed': None if stext is None else hex(stext),
                                  'expected': hex(want), 'match': stext == want}
        if stext != want:
            problems.append('kernel _stext is not ' + hex(want))

    if args.compressed_vmlinux and args.nm:
        sym = symbols(args.nm, args.compressed_vmlinux)
        zimage = args.zimage.read_bytes() if args.zimage else b''
        layout = {
            'start_is_zero': sym.get('start') == 0,
            'text_is_zero': sym.get('_text') == 0,
            'edata_is_zimage_length': sym.get('_edata') == len(zimage),
            'zreladdr': sym.get('zreladdr'),
        }
        want = int(locks['zreladdr'], 16)
        layout['zreladdr_expected'] = hex(want)
        layout['zreladdr_match'] = sym.get('zreladdr') == want
        report['compressed_layout'] = layout
        if not (layout['start_is_zero'] and layout['text_is_zero']
                and layout['edata_is_zimage_length'] and layout['zreladdr_match']):
            problems.append('compressed link layout is not what the footprint formula assumes')

        if args.image and 'input_data' in sym and 'input_data_end' in sym:
            raw = args.image.read_bytes()
            payload = zimage[sym['input_data']:sym['input_data_end']]
            engine = zlib.decompressobj(31)
            got = engine.decompress(payload) + engine.flush()
            trailer = struct.unpack_from('<I', payload, len(payload) - 4)[0]
            report['gzip_payload'] = {
                'inflates_to_Image': got == raw,
                'stream_ended_cleanly': engine.eof and not engine.unused_data,
                'size_trailer_matches': trailer == len(raw),
            }
            if got != raw or not engine.eof or engine.unused_data or trailer != len(raw):
                problems.append('the compressed payload is not the built Image')

    report['problems'] = problems
    report['preconditions_ok'] = not problems
    print(json.dumps(report, indent=2))
    if problems:
        sys.exit(1)


if __name__ == '__main__':
    main()
