"""Build-time copy of Portal 2's Windows client.dll (tools/client_dll.py)."""
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
import client_dll  # noqa: E402


class ClientDllTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.tmp = Path(directory.name)
        self.game = self.tmp / 'depot_621'
        (self.game / 'portal2').mkdir(parents=True)
        self.depot = self.tmp / 'depot_624'
        (self.depot / 'portal2/bin').mkdir(parents=True)
        (self.depot / 'portal2/bin/client.dll').write_bytes(b'real-client-dll')
        self.user = self.tmp / 'userdata'
        self.user.mkdir()
        self.config = {'game': 'portal2', 'game_root': str(self.game), 'user_dir': str(self.user)}

    def test_copies_real_client_dll_from_windows_depot(self):
        destination = client_dll.install(self.config)
        self.assertEqual(destination, self.game / 'portal2/bin/client.dll')
        self.assertEqual(destination.read_bytes(), b'real-client-dll')
        # The old placeholder in the user overlay would hide the real file.
        for relative in client_dll.LEGACY_OVERLAYS:
            stub = self.user / relative
            stub.parent.mkdir(parents=True, exist_ok=True)
            stub.write_bytes(client_dll.LEGACY_PLACEHOLDER)
        # Another placeholder written after the copy: the next build removes it.
        keep = self.user / 'bin/client.dll'
        keep.write_bytes(client_dll.LEGACY_PLACEHOLDER)
        real = self.user / 'portal2/bin/client.dll'
        real.write_bytes(b'user-real-dll')
        client_dll.install(self.config)
        self.assertEqual(real.read_bytes(), b'user-real-dll')
        self.assertFalse(keep.exists())

    def test_depot_next_to_the_game_copy_is_found_without_config_key(self):
        destination = client_dll.install(self.config)
        self.assertEqual(destination.read_bytes(), b'real-client-dll')
        # Matching content on a second build stays untouched.
        destination.write_bytes(b'real-client-dll')
        self.assertEqual(client_dll.install(self.config), destination)

    def test_existing_real_game_copy_file_is_kept(self):
        destination = self.game / 'portal2/bin/client.dll'
        destination.parent.mkdir(parents=True)
        destination.write_bytes(b'steam-windows-install')
        client_dll.install(self.config)
        self.assertEqual(destination.read_bytes(), b'steam-windows-install')

    def test_placeholder_in_the_game_copy_is_replaced(self):
        destination = self.game / 'portal2/bin/client.dll'
        destination.parent.mkdir(parents=True)
        destination.write_bytes(client_dll.LEGACY_PLACEHOLDER)
        client_dll.install(self.config)
        self.assertEqual(destination.read_bytes(), b'real-client-dll')

    def test_missing_depot_asks_for_download_depot(self):
        (self.depot / 'portal2/bin/client.dll').unlink()
        with self.assertRaises(client_dll.MissingClientDll) as caught:
            client_dll.install(self.config)
        self.assertIn('download_depot 620 624', str(caught.exception))
        self.assertFalse((self.game / 'portal2/bin/client.dll').exists())

    def test_other_games_are_not_touched(self):
        config = dict(self.config, game='hl2')
        self.assertIsNone(client_dll.install(config))
        self.assertFalse((self.game / 'portal2/bin/client.dll').exists())


if __name__ == '__main__':
    unittest.main()
