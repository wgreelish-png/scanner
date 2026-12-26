#!/usr/bin/env python3
"""Check the app's Release signing or create a local signed iPhone archive."""

import argparse
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
from xml.parsers.expat import ExpatError

ROOT = Path(__file__).resolve().parents[1]
SCHEME = 'CardShowScanner'
XCODEBUILD = ['xcodebuild', '-project', 'CardShowScanner.xcodeproj', '-scheme', SCHEME,
              '-configuration', 'Release', '-destination', 'generic/platform=iOS',
              '-disableAutomaticPackageResolution']


def check_signing(team, bundle_id):
    result = subprocess.run(XCODEBUILD + ['-showBuildSettings', '-json'], cwd=ROOT,
                            capture_output=True, text=True)
    if result.returncode:
        raise ValueError('Xcode could not read the Release settings. Open CardShowScanner.xcodeproj in Xcode and check its selected developer tools.')
    try:
        settings = json.loads(result.stdout)
        app_settings = [row.get('buildSettings') for row in settings if row.get('target') == SCHEME]
    except (ValueError, TypeError, AttributeError):
        app_settings = []
    if len(app_settings) != 1 or not isinstance(app_settings[0], dict):
        raise ValueError('Xcode did not report one unambiguous CardShowScanner app target.')
    app = app_settings[0]
    if app.get('CONFIGURATION') != 'Release' or app.get('PLATFORM_NAME') != 'iphoneos':
        raise ValueError('Xcode did not resolve the Release configuration for an iPhone device.')
    if app.get('DEVELOPMENT_TEAM') != team:
        raise ValueError('The effective Release team does not match --team. Check DEVELOPMENT_TEAM in Config/Signing.local.xcconfig.')
    if app.get('PRODUCT_BUNDLE_IDENTIFIER') != bundle_id:
        raise ValueError('The effective Release bundle ID does not match --bundle-id. Check the app target and App Store Connect app record.')
    if app.get('CODE_SIGN_STYLE') != 'Automatic' or app.get('CODE_SIGNING_ALLOWED') != 'YES':
        raise ValueError('Select automatic signing and enable code signing for Release on the application target.')
    if app.get('SKIP_INSTALL') == 'YES':
        raise ValueError('Set Skip Install to No for the application target so the archive includes the app.')
    return app


def verify_archive(archive, team, bundle_id):
    try:
        with (archive / 'Info.plist').open('rb') as file:
            properties = plistlib.load(file)['ApplicationProperties']
        app_path = Path(properties['ApplicationPath'])
        if len(app_path.parts) != 2 or app_path.parts[0] != 'Applications' or app_path.suffix != '.app':
            raise ValueError
        if properties.get('CFBundleIdentifier') != bundle_id or properties.get('Team', team) != team:
            raise ValueError
        app = archive / 'Products' / app_path
        with (app / 'Info.plist').open('rb') as file:
            info = plistlib.load(file)
        if info.get('CFBundleIdentifier') != bundle_id:
            raise ValueError
    except (OSError, ValueError, KeyError, TypeError, AttributeError, ExpatError):
        raise ValueError('The archive does not contain the expected application and identity.') from None

    requirement = f'anchor apple generic and identifier "{bundle_id}" and certificate leaf[subject.OU] = "{team}"'
    result = subprocess.run(['codesign', '--verify', '--strict', '-R', requirement, str(app)],
                            capture_output=True, text=True)
    if result.returncode:
        raise ValueError('The archived application failed local signature verification for the expected team.')


def make_archive(output_dir, team, bundle_id):
    output_dir = output_dir.expanduser().resolve()
    output_dir.mkdir(parents=True, exist_ok=True)
    # Multiple runs can share an output directory without replacing an archive.
    directory = Path(tempfile.mkdtemp(prefix='CardShowScanner-', dir=output_dir))
    archive = directory / 'CardShowScanner.xcarchive'
    print(f'Archive output will be written to {archive}', flush=True)
    result = subprocess.run(XCODEBUILD + ['-archivePath', str(archive), 'archive'], cwd=ROOT)
    if result.returncode:
        raise ValueError(f'Xcode archive failed with status {result.returncode}. See the Xcode messages above.')
    verify_archive(archive, team, bundle_id)
    return archive


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    check = commands.add_parser('check', help='Compare effective Xcode settings without building')
    archive = commands.add_parser('archive', help='Build and verify a local signed .xcarchive')
    for command in (check, archive):
        command.add_argument('--team', required=True, help='Expected paid Apple Developer team ID')
        command.add_argument('--bundle-id', required=True, help='Expected app bundle identifier')
    archive.add_argument('--output-dir', type=Path, required=True, help='Parent directory for a new archive folder')
    args = parser.parse_args(argv)
    if not re.fullmatch(r'[A-Z0-9]{10}', args.team):
        parser.error('--team must have 10 uppercase letters or digits.')
    if len(args.bundle_id) > 255 or not re.fullmatch(r'[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+', args.bundle_id):
        parser.error('--bundle-id must be a dotted bundle identifier.')
    try:
        signed = check_signing(args.team, args.bundle_id)
        version = signed.get('MARKETING_VERSION', '')
        build = signed.get('CURRENT_PROJECT_VERSION', '')
        if all(isinstance(value, str) and re.fullmatch(r'[0-9]+(?:\.[0-9]+)*', value) for value in (version, build)):
            print(f'Release signing settings match the expected team and bundle ID for {version} ({build}).')
        else:
            print('Release signing settings match the expected team and bundle ID.')
        print('Confirm paid membership and app record access in Xcode and App Store Connect.')
        if args.command == 'archive':
            path = make_archive(args.output_dir, args.team, args.bundle_id)
            print(f'Signed archive verified at {path}')
    except FileNotFoundError:
        print('A required Xcode or macOS tool is unavailable. Select the installed full Xcode and try again.', file=sys.stderr)
        return 1
    except OSError:
        print('The archive directory or local build tools could not be accessed. Check the path and permissions.', file=sys.stderr)
        return 1
    except ValueError as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
