#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Refuse a run whose three EPDC presets did not produce three different packages.

One compile of the kernel and the handoff module produces three release sets --
ultra, fast and balanced -- and the only thing that differs between them is the
refresh preset written into init.kv.peripherals.rc and the two About-device
strings. A loop that packaged the same image three times, or that wrote one
preset's files under another preset's name, would still produce three artifacts
that look complete. This reads the three receipts the packaging step wrote and
checks that each one names its own preset, that each one passed, that each one
programs the same piezo waveform this port ships, and that the three system
packages, the three entries and the three display ids are three different
values.

usage: check-preset-packages.py OUT_DIR
  OUT_DIR   the directory the three rounds wrote into, so that
            OUT_DIR/<preset>/package/phase2-package-result.json exists for
            ultra, fast and balanced.

Nothing here touches a device.
"""
import json
import sys
from pathlib import Path

PRESETS = ('ultra', 'fast', 'balanced')
FIELDS = ('package_sha256', 'entry_sha256', 'display_id')
# Settings > About device. One compile produces three packages and this is the
# string a person reads to tell them apart, so each receipt has to carry the one
# its preset is named for -- not merely a value the other two do not share.
# scripts/make-phase2-package.py carries the same template.
DISPLAY_ID = 'VoyagerOS v0.1 (KV-5.13.6 %s)'
# The piezo waveform every package of a run programs into the haptics chip. It
# does not differ per preset -- the three packages differ only in the refresh
# preset and the About-device strings -- so it is checked against one literal
# instead of being compared across the three receipts. The repeat count is byte
# 5 of the Page 1 waveform header and a 0 there is an infinite loop on the
# DRV2667, so a run that shipped one would buzz until the next key press.
HAPTIC_PROGRAM_FADE = '1|1|1|18|c8|3|0|'


def read_receipt(out, preset):
    path = out / preset / 'package' / 'phase2-package-result.json'
    if not path.is_file():
        return None, '%s has no phase2-package-result.json at %s' % (preset, path)
    try:
        return json.loads(path.read_text(encoding='utf-8')), None
    except ValueError as error:
        return None, '%s has an unreadable receipt: %s' % (preset, error)


def main():
    if len(sys.argv) != 2:
        sys.exit('usage: check-preset-packages.py OUT_DIR')
    out = Path(sys.argv[1])

    problems = []
    seen = {}
    for preset in PRESETS:
        receipt, problem = read_receipt(out, preset)
        if receipt is None:
            problems.append(problem)
            continue
        if receipt.get('epdc_preset') != preset:
            problems.append('%s carries preset %r' % (preset, receipt.get('epdc_preset')))
        if receipt.get('ok') is not True:
            problems.append('%s did not pass its own checks: %s'
                            % (preset, receipt.get('problems')))
        entry = receipt.get('entry') or {}
        package = receipt.get('system_package') or {}
        about = receipt.get('about_device') or {}
        display_id = about.get('ro.build.display.id')
        if display_id != DISPLAY_ID % preset:
            problems.append('%s names display id %r and the %s preset is %r'
                            % (preset, display_id, preset, DISPLAY_ID % preset))
        haptic = receipt.get('haptic_waveform') or {}
        if haptic.get('program_fade') != HAPTIC_PROGRAM_FADE:
            problems.append('%s programs %r and this port writes %r'
                            % (preset, haptic.get('program_fade'),
                               HAPTIC_PROGRAM_FADE))
        seen[preset] = {
            'package_sha256': package.get('sha256'),
            'entry_sha256': entry.get('sha256'),
            'display_id': about.get('ro.build.display.id'),
            'epdc_properties': receipt.get('epdc_properties'),
        }

    # Only meaningful once all three receipts were read: comparing two of them
    # would pass a run that packaged two presets and left one behind.
    if len(seen) == len(PRESETS):
        for field in FIELDS:
            values = [seen[preset][field] for preset in PRESETS]
            if len(set(values)) != len(PRESETS):
                problems.append('the three presets share one %s: %r' % (field, values))

    print(json.dumps({'presets': list(seen), 'packages': seen,
                      'problems': problems, 'ok': not problems},
                     indent=2, ensure_ascii=False))
    if problems:
        for line in problems:
            sys.stderr.write('preset packages: ' + line + '\n')
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
