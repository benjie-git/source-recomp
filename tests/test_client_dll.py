"""Optional build-time copy of Portal 2's Windows client.dll into user data (tools/client_dll.py)."""
import io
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

    def test_copies_real_client_dll_to_user_overlay_not_game_root(self):
        destination = client_dll.install(self.config)
        self.assertEqual(destination, self.user / 'portal2/bin/client.dll')
        self.assertEqual(destination.read_bytes(), b'real-client-dll')
        self.assertFalse((self.game / 'portal2/bin/client.dll').exists())
        # Old placeholders in the user overlay are removed (both legacy paths).
        for relative in client_dll.LEGACY_OVERLAYS:
            stub = self.user / relative
            stub.parent.mkdir(parents=True, exist_ok=True)
            stub.write_bytes(client_dll.LEGACY_PLACEHOLDER)
        real = self.user / 'portal2/bin/client.dll'
        real.write_bytes(b'real-client-dll')
        keep = self.user / 'bin/client.dll'
        keep.write_bytes(b'user-real-dll')
        client_dll.install(self.config)
        self.assertEqual(real.read_bytes(), b'real-client-dll')
        self.assertFalse((self.user / 'portal2/bin/client.dll').read_bytes() == client_dll.LEGACY_PLACEHOLDER)
        # A real file at the legacy path is not mistaken for the placeholder.
        self.assertEqual(keep.read_bytes(), b'user-real-dll')

    def test_real_user_overlay_file_is_kept_without_depot(self):
        destination = self.user / 'portal2/bin/client.dll'
        destination.parent.mkdir(parents=True)
        destination.write_bytes(b'user-real-dll')
        (self.depot / 'portal2/bin/client.dll').unlink()
        self.assertEqual(client_dll.install(self.config), destination)
        self.assertEqual(destination.read_bytes(), b'user-real-dll')

    def test_depot_next_to_the_game_copy_is_found_without_config_key(self):
        destination = client_dll.install(self.config)
        self.assertEqual(destination.read_bytes(), b'real-client-dll')
        self.assertEqual(client_dll.install(self.config), destination)

    def test_existing_windows_game_copy_is_copied_to_user_overlay(self):
        source = self.game / 'portal2/bin/client.dll'
        source.parent.mkdir(parents=True)
        source.write_bytes(b'steam-windows-install')
        destination = client_dll.install(self.config)
        self.assertEqual(destination, self.user / 'portal2/bin/client.dll')
        self.assertEqual(destination.read_bytes(), b'steam-windows-install')
        self.assertEqual(source.read_bytes(), b'steam-windows-install')

    def test_placeholder_in_user_overlay_is_replaced_by_real_file(self):
        destination = self.user / 'portal2/bin/client.dll'
        destination.parent.mkdir(parents=True)
        destination.write_bytes(client_dll.LEGACY_PLACEHOLDER)
        client_dll.install(self.config)
        self.assertEqual(destination.read_bytes(), b'real-client-dll')

    def test_missing_depot_raises_and_build_only_warns(self):
        (self.depot / 'portal2/bin/client.dll').unlink()
        with self.assertRaises(client_dll.MissingClientDll) as caught:
            client_dll.install(self.config)
        self.assertIn('download_depot 620 624', str(caught.exception))
        self.assertFalse((self.game / 'portal2/bin/client.dll').exists())
        self.assertFalse((self.user / 'portal2/bin/client.dll').exists())
        out = io.StringIO()
        self.assertIsNone(client_dll.install_or_warn(self.config, out))
        warning = out.getvalue()
        self.assertTrue(warning.startswith('warning: '))
        self.assertIn('single-player works', warning)
        self.assertIn('download_depot 620 624', warning)
        self.assertFalse((self.game / 'portal2/bin/client.dll').exists())

    def test_other_games_are_not_touched(self):
        config = dict(self.config, game='hl2')
        self.assertIsNone(client_dll.install(config))
        self.assertFalse((self.game / 'portal2/bin/client.dll').exists())
        self.assertFalse((self.user / 'portal2/bin/client.dll').exists())


if __name__ == '__main__':
    unittest.main()
