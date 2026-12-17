"""Copy Portal 2's Windows client.dll into the user overlay before compiling.

The Linux engine checks the CRC of ``portal2/bin/client.dll`` against the
server during signon (CL_CheckCRCs) without loading it. The real Windows file
comes from Steam's depot 624 (Windows binaries), either already in a Windows
Steam install or downloaded separately with ``download_depot 620 624``. It is
copied to ``<user_dir>/portal2/bin/client.dll`` at build time, never into
``game_root`` (which may be a shared Steam install), so it also matches a
mainline Steam host (two recompiled copies then agree as well).

The file is optional: single-player works without it. Build tools only warn
when it is missing; the LAN panel explains how to add it. Earlier builds wrote
a placeholder with a fixed CRC into the user overlay; any copy with that exact
content is removed.
"""
import sys
from pathlib import Path

import localconfig

RELATIVE = 'portal2/bin/client.dll'
LEGACY_PLACEHOLDER = b'source-recomp client.dll crc placeholder\n'
LEGACY_OVERLAYS = ('portal2/bin/client.dll', 'bin/client.dll')


class MissingClientDll(Exception):
    pass


def _contents(path):
    try:
        return path.read_bytes()
    except OSError:
        return None


def _remove_legacy_placeholders(user_dir):
    for relative in LEGACY_OVERLAYS:
        path = user_dir / relative
        if path.is_symlink() or not path.is_file():
            continue
        if _contents(path) == LEGACY_PLACEHOLDER:
            path.unlink(missing_ok=True)


def _user_dir(config):
    if config.get('user_dir'):
        return Path(config['user_dir']).expanduser()
    return localconfig.user_dir(config)


def _sources(config, game_root):
    """Where the real Windows client.dll may be, in order of preference."""
    windows_root = config.get('windows_root')
    if windows_root:
        yield Path(windows_root).expanduser() / RELATIVE
    # An existing real copy in a Windows Steam install (or an older build).
    yield game_root / RELATIVE
    # depot_624 downloaded next to depot_621 (Steam's content/app_620 folder)
    yield game_root.parent / 'depot_624' / RELATIVE


def missing_message():
    return (
        "Portal 2's Windows client.dll (portal2/bin/client.dll) was not found. "
        "The game still builds and single-player works, but LAN co-op and joining "
        "Steam-hosted servers need this file for the signon CRC check.\n"
        'To add it later, open the Steam console (steam://open/console), type '
        '"download_depot 620 624", wait for "Depot download complete", then '
        're-run ./setup.sh --game portal2 (the build copies it into the user data folder).\n'
    )


def install(config):
    """Put the real client.dll in the user overlay (Portal 2 only).

    Returns the destination path, or None for another game. Raises
    MissingClientDll when neither the user overlay nor depot 624 (or an
    existing game copy) has a real file.
    """
    if (config.get('game') or 'portal2') != 'portal2':
        return None
    user_dir = _user_dir(config)
    _remove_legacy_placeholders(user_dir)
    destination = user_dir / RELATIVE
    existing = _contents(destination)
    if existing and existing != LEGACY_PLACEHOLDER:
        return destination
    game_root = Path(config['game_root']).expanduser()
    source = None
    for candidate in _sources(config, game_root):
        contents = _contents(candidate)
        if contents and contents != LEGACY_PLACEHOLDER:
            source = candidate
            break
    if source is None:
        raise MissingClientDll(missing_message())
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = destination.with_name(f'.{destination.name}.tmp')
    try:
        temporary.write_bytes(source.read_bytes())
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)
    return destination


def install_or_warn(config, stream=None):
    """Like install(), but a missing client.dll only prints a warning."""
    try:
        return install(config)
    except MissingClientDll as exc:
        print(f'warning: {" ".join(str(exc).split())}', file=stream or sys.stderr)
        return None
