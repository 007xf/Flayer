"""Verify-only fixture for the packaged app's edition identity; does not build or sign."""
import json
import pathlib
import plistlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / 'package-flayer.py'


class AppEditionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.app = pathlib.Path(tmp.name) / 'Sample.app'
        contents = self.app / 'Contents'
        self.info = contents / 'Info.plist'
        resources = contents / 'Resources' / 'Flayer_Flayer.bundle' / 'Resources'
        shaders, mpv = resources / 'Shaders', resources / 'MPVShaders'
        shaders.mkdir(parents=True); mpv.mkdir()
        entries = []
        for i in range(20):
            name = f'shared{i}' if i < 19 else 'bt601To709'
            kind = 'mpc-hc-port' if i < 19 else 'flayer-original'
            (shaders / (name + '.metal.txt')).touch()
            (mpv / (name + '.glsl')).touch()
            entries.append(dict(id=name, kind=kind, resource=name + '.glsl'))
        (shaders / 'shader_manifest.json').write_text(json.dumps(dict(effects=entries)), encoding='utf-8')
        (mpv / '01 着色器目录.json').write_text(json.dumps(dict(ports=entries)), encoding='utf-8')

    def check(self, info, succeeds):
        self.info.write_bytes(plistlib.dumps(info))
        result = subprocess.run([sys.executable, '-I', str(SCRIPT), '--verify-edition', str(self.app), 'public'],
                                text=True, capture_output=True, check=False)
        self.assertEqual(result.returncode == 0, succeeds, result.stdout + result.stderr)
        if not succeeds:
            self.assertIn('FlayerEdition', result.stderr)

    def test_matches(self):
        self.check({'FlayerEdition': 'public'}, True)

    def test_missing(self):
        self.check({}, False)

    def test_disagrees(self):
        self.check({'FlayerEdition': 'full'}, False)


if __name__ == '__main__':
    unittest.main()
