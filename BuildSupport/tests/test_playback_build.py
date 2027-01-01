"""Portable regression tests for Aether dependency packaging."""
import importlib.util
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch


SUPPORT = Path(__file__).resolve().parents[1]


def module(name):
    spec = importlib.util.spec_from_file_location(name, SUPPORT / (name + '.py'))
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


embed = module('embed_playback_dependencies')


def bundle(path, name):
    path.mkdir(parents=True, exist_ok=True)
    (path / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable': name}))
    (path / name).write_bytes(b'synthetic fixture, not Mach-O')


class EmbedClosureTests(unittest.TestCase):
    def test_app_executable_uses_build_setting_before_info_plist_exists(self):
        with tempfile.TemporaryDirectory() as temp:
            app = Path(temp) / 'Vesper.app'
            app.mkdir()
            executable = app / 'Vesper'
            executable.touch()
            self.assertEqual(embed.executable(app, 'Vesper'), executable)

    def test_unsigned_package_is_prepared_for_resigning(self):
        with tempfile.TemporaryDirectory() as temp:
            app = Path(temp) / 'Vesper.app'
            signature = app / 'Frameworks/Codec.framework/_CodeSignature'
            signature.mkdir(parents=True)
            resources = signature / 'CodeResources'
            resources.write_text('upstream signature')
            binary = signature.parent / 'Codec'
            binary.write_text('framework binary')
            resources.chmod(0o444)
            binary.chmod(0o555)

            embed.prepare_for_external_signing(app)

            self.assertFalse(signature.exists())
            self.assertTrue(binary.stat().st_mode & 0o200)

    def test_transitive_dynamic_dependencies_are_embedded(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            products = root / 'Build' / 'Products' / 'Debug-iphoneos'
            app = products / 'Vesper.app'
            bundle(app, 'Vesper')
            (app / 'Vesper.debug.dylib').touch()
            for name in ['AetherLibavformat', 'AetherLibavutil']:
                bundle(products / (name + '.framework'), name)
            loads = {
                'Vesper.debug.dylib': ['AetherLibavformat'],
                'AetherLibavformat': ['AetherLibavutil'],
            }

            def output(*args):
                path = Path(args[-1])
                if '-hv' in args:
                    return 'MH_MAGIC_64 ARM64 DYLIB TWOLEVEL'
                if '-L' in args:
                    return str(path) + ':\n' + '\n'.join(
                        f'  @rpath/{name}.framework/{name} (compatibility version 1.0.0)'
                        for name in loads.get(path.name, []))
                raise AssertionError(args)

            env = {'BUILT_PRODUCTS_DIR': str(products), 'TARGET_BUILD_DIR': str(products),
                   'WRAPPER_NAME': 'Vesper.app', 'BUILD_DIR': str(root / 'Build' / 'Products'),
                   'PLATFORM_NAME': 'iphoneos', 'CODE_SIGNING_ALLOWED': 'NO'}
            with patch.dict(embed.os.environ, env), patch.object(embed, 'output', side_effect=output):
                embed.main()
            self.assertTrue((app / 'Frameworks/AetherLibavformat.framework/AetherLibavformat').is_file())
            self.assertTrue((app / 'Frameworks/AetherLibavutil.framework/AetherLibavutil').is_file())

    def check_spm_artifact_slice(self, platform, expected_slice):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            products = root / 'Build' / 'Products' / ('Debug-' + platform)
            app = products / 'Vesper.app'
            bundle(app, 'Vesper')
            (app / 'Vesper.debug.dylib').touch()
            artifacts = root / 'SourcePackages' / 'artifacts'
            libraries = ['AetherLibavformat', 'AetherLibavutil']
            for name in libraries:
                package = artifacts / 'ffmpegbuild-spm' / name / (name + '.xcframework')
                # Wrong platforms appear first, so choosing the first bundle would fail.
                for identifier in ['ios-arm64_x86_64-maccatalyst', 'ios-arm64_x86_64-simulator', 'ios-arm64']:
                    framework = package / identifier / (name + '.framework')
                    bundle(framework, name)
                    (framework / name).write_bytes(identifier.encode())
            dovi = artifacts / 'libdovi' / 'Dovi.xcframework' / 'ios-arm64'
            dovi.mkdir(parents=True)
            (dovi / 'libdovi.a').write_bytes(b'synthetic static archive')
            loads = {'Vesper.debug.dylib': ['AetherLibavformat'], 'AetherLibavformat': ['AetherLibavutil']}
            inspected = []

            def output(*args):
                path = Path(args[-1])
                if '-hv' in args:
                    inspected.append(path)
                    return 'MH_MAGIC_64 ARM64 DYLIB TWOLEVEL'
                if '-L' in args:
                    return str(path) + ':\n' + '\n'.join(
                        f'  @rpath/{name}.framework/{name} (compatibility version 1.0.0)'
                        for name in loads.get(path.name, []))
                raise AssertionError(args)

            env = {'BUILT_PRODUCTS_DIR': str(products), 'TARGET_BUILD_DIR': str(products),
                   'WRAPPER_NAME': 'Vesper.app', 'BUILD_DIR': str(root / 'Build' / 'Products'),
                   'PLATFORM_NAME': platform, 'CODE_SIGNING_ALLOWED': 'NO'}
            with patch.dict(embed.os.environ, env), patch.object(embed, 'output', side_effect=output):
                embed.main()
            self.assertEqual(len(inspected), len(libraries))
            self.assertTrue(all(path.parent.parent.name == expected_slice for path in inspected))
            for name in libraries:
                installed = app / 'Frameworks' / (name + '.framework') / name
                self.assertEqual(installed.read_bytes(), expected_slice.encode())
            self.assertFalse((app / 'Frameworks' / 'Dovi.framework').exists())

    def test_spm_artifacts_embed_device_and_exclude_simulator_and_catalyst(self):
        self.check_spm_artifact_slice('iphoneos', 'ios-arm64')

    def test_spm_artifacts_embed_simulator_and_exclude_device_and_catalyst(self):
        self.check_spm_artifact_slice('iphonesimulator', 'ios-arm64_x86_64-simulator')


if __name__ == '__main__':
    unittest.main()
