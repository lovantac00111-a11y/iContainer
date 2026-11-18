"""Assign CI releases a monotonically increasing three-component app version."""
import os
import plistlib
from pathlib import Path


def prepare(path, run_number, attempt):
    if run_number < 1 or not 1 <= attempt < 100:
        raise ValueError('Expected a positive run number and attempt between 1 and 99')
    info = plistlib.loads(path.read_bytes())
    base = info.get('LCBaseVersion', info['CFBundleShortVersionString'])
    parts = base.split('.')
    if len(parts) != 3 or not all(part.isdecimal() for part in parts):
        raise ValueError(f'Expected major.minor.patch, got {base!r}')
    major, minor, patch = map(int, parts)
    # SideStore may ignore build-only changes. Increase the actual marketing
    # version in the IPA as well as in the generated source; never change JSON alone.
    info['LCBaseVersion'] = base
    info['CFBundleShortVersionString'] = f'{major}.{minor}.{patch + run_number * 100 + attempt}'
    info['CFBundleVersion'] = f'{run_number}.{attempt}'
    path.write_bytes(plistlib.dumps(info))
    return info


if __name__ == '__main__':
    info = prepare(Path('LiveContainer/Info.plist'), int(os.environ['GITHUB_RUN_NUMBER']),
                   int(os.environ['GITHUB_RUN_ATTEMPT']))
    print(f"Release version: {info['CFBundleShortVersionString']} ({info['CFBundleVersion']})")
