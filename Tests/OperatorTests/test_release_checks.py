"""Negative release gates exercise missing and contradictory evidence, never mock a release."""
import copy
import importlib.util
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('release_check', ROOT / 'scripts/check_release.py')
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)
native_spec = importlib.util.spec_from_file_location('native_check', ROOT / 'scripts/check_native_package.py')
native = importlib.util.module_from_spec(native_spec)
native_spec.loader.exec_module(native)

class ReleaseChecksTests(unittest.TestCase):
    def testControlIdentifierMustMatchExpectedChildOfApp(self):
        parent = 'dev.example.app'
        default = parent + '.controls'
        custom = parent + '.widgets.scroll'
        native.check_controls_id(parent, default)
        native.check_controls_id(parent, custom, custom)
        for actual, expected in [(custom, None), (default, custom), (default, ''),
                                 (parent, parent), (parent + '.', parent + '.'),
                                 ('dev.example.application.controls', 'dev.example.application.controls'),
                                 ('dev.other.controls', 'dev.other.controls')]:
            with self.subTest(actual=actual, expected=expected), self.assertRaisesRegex(ValueError, 'control extension'):
                native.check_controls_id(parent, actual, expected)

    def signing_bundle(self, directory):
        app = Path(directory) / 'ScrollStitchStore.app'
        extension = app / 'PlugIns/ScrollControls.appex'
        signatures = {}
        for target, bundle_id in [(app, 'dev.example.app'), (extension, 'dev.example.app.controls')]:
            target.mkdir(parents=True, exist_ok=True)
            info = {'CFBundleIdentifier': bundle_id, 'ScrollStitchAppGroup': 'group.dev.example'}
            (target / 'Info.plist').write_bytes(plistlib.dumps(info))
            signature = {'application-identifier': 'TEAM123456.' + bundle_id,
                         'com.apple.developer.team-identifier': 'TEAM123456',
                         'com.apple.security.application-groups': ['group.dev.example'],
                         'get-task-allow': False}
            signatures[target.name] = signature
            profile = {'TeamIdentifier': ['TEAM123456'], 'Entitlements': copy.deepcopy(signature)}
            (target / 'embedded.mobileprovision').write_bytes(plistlib.dumps(profile))

        def run(command, **kwargs):
            if command[0] == 'security':
                output = Path(command[-1]).read_bytes()
            elif '--verify' in command:
                output = b''
            else:
                output = plistlib.dumps(signatures[Path(command[-1]).name])
            return subprocess.CompletedProcess(command, 0, stdout=output, stderr=b'')

        return app, signatures, run

    def testDistributionRejectsMissingSignedGroupEvenWhenProfileAllowsIt(self):
        for name in ['ScrollStitchStore.app', 'ScrollControls.appex']:
            with self.subTest(target=name), tempfile.TemporaryDirectory() as directory:
                app, signatures, run = self.signing_bundle(directory)
                signatures[name].pop('com.apple.security.application-groups')
                with patch.object(release.subprocess, 'run', side_effect=run):
                    with self.assertRaisesRegex(ValueError, 'signed App Group mismatch'):
                        release.distribution_signing_check(app)

    def testDistributionRequiresMatchingSignatureAndProfileGroup(self):
        with tempfile.TemporaryDirectory() as directory:
            app, signatures, run = self.signing_bundle(directory)
            with patch.object(release.subprocess, 'run', side_effect=run):
                self.assertEqual(release.distribution_signing_check(app)['signed_targets'], 2)
                profile_path = app / 'PlugIns/ScrollControls.appex/embedded.mobileprovision'
                profile = plistlib.loads(profile_path.read_bytes())
                profile['Entitlements']['com.apple.security.application-groups'] = ['group.other']
                profile_path.write_bytes(plistlib.dumps(profile))
                with self.assertRaisesRegex(ValueError, 'profile does not authorize App Group'):
                    release.distribution_signing_check(app)

    def resource_tree(self, destination):
        for folder in ('App', 'Sources', 'Shared', 'Controls', 'Resources', 'ScrollStitch.xcodeproj'):
            shutil.copytree(ROOT / folder, destination / folder, ignore=shutil.ignore_patterns('xcuserdata'))
        for name in ('scripts/generate_project.py', 'docs/privacy-inventory.json', 'docs/app-store/metadata.zh-Hans.json'):
            target = destination / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / name, target)

    def testFullStorePackageRejectsMissingFeaturesAndWrongEdition(self):
        version, build = release.store_version(ROOT)
        info = {'ScrollStitchEdition':'appStore', 'CFBundleDisplayName':'皮蛋',
                'CFBundleShortVersionString':version, 'CFBundleVersion':build,
                'NSScreenCaptureUsageDescription':'record', 'NSAlarmKitUsageDescription':'alarm',
                'UIBackgroundModes':['screen-capture','processing','fetch'],
                'ITSAppUsesNonExemptEncryption':False}
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with self.assertRaisesRegex(ValueError, 'exactly one control extension'):
                release.store_bundle_check(root, info)
            (root/'PlugIns/ScrollControls.appex').mkdir(parents=True)
            (root/'2026.v1.json').write_text('{}')
            release.store_bundle_check(root, info)
            for field in ('CFBundleShortVersionString', 'CFBundleVersion'):
                with self.subTest(field=field), self.assertRaisesRegex(ValueError, 'version drift'):
                    release.store_bundle_check(root, {**info, field: info[field] + '0'})
            for missing in ('NSScreenCaptureUsageDescription', 'NSAlarmKitUsageDescription', 'UIBackgroundModes', 'ITSAppUsesNonExemptEncryption'):
                changed=copy.deepcopy(info); changed.pop(missing)
                with self.subTest(missing=missing), self.assertRaises(ValueError):
                    release.store_bundle_check(root, changed)
            with self.assertRaisesRegex(ValueError, 'not an App Store candidate'):
                release.store_bundle_check(root, {**info, 'ScrollStitchEdition':'developer'})
            with self.assertRaisesRegex(ValueError, 'unexpected App name'):
                release.store_bundle_check(root, {**info, 'CFBundleDisplayName':'卷轴'})
            extension = root / 'PlugIns/Hidden.appex'
            extension.mkdir(parents=True)
            with self.assertRaisesRegex(ValueError, 'exactly one control extension'):
                release.store_bundle_check(root, info)

    def testStoreMetadataMustMatchGeneratedProject(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.resource_tree(root)
            path = root / 'docs/app-store/metadata.zh-Hans.json'
            original = json.loads(path.read_text())
            for field in ('version', 'build'):
                path.write_text(json.dumps({**original, field: original[field] + '0'}))
                with self.subTest(field=field), self.assertRaisesRegex(ValueError, 'version (drift|mismatch)'):
                    release.resource_check(root)
                for invalid in ('', '$(CURRENT_PROJECT_VERSION)', 2):
                    path.write_text(json.dumps({**original, field: invalid}))
                    with self.subTest(field=field, value=invalid), self.assertRaisesRegex(ValueError, 'invalid Store'):
                        release.store_version(root)

    def testResourcesFailForMissingManifest(self):
        for folder in ('App','Controls'):
            with self.subTest(target=folder), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.resource_tree(root)
                (root / folder / 'PrivacyInfo.xcprivacy').unlink()
                with self.assertRaises(OSError):
                    release.resource_check(root)

    def testPendingReviewAndUnknownReasonCannotPass(self):
        for field, value in [('reviewStatus', 'pending'), ('reason', 'FAKE.1')]:
            with self.subTest(field=field), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.resource_tree(root)
                path = root / 'docs/privacy-inventory.json'
                data = json.loads(path.read_text())
                data['entries'][0][field] = value
                path.write_text(json.dumps(data))
                with self.assertRaises(ValueError):
                    release.resource_check(root)

    def testUnconfiguredDistributionRemainsBlocked(self):
        product = json.loads((ROOT / 'Resources/ProductInfo.json').read_text())
        product.update(supportURL=None, privacyURL=None)
        decisions = {'schemaVersion': 1, 'decisions': {name: {'status': 'deferred'} for name in release.DECISIONS}}
        blockers = release.distribution_blockers(product, decisions, 'current', 'digest')
        self.assertTrue(any('supportURL' in s for s in blockers))
        self.assertTrue(any('product_scope: deferred' in s for s in blockers))
        self.assertTrue(any('upload_approval' in s for s in blockers))

    def testConfirmedBooleanOrStaleBuildIsNotEvidence(self):
        decisions = {'schemaVersion':1, 'decisions':{name: {'status':'confirmed'} for name in release.DECISIONS}}
        blockers = release.distribution_blockers({}, decisions, 'new', 'new-digest')
        self.assertTrue(any('quality_evidence: confirmed without' in s for s in blockers))
        self.assertTrue(any('signing: evidence not bound' in s for s in blockers))
        self.assertTrue(any('upload_approval: missing/invalid review date' in s for s in blockers))

    def testProductMetadataRejectsUnsafeOrFutureInput(self):
        base = json.loads((ROOT / 'Resources/ProductInfo.json').read_text())
        release.product_check(base)
        for changes in [{'schemaVersion':2}, {'privacyURL':'javascript:alert(1)'}, {'supportURL':'https://example.com'}]:
            value = copy.deepcopy(base)
            value.update(changes)
            with self.assertRaises(ValueError):
                release.product_check(value)

if __name__ == '__main__':
    unittest.main()
