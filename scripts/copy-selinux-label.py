#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Give every file this build injected the security.selinux label it must carry.

getfattr --only-values writes the raw value, which for security.selinux ends in
a NUL, and a shell command substitution drops that NUL. setfattr -v then stores
a value one byte short of the one the image's own files carry. This reads and
writes the bytes directly instead, so an injected file is labelled exactly the
way the file it was modelled on is.

The reference is normally a labelled file in the same directory, found by the
script rather than named by the caller: a module takes its label from a module,
a keylayout from a keylayout, an init fragment from an init fragment, and a
vendor binary from a vendor binary.

The sibling rule is not always the right one, so a listing line may name its own
reference: a service that init executes with no seclabel runs in the domain the
policy gives the file it execs, which is not necessarily the domain its
directory's siblings carry. That is how the pressure-key helper this port used
to ship was labelled -- it was executed the way the image's own
init.pw3.usb.modules.rc executes /system/bin/pw3-usb-check, so it took
pw3-usb-check's label, which lives in another directory. Patch 1058 removed the
helper, so no line names a reference today; the form stays for the next file
that needs one.

usage: copy-selinux-label.py LISTING
  LISTING   one entry per line, for every file that has to end up labelled:
              PATH                 take the label from a labelled sibling
              PATH <TAB> REFERENCE take the label from REFERENCE
            A wrong label is an SELinux denial at boot with nothing in the build
            to say so, so a path with no reference and no labelled sibling is an
            error rather than a file left for the policy default to guess at.
"""
import os
import sys


def labelled_sibling(path):
    directory = os.path.dirname(path)
    for name in sorted(os.listdir(directory)):
        candidate = os.path.join(directory, name)
        if candidate == path or not os.path.isfile(candidate):
            continue
        try:
            if os.getxattr(candidate, 'security.selinux'):
                return candidate
        except OSError:
            continue
    return None


def main():
    if len(sys.argv) != 2:
        sys.exit('usage: copy-selinux-label.py LISTING')
    with open(sys.argv[1]) as listing:
        entries = [line.rstrip('\n') for line in listing if line.strip()]
    if not entries:
        sys.exit('the listing is empty; nothing was injected')
    labelled = 0
    for entry in entries:
        path, _, named = entry.partition('\t')
        path = path.strip()
        named = named.strip()
        if not path:
            sys.exit('an entry in the listing has no path: %r' % entry)
        if not os.path.lexists(path):
            sys.exit('no such injected file: %s' % path)
        reference = named or labelled_sibling(path)
        if reference is None:
            sys.exit('no labelled sibling for %s in %s, and no reference was named'
                     % (path, os.path.dirname(path)))
        if not os.path.lexists(reference):
            sys.exit('the named label reference %s for %s does not exist' % (reference, path))
        try:
            label = os.getxattr(reference, 'security.selinux')
        except OSError as error:
            sys.exit('the label reference %s carries no security.selinux: %s'
                     % (reference, error))
        try:
            os.setxattr(path, 'security.selinux', label)
        except OSError as error:
            sys.exit('cannot set security.selinux on %s: %s' % (path, error))
        labelled += 1
        print('  %s <- %s (%s)'
              % (path, os.path.basename(reference),
                 label.rstrip(b'\0').decode('ascii', 'replace')))
    print('labelled %d file(s)' % labelled)


if __name__ == '__main__':
    main()
