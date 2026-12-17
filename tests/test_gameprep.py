import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
import gameprep


class GamePrepTests(unittest.TestCase):
    def test_game_addresses_stay_stable_and_tools_have_separate_layout(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'bin/linux32').mkdir(parents=True)
            (root / 'portal2_linux').touch()
            names = ['libtier0.so', 'libvstdlib.so', 'client.so', 'server.so', 'engine.so']
            for name in names:
                (root / 'bin/linux32' / name).touch()
            def elf(path, *_):
                start = 0x08048000 if path.name == 'vbsp_linux' else 0
                size = 0x08800000 if start else 0x12345
                return mock.Mock(loads=[(1, 0, start, 0, 0, size)])
            with mock.patch.object(gameprep, 'Elf', side_effect=elf):
                before = gameprep.plan({'linux_root': str(root)})
                authoring = ['puzzlemaker_dll.so', 'vrad_dll.so', 'vvis_dll.so', 'bsppack.so']
                for name in authoring + ['vbsp_linux']:
                    (root / 'bin/linux32' / name).touch()
                self.assertEqual(gameprep.plan({'linux_root': str(root)}), before)
                tool = gameprep.plan({'linux_root': str(root)}, 'vbsp')
            names = {p.name for p, _, _ in tool}
            self.assertTrue({'vrad_dll.so', 'vvis_dll.so', 'bsppack.so', 'vbsp_linux'} <= names)
            self.assertFalse({'client.so', 'server.so', 'portal2_linux', 'puzzlemaker_dll.so'} & names)
            self.assertTrue(all(base >= 0x11000000 for p, base, _ in tool if p.suffix == '.so'))
            self.assertEqual(tool[-1][1], 0)  # ET_EXEC keeps its linked addresses.
            self.assertTrue(all(base + size < 0x30000000 for _, base, size in tool))

    def test_mel_et_exec_game_lib_dirs_and_system_libs(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            linux = root / 'depot_317404'
            game_dir = root / 'Portal Stories Mel'
            syslib = root / 'debian-i386'
            (linux / 'bin').mkdir(parents=True)
            (game_dir / 'portal_stories/bin').mkdir(parents=True)
            syslib.mkdir(parents=True)
            (linux / 'portal2_linux').touch()
            for name in ('libtier0.so', 'libvstdlib.so', 'engine.so'):
                (linux / 'bin' / name).touch()
            for name in ('client.so', 'server.so'):
                (game_dir / 'portal_stories/bin' / name).touch()
            for name in ('libstdc++.so.6', 'libgcc_s.so.1'):
                (syslib / name).touch()
            def elf(path, *_):
                if path.name == 'portal2_linux':
                    return mock.Mock(e_type=2, loads=[(1, 0, 0x08048000, 0, 0, 0x10000)])
                return mock.Mock(e_type=3, loads=[(1, 0, 0, 0, 0, 0x20000)])
            config = {'game': 'mel', 'linux_root': str(linux), 'game_root': str(game_dir), 'system_lib_dir': str(syslib)}
            with mock.patch.object(gameprep, 'Elf', side_effect=elf):
                planned = gameprep.plan(config)
            by_name = {p.name: (p, base) for p, base, _ in planned}
            self.assertEqual(by_name['portal2_linux'][1], 0)  # ET_EXEC keeps its linked base
            self.assertEqual(by_name['server.so'][0].parent, game_dir / 'portal_stories/bin')
            self.assertEqual(by_name['libstdc++.so.6'][0].parent, syslib)
            self.assertEqual(by_name['libgcc_s.so.1'][0].parent, syslib)
            # No two relocatable modules overlap.
            self.assertEqual(len({base for p, base, _ in planned if p.name != 'portal2_linux'}), len(planned) - 1)

    def test_depot_check_names_the_binaries_of_another_release(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'bin/linux32').mkdir(parents=True)
            (root / 'bin/linux32/engine.so').write_bytes(b'old')
            (root / 'bin/linux32/tier0.so').write_bytes(b'same')
            pinned = root / 'depot.json'
            sha = lambda data: hashlib.sha256(data).hexdigest()
            pinned.write_text(json.dumps({'depot_id': 661, 'manifest': '123', 'sha256': {
                'bin/linux32/engine.so': sha(b'old'), 'bin/linux32/tier0.so': sha(b'same')},
                'tools': {'vbsp': {'bin/linux32/tier0.so': sha(b'same'), 'bin/linux32/extra.so': sha(b'')}}}))
            config = {'linux_root': str(root)}
            modules = [(root / 'bin/linux32/engine.so', 0, 0), (root / 'bin/linux32/tier0.so', 0, 0)]
            with mock.patch.dict(gameprep.games.GAMES['portal2'], depot=str(pinned)):
                check = lambda mods, tool=None: gameprep.depot_mismatch(
                    config, gameprep.module_hashes(config, mods), tool)[0]
                self.assertEqual(check(modules), [])
                # The game and the map compiler each have their exact module set.
                (root / 'bin/linux32/extra.so').write_bytes(b'')
                extra = modules + [(root / 'bin/linux32/extra.so', 0, 0)]
                self.assertEqual(check(extra), ['bin/linux32/extra.so (unexpected)'])
                self.assertEqual(check(extra[1:], 'vbsp'), [])
                (root / 'bin/linux32/extra.so').write_bytes(b'changed compiler')
                self.assertEqual(check(extra[1:], 'vbsp'), ['bin/linux32/extra.so'])
                self.assertEqual(check(modules[1:]), ['bin/linux32/engine.so (missing)'])
                (root / 'bin/linux32/engine.so').write_bytes(b'updated by Valve')
                problems, info = gameprep.depot_mismatch(config, gameprep.module_hashes(config, modules))
                self.assertEqual(problems, ['bin/linux32/engine.so'])
                message = gameprep.depot_message(config, problems, info)
                self.assertIn('changed: engine.so;', message)
                # With the hashes, a report tells an older release from a damaged copy (#80),
                # and says how to replace a copy that a new download did not repair.
                hashes = gameprep.module_hashes(config, modules)
                detailed = gameprep.depot_message(config, problems, info, hashes)
                self.assertIn(f'changed: engine.so [sha256 {sha(b"updated by Valve")[:8]}, '
                              f'expected {sha(b"old")[:8]}];', detailed)
                self.assertIn('state_620_661.patch', detailed)
                self.assertTrue(detailed.startswith('error: ') and detailed.count('\n') == 1)
                self.assertIn('download_depot 620 661 123', message)
                self.assertTrue(message.startswith('error: ') and message.count('\n') == 1)
            # Games without a pinned release are not checked.
            hl2 = {'linux_root': str(root), 'game': 'hl2'}
            self.assertEqual(gameprep.depot_mismatch(hl2, gameprep.module_hashes(hl2, modules))[0], [])

    def test_builds_refuse_prep_from_another_release_or_without_the_check(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            prep = root / 'prep'
            prep.mkdir()
            pinned = root / 'depot.json'
            sha = hashlib.sha256(b'old').hexdigest()
            pinned.write_text(json.dumps({'depot_id': 661, 'manifest': '123',
                                          'sha256': {'bin/linux32/engine.so': sha}}))
            config = {'linux_root': str(root)}
            entry = {'path': str(root / 'bin/linux32/engine.so'), 'depot_path': 'bin/linux32/engine.so'}
            with mock.patch.dict(gameprep.games.GAMES['portal2'], depot=str(pinned)), \
                    mock.patch.dict(gameprep.os.environ, {}, clear=False) as environ:
                environ.pop('P2_ANY_DEPOT', None)
                self.assertIn('without the depot check', gameprep.prep_problem(config, prep))
                for legacy in ([{'path': entry['path']}], [entry], {'x': 1}, 'not json'):   # before the check, malformed
                    (prep / 'plan.json').write_text(legacy if isinstance(legacy, str) else json.dumps(legacy))
                    self.assertIn('without the depot check', gameprep.prep_problem(config, prep))
                (prep / 'plan.json').write_text(json.dumps([dict(entry, sha256=sha)]))
                self.assertIsNone(gameprep.prep_problem(config, prep))
                (prep / 'plan.json').write_text(json.dumps([dict(entry, sha256='0' * 64)]))
                # The prepared files may come from another folder than linux_root today:
                # the error names the preparation and gameprep.py, not the current depot.
                problem = gameprep.prep_problem(config, prep)
                self.assertIn(f'{prep} was prepared from Linux binaries', problem)
                self.assertIn('changed: engine.so', problem)
                self.assertIn('tools/gameprep.py --game portal2 again', problem)
                self.assertNotIn('state_620_661.patch', problem)
                environ['P2_ANY_DEPOT'] = '1'
                self.assertIsNone(gameprep.prep_problem(config, prep))
            self.assertIsNone(gameprep.prep_problem({'linux_root': str(root), 'game': 'hl2'}, prep))

    def test_portal2_depot_file_lists_the_pinned_manifest(self):
        pinned = json.loads((gameprep.games.ROOT / 'config/game-depot.json').read_text())
        self.assertEqual((pinned['depot_id'], pinned['manifest']), (661, '6767451192724244061'))
        self.assertIn('bin/linux32/engine.so', pinned['sha256'])

    def test_interrupted_prep_leaves_no_record(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            out = root / 'prep'
            out.mkdir()
            (out / 'plan.json').write_text('[{"sha256": "old record"}]')
            config = {'linux_root': str(root), 'game': 'hl2'}
            argv = ['gameprep.py', '--game', 'hl2', '--out', str(out)]
            with mock.patch.object(sys, 'argv', argv), \
                    mock.patch.object(gameprep.localconfig, 'game_config', return_value=config), \
                    mock.patch.object(gameprep, 'plan', return_value=[]), \
                    mock.patch.object(gameprep.subprocess, 'run', side_effect=gameprep.subprocess.CalledProcessError(1, 'elfprep')):
                with self.assertRaises(gameprep.subprocess.CalledProcessError):
                    gameprep.main()
            self.assertFalse((out / 'plan.json').exists())
