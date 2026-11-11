#!/usr/bin/env python3
"""Generate native host projects with the operator's Flutter SDK; keep app sources intact."""
from pathlib import Path
import argparse
import plistlib
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
PLATFORMS = ('android', 'ios', 'linux', 'macos', 'windows')
ANDROID = 'http://schemas.android.com/apk/res/android'

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--platforms', default=','.join(PLATFORMS), help='Comma-separated native targets')
    args = parser.parse_args()
    platforms = args.platforms.split(',')
    if not platforms or any(p not in PLATFORMS for p in platforms):
        parser.error('Choose native targets from: '+','.join(PLATFORMS))
    flutter = shutil.which('flutter')
    if flutter is None:
        parser.error('Flutter is not on PATH. Install a Flutter SDK and run flutter doctor first.')
    with tempfile.TemporaryDirectory(prefix='ecai-flow-platforms-') as temporary:
        generated = Path(temporary)/'ecai_flow'
        subprocess.run([flutter, 'create', '--no-pub', '--project-name', 'ecai_flow',
            '--org', 'com.damagebdd', '--platforms='+','.join(platforms), str(generated)], check=True)
        for platform in platforms:
            destination = ROOT/platform
            if destination.exists():
                print(f'Preserving existing {platform}/ host project')
            else:
                shutil.copytree(generated/platform, destination)
                print(f'Created {platform}/')
        if not (ROOT/'.metadata').exists() and (generated/'.metadata').exists():
            shutil.copy2(generated/'.metadata', ROOT/'.metadata')
    # Ensure release Android builds can use HTTPS. Cleartext is DEBUG-only.
    main_manifest = ROOT/'android/app/src/main/AndroidManifest.xml'
    if main_manifest.exists():
        ET.register_namespace('android', ANDROID)
        tree = ET.parse(main_manifest); element = tree.getroot()
        if not any(x.get('{'+ANDROID+'}name') == 'android.permission.INTERNET'
                   for x in element.findall('uses-permission')):
            element.insert(0, ET.Element('uses-permission', {'{'+ANDROID+'}name':'android.permission.INTERNET'}))
            tree.write(main_manifest, encoding='utf-8', xml_declaration=True)
        debug = ROOT/'android/app/src/debug/AndroidManifest.xml'
        if debug.exists():
            tree = ET.parse(debug); element = tree.getroot()
        else:
            element = ET.Element('manifest'); tree = ET.ElementTree(element); debug.parent.mkdir(parents=True, exist_ok=True)
        application = element.find('application')
        if application is None: application = ET.SubElement(element, 'application')
        application.set('{'+ANDROID+'}usesCleartextTraffic', 'true')
        tree.write(debug, encoding='utf-8', xml_declaration=True)
    # Permit outbound HTTPS in sandboxed macOS apps; retain all existing entitlements.
    for name in ('DebugProfile.entitlements', 'Release.entitlements'):
        path = ROOT/'macos/Runner'/name
        if path.exists():
            data = plistlib.loads(path.read_bytes())
            data['com.apple.security.network.client'] = True
            path.write_bytes(plistlib.dumps(data))
    subprocess.run([flutter, 'pub', 'get'], cwd=ROOT, check=True)
    print('Native projects ready. Run flutter analyze, flutter test, then flutter run.')

if __name__ == '__main__':
    main()
