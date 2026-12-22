"""tools/steam_saves.py: app saves copied to the folder Steam Cloud syncs, with a fake Steam."""
import contextlib
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / 'tools'))
import games  # noqa: E402
import save_sync as ss  # noqa: E402
import steam_saves  # noqa: E402

ID = '76561198000000001'
T0 = 1_790_000_000


def write(path, data, mtime=T0):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    os.utime(path, (mtime, mtime))
    return path


class SteamSavesTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.steam = self.root / 'Steam'
        self.library = self.root / 'Other "disk"/SteamLibrary'
        self.user = self.root / 'userdata'
        self.support = self.root / 'support/Portal 2 Natif'
        self.running = False
        escaped = str(self.library).replace('"', '\\"')
        write(self.steam / 'steamapps/libraryfolders.vdf',
              f'"libraryfolders"\n{{\n"0" {{ "path"\t\t"{self.steam}" }}\n"1" {{ "path"\t\t"{escaped}" }}\n}}'.encode())

    def install(self, name):
        folder = steam_saves.SAVES[name][0]
        write(self.library / f'steamapps/appmanifest_{games.GAMES[name]["steam_appid"]}.acf',
              f'"AppState" {{ "installdir"\t\t"{folder}" }}'.encode())
        target = self.library / 'steamapps/common' / folder
        target.mkdir(parents=True)
        return target

    def run_tool(self, *args, game='portal2'):
        out = io.StringIO()
        config = {'game': game, 'user_dir': str(self.user), 'game_root': str(self.root / 'a copy')}
        with mock.patch.object(steam_saves, 'STEAM', self.steam), \
                mock.patch.object(steam_saves.localconfig, 'SUPPORT', self.support), \
                mock.patch.object(steam_saves.localconfig, 'for_game', return_value=config), \
                mock.patch.object(steam_saves, 'game_running', return_value=self.running), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = steam_saves.main(list(args))
        return code, out.getvalue()

    def test_every_game_has_save_folders(self):
        self.assertEqual(set(steam_saves.SAVES), set(games.GAMES))

    def test_push_reaches_the_installed_game_with_dates(self):
        target = self.install('portal2')
        write(self.user / f'portal2/SAVE/{ID}/1.sav', b'app')
        write(self.user / f'portal2/SAVE/{ID}/1.tga', b'picture')
        write(self.user / f'portal2/SAVE/{ID}/sp_a1.hl1', b'level state')
        write(self.user / f'portal2/SAVE/{ss.IOS_STEAM_ID}/phone.sav', b'stub account')
        code, out = self.run_tool('push')
        self.assertEqual(code, 0, out)
        copied = sorted(str(p.relative_to(target)) for p in target.rglob('*') if p.is_file())
        self.assertEqual(copied, [f'portal2/SAVE/{ID}/1.sav', f'portal2/SAVE/{ID}/1.tga'])
        self.assertEqual(int((target / copied[0]).stat().st_mtime), T0)
        self.assertIn('nothing copied', self.run_tool('push')[1])

    def test_half_life_2_episodes(self):
        target = self.install('hl2')
        for save in ('hl2/save/a.sav', 'hl2/save/a.sav.kv', 'ep2/save/b.sav'):
            write(self.user / save, b'x')
        self.assertEqual(self.run_tool('push', game='hl2')[0], 0)
        for save in ('hl2/save/a.sav', 'hl2/save/a.sav.kv', 'ep2/save/b.sav'):
            self.assertTrue((target / save).is_file(), save)
        self.assertTrue((self.support.with_name('Half-Life 2 Natif') / 'save-sync/steam.json').is_file())

    def test_replaced_save_is_backed_up_and_newer_steam_save_kept(self):
        target = self.install('portal2')
        old = write(target / f'portal2/SAVE/{ID}/autosave.sav', b'steam old', T0)
        newer = write(target / f'portal2/SAVE/{ID}/quick.sav', b'steam newer', T0 + 100)
        write(self.user / f'portal2/SAVE/{ID}/autosave.sav', b'app', T0 + 100)
        write(self.user / f'portal2/SAVE/{ID}/quick.sav', b'app', T0)
        code, out = self.run_tool('push')
        self.assertEqual(code, 0, out)
        self.assertEqual((old.read_bytes(), newer.read_bytes()), (b'app', b'steam newer'))
        backups = [p for p in (self.support / 'save-sync/backups').rglob('*') if p.is_file()]
        self.assertEqual([p.read_bytes() for p in backups], [b'steam old'])
        self.assertIn('quick.sav: Steam folder newer', out)

    def test_save_changed_on_both_sides_since_the_last_push(self):
        target = self.install('portal2')
        name = f'portal2/SAVE/{ID}/autosave.sav'
        write(self.user / name, b'first')
        self.run_tool('push')
        write(target / name, b'other computer', T0 + 50)
        write(self.user / name, b'app again', T0 + 100)   # newer, yet it would lose the other one
        self.assertIn('changed on both sides', self.run_tool('push')[1])
        self.assertEqual((target / name).read_bytes(), b'other computer')
        self.run_tool('push', '--force')
        self.assertEqual((target / name).read_bytes(), b'app again')

    def test_dry_run_and_status_write_nothing(self):
        target = self.install('portal2')
        write(self.user / f'portal2/SAVE/{ID}/1.sav', b'app')
        self.assertIn('would copy', self.run_tool('push', '--dry-run')[1])
        self.assertIn('only in the app', self.run_tool('status')[1])
        self.assertEqual(list(target.iterdir()), [])
        self.assertFalse(self.support.exists())

    def test_refuses_while_a_game_runs(self):
        target = self.install('portal2')
        write(self.user / f'portal2/SAVE/{ID}/1.sav', b'app')
        self.running = True
        self.assertEqual(self.run_tool('push')[0], 1)
        self.assertEqual(list(target.iterdir()), [])

    def test_game_not_installed_in_steam(self):
        write(self.user / f'portal2/SAVE/{ID}/1.sav', b'app')
        code, out = self.run_tool('push')
        self.assertEqual(code, 1)
        self.assertIn('not installed in Steam', out)
        # Steam syncs its default folder even so once it holds the cloud saves.
        default = self.steam / 'steamapps/common/Portal 2'
        write(default / f'portal2/SAVE/{ID}/old.sav', b'cloud')
        self.assertEqual(self.run_tool('push')[0], 0)
        self.assertTrue((default / f'portal2/SAVE/{ID}/1.sav').is_file())

    def test_save_folder_linked_to_steam(self):
        target = self.install('portal2')
        write(target / f'portal2/SAVE/{ID}/1.sav', b'shared')
        (self.user / 'portal2').mkdir(parents=True)
        (self.user / 'portal2/SAVE').symlink_to(target / 'portal2/SAVE')
        self.assertIn('nothing copied', self.run_tool('push', '--force')[1])
        self.assertEqual((target / f'portal2/SAVE/{ID}/1.sav').read_bytes(), b'shared')


if __name__ == '__main__':
    unittest.main()
