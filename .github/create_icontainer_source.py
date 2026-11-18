"""Generate a SideStore source from the exact published IPA (no API dependency)."""
import argparse
import json
import plistlib
import zipfile
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import quote


def generate(ipa, repository, tag, commit):
    with zipfile.ZipFile(ipa) as archive:
        names = [n for n in archive.namelist() if n.startswith('Payload/')
                 and n.count('/') == 2 and n.endswith('.app/Info.plist')]
        if len(names) != 1:
            raise ValueError('Expected exactly one main app in IPA')
        info = plistlib.loads(archive.read(names[0]))
        root = names[0].removesuffix('Info.plist')
        if not any(n.startswith(root + 'Frameworks/SideStoreApp.framework/') for n in archive.namelist()):
            raise ValueError('Expected the IPA with bundled SideStore')
    version = str(info['CFBundleShortVersionString'])
    build = str(info['CFBundleVersion'])
    bundle = info['CFBundleIdentifier']
    if '$(' in bundle:
        raise ValueError('Unresolved bundle identifier')
    url = f'https://github.com/{repository}/releases/download/{quote(tag, safe="")}/{quote(ipa.name, safe="")}'
    date = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    description = f'iContainer build {build} ({commit[:7]})'
    entry = dict(version=version, buildVersion=build, date=date,
                 localizedDescription=description, downloadURL=url, size=ipa.stat().st_size,
                 minOSVersion=info.get('MinimumOSVersion', '15.0'))
    template = json.loads(Path('.github/apps_ss_lc.json').read_text(encoding='utf-8'))
    icon = f'https://raw.githubusercontent.com/{repository}/{commit}/screenshots/AppIcon1024.png'
    app = dict(name='iContainer + SideStore', bundleIdentifier=bundle,
               developerName=repository.split('/')[0], localizedDescription='iContainer with built-in SideStore.',
               iconURL=icon, versions=[entry], version=version, buildVersion=build,
               versionDate=date, versionDescription=description, downloadURL=url,
               size=ipa.stat().st_size, appPermissions=template['apps'][0]['appPermissions'])
    return dict(name='iContainer Updates', identifier='icontainer.' + repository.replace('/', '.'),
                website=f'https://github.com/{repository}', iconURL=icon,
                subtitle='iContainer + SideStore builds', apps=[app], news=[])


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--ipa', type=Path, required=True)
    parser.add_argument('--repository', required=True)
    parser.add_argument('--tag', required=True)
    parser.add_argument('--commit', required=True)
    parser.add_argument('--output', type=Path, default=Path('icontainer-source.json'))
    args = parser.parse_args()
    result = generate(args.ipa, args.repository, args.tag, args.commit)
    args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
