"""Optional build-time maker labels from a local IEEE MA-L oui.txt. No downloads."""
import json
import re
import sys


def labels(lines):
    groups = {}
    for line in lines:
        row = re.fullmatch(r'([0-9a-f]{2}-[0-9a-f]{2}-[0-9a-f]{2})\s+\(hex\)\s+(.+)', line.strip(), re.I)
        if not row:
            continue
        prefix, name = row.groups()
        if int(prefix[:2], 16) & 3 or name.lower() == 'private':
            continue
        groups.setdefault(name, set()).add(prefix.lower().replace('-', ''))
    return [[name, None, ' '.join(sorted(groups[name]))] for name in sorted(groups)]


if __name__ == '__main__':
    with open(sys.argv[1], encoding='utf-8-sig') as source:
        rows = labels(source)
    if not rows:
        sys.exit('No public MA-L entries found in the supplied oui.txt')
    print('\nwindow.LOOKOUT_DEVICE_RULES.extra = ' + json.dumps(rows, separators=(',', ':')) + ';')
