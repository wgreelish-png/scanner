import contextlib
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('testflight_archive', Path(__file__).with_name('testflight_archive.py'))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

TEAM = 'ABCDE12345'
BUNDLE = 'com.example.ReleaseFixture'
ARGS = ['--team', TEAM, '--bundle-id', BUNDLE]
APP = {'CONFIGURATION': 'Release', 'PLATFORM_NAME': 'iphoneos', 'DEVELOPMENT_TEAM': TEAM,
       'PRODUCT_BUNDLE_IDENTIFIER': BUNDLE, 'CODE_SIGN_STYLE': 'Automatic', 'CODE_SIGNING_ALLOWED': 'YES',
       'SKIP_INSTALL': 'NO', 'MARKETING_VERSION': '1.0', 'CURRENT_PROJECT_VERSION': '142'}


def settings(*rows):
    return subprocess.CompletedProcess([], 0, stdout=json.dumps(rows), stderr='')


def app_row(overrides=None):
    return {'target': 'CardShowScanner', 'buildSettings': APP | (overrides or {})}


def invoke(args):
    output, errors = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
        result = module.main(args)
    return result, output.getvalue(), errors.getvalue()


def write_fixture(archive, bundle=BUNDLE):
    app = archive / 'Products' / 'Applications' / 'CardShowScanner.app'
    app.mkdir(parents=True)
    with (archive / 'Info.plist').open('wb') as file:
        plistlib.dump({'ApplicationProperties': {'ApplicationPath': 'Applications/CardShowScanner.app',
                                                 'CFBundleIdentifier': BUNDLE, 'Team': TEAM}}, file)
    with (app / 'Info.plist').open('wb') as file:
        plistlib.dump({'CFBundleIdentifier': bundle}, file)


class TestFlightArchiveTests(unittest.TestCase):
    def test_check_uses_only_app_device_release_settings_and_never_archives(self):
        test_target = {'target': 'CardShowScannerTests', 'buildSettings': {'DEVELOPMENT_TEAM': 'OTHER12345'}}
        with patch.object(module.subprocess, 'run', return_value=settings(test_target, app_row())) as run:
            status, output, errors = invoke(['check', *ARGS])
        self.assertEqual(status, 0)
        self.assertIn('1.0 (142)', output)
        self.assertEqual(errors, '')
        run.assert_called_once()
        command = run.call_args.args[0]
        self.assertEqual(command[-2:], ['-showBuildSettings', '-json'])
        self.assertIn('generic/platform=iOS', command)
        self.assertEqual(command[command.index('-configuration') + 1], 'Release')
        self.assertNotIn('-allowProvisioningUpdates', command)

    def test_bad_or_ambiguous_settings_prevent_archive_and_directory_creation(self):
        reports = [settings(app_row({'DEVELOPMENT_TEAM': 'OTHER12345'})),
                   settings(app_row({'PRODUCT_BUNDLE_IDENTIFIER': 'com.example.Other'})),
                   settings(app_row({'CODE_SIGN_STYLE': 'Manual'})),
                   settings(app_row({'CODE_SIGNING_ALLOWED': 'NO'})),
                   settings(app_row({'PLATFORM_NAME': 'iphonesimulator'})),
                   settings(app_row({'CONFIGURATION': 'Debug'})),
                   settings(app_row({'SKIP_INSTALL': 'YES'})),
                   settings(app_row(), app_row()), settings(),
                   subprocess.CompletedProcess([], 0, stdout='unparseable', stderr=''),
                   subprocess.CompletedProcess([], 65, stdout='', stderr='SYNTHETIC_SECRET_IN_XCODE_OUTPUT')]
        with tempfile.TemporaryDirectory() as directory:
            destination = Path(directory) / 'not-created'
            for report in reports:
                with self.subTest(report=report), patch.object(module.subprocess, 'run', return_value=report) as run:
                    status, output, errors = invoke(['archive', *ARGS, '--output-dir', str(destination)])
                    self.assertEqual(status, 1)
                    self.assertFalse(destination.exists())
                    self.assertNotIn('Signed archive verified', output)
                    self.assertNotIn('SYNTHETIC_SECRET', errors)
                    run.assert_called_once()

    def test_archive_creates_a_new_directory_and_verifies_the_signed_application(self):
        def run(command, **_):
            if '-showBuildSettings' in command:
                return settings(app_row())
            if command[-1] == 'archive':
                write_fixture(Path(command[command.index('-archivePath') + 1]))
            return subprocess.CompletedProcess(command, 0)

        with tempfile.TemporaryDirectory() as directory:
            with patch.object(module.subprocess, 'run', side_effect=run) as runner:
                for _ in range(2):
                    status, output, errors = invoke(['archive', *ARGS, '--output-dir', directory])
                    self.assertEqual(status, 0)
                    self.assertEqual(errors, '')
                    self.assertIn('Signed archive verified at', output)
            archives = list(Path(directory).glob('CardShowScanner-*/*.xcarchive'))
            self.assertEqual(len(archives), 2)
            commands = [call.args[0] for call in runner.call_args_list]
            self.assertEqual([command[0] for command in commands], ['xcodebuild', 'xcodebuild', 'codesign'] * 2)
            for verified in (commands[2], commands[5]):
                self.assertIn(f'identifier "{BUNDLE}"', verified[4])
                self.assertIn(f'certificate leaf[subject.OU] = "{TEAM}"', verified[4])
                self.assertTrue(verified[-1].endswith('Products/Applications/CardShowScanner.app'))
            for command in commands:
                self.assertNotIn('-allowProvisioningUpdates', command)
                self.assertNotIn('-exportArchive', command)

    def test_archive_verification_fails_on_wrong_app_or_unsigned_output(self):
        for wrong_app in (True, False):
            with self.subTest(wrong_app=wrong_app), tempfile.TemporaryDirectory() as directory:
                def run(command, **_):
                    if '-showBuildSettings' in command:
                        return settings(app_row())
                    if command[-1] == 'archive':
                        archive = Path(command[command.index('-archivePath') + 1])
                        write_fixture(archive, 'com.example.Wrong' if wrong_app else BUNDLE)
                        return subprocess.CompletedProcess(command, 0)
                    return subprocess.CompletedProcess(command, 1, stderr='SYNTHETIC_SIGNATURE_DETAIL')

                with patch.object(module.subprocess, 'run', side_effect=run) as runner:
                    status, output, errors = invoke(['archive', *ARGS, '--output-dir', directory])
                self.assertEqual(status, 1)
                self.assertNotIn('Signed archive verified', output)
                self.assertEqual(runner.call_count, 2 if wrong_app else 3)
                self.assertNotIn('SYNTHETIC_SIGNATURE_DETAIL', errors)


if __name__ == '__main__':
    unittest.main()
