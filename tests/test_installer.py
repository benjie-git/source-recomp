"""Natif Installer (installer/*.swift): the parts that need no window. The
app is compiled as it is and run with --self-test (what it reads from the
build's output) and --detect (on a made-up home folder)."""
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(platform.system() == 'Darwin' and platform.machine() == 'arm64' and shutil.which('swiftc'),
                     'needs swiftc on an Apple silicon Mac')
class InstallerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.folder.cleanup)
        cls.binary = Path(cls.folder.name) / 'installer'
        subprocess.run(['swiftc', '-Onone', '-parse-as-library', '-swift-version', '5',
                        '-target', 'arm64-apple-macos13.0', *map(str, sorted((ROOT / 'installer').glob('*.swift'))),
                        '-o', str(cls.binary)], check=True, capture_output=True, text=True)
        text = subprocess.run([str(cls.binary), '--self-test'], check=True, capture_output=True, text=True).stdout
        cls.sections = {}
        for line in text.splitlines():
            if line.startswith('# '):
                current = cls.sections[line[2:]] = []
            else:
                current.append(line)

    def test_progress_comes_from_the_printed_counts(self):
        self.assertEqual(self.sections['game'], [
            'prepare 0/0 - | Checking the developer tools',
            'prepare 0/0 - | Something new',
            'translate 0/0 - | Reading the game’s code',
            'translate 40/80 - | Translating code',
            'compile 0/0 - | Starting the compiler',
            'compile 33/330 - | Compiling files',
            'compile 165/330 60 | Compiling files',
            'compile 0/0 - | Linking',
            'package 0/0 - | Putting the app together'])
        # Nothing to recompile: no count is printed, none is made up.
        self.assertTrue(all(' 0/0 ' in line for line in self.sections['rebuild']))
        # The map compilers' own counts stay in their phase.
        self.assertTrue(all(line.startswith('puzzleMaker ') for line in self.sections['puzzle maker']))

    def test_the_tools_still_print_what_the_installer_reads(self):
        for name, texts in {'tools/lift.py': ["f'  lifted {", " named roots, "],
                            'tools/build_game.py': ["f'  compiled {", "f'generated C up to date"],
                            'setup.sh': ['step "Recompiling ', 'step "Building the Puzzle Maker ', 'step "Creating ',
                                         "printf 'error: %s", "printf 'warning: %s"]}.items():
            source = (ROOT / name).read_text()
            for text in texts:
                self.assertIn(text, source, name)

    def test_failures_point_to_their_fix(self):
        fixes = [line.split(' | ')[0] for line in self.sections['failures']]
        self.assertEqual(fixes, ['files', 'retry', 'tools', 'retry', 'retry', 'retry', 'retry'])
        self.assertTrue(self.sections['failures'][1].endswith('download_depot 620 661 6767451192724244061'))

    def test_a_growing_depot_is_not_complete(self):
        self.assertEqual(self.sections['depot folder'], [
            'at launch: waiting 10', 'first files: waiting 20', 'growing: waiting 30', 'same size: found -',
            'already there at launch: found -'])

    def test_steam_console_commands(self):
        self.assertEqual(self.sections['commands'], [
            'portal2: download_depot 620 621 | download_depot 620 661 6767451192724244061 | download_depot 620 624',
            'hl2: download_depot 220 221 | download_depot 220 224 | -',
            'portal1: download_depot 400 401 | download_depot 400 404 | -',
            'mel: download_depot 317400 317401 | download_depot 317400 317404 | -'])

    def test_detection(self):
        with tempfile.TemporaryDirectory() as home:
            steamapps = Path(home) / 'Library/Application Support/Steam/steamapps'
            for name in ('common/Half-Life 2/hl2_complete/gameinfo.txt', 'content/app_220/depot_224/hl2_linux',
                         'content/app_220/depot_224/bin/engine.so', 'content/app_220/depot_224/hl2_complete/bin/server.so',
                         'content/app_400/depot_404/hl2_linux'):
                (steamapps / name).parent.mkdir(parents=True, exist_ok=True)
                (steamapps / name).write_text('x')
            out = subprocess.run([str(self.binary), '--detect'], check=True, capture_output=True, text=True,
                                 env={**os.environ, 'HOME': home}).stdout
        self.assertIn(f'hl2: game {steamapps}/common/Half-Life 2, linux {steamapps}/content/app_220/depot_224, '
                      'windows - (ticked)', out)
        self.assertIn('portal1: game -, linux -, windows -\n', out)   # an incomplete depot does not count


if __name__ == '__main__':
    unittest.main()
