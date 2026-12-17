"""Copy Portal 2's Windows client.dll into the game copy before compiling.

The Linux engine checks the CRC of ``portal2/bin/client.dll`` against the
server during signon (CL_CheckCRCs) without loading it. The real Windows file
comes from Steam's depot 624 (Windows binaries), either already in a Windows
Steam install or downloaded separately with ``download_depot 620 624``. It is
copied to ``<game_root>/portal2/bin/client.dll`` at build time so it also
matches a mainline Steam host (two recompiled copies then agree as well).

Earlier builds wrote a placeholder with a fixed CRC into the user overlay;
those files shadow the real one (the overlay is searched first), so any copy
with that exact content is removed.
"""
from pathlib import Path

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


def _sources(config, game_root):
    """Where the real Windows client.dll may be, in order of preference."""
    windows_root = config.get('windows_root')
    if windows_root:
        yield Path(windows_root).expanduser() / RELATIVE
    # depot_624 downloaded next to depot_621 (Steam's content/app_620 folder)
    yield game_root.parent / 'depot_624' / RELATIVE


def missing_message():
    return (
        "error: Portal 2's Windows client.dll (portal2/bin/client.dll) was not found: "
        "the engine checks its CRC at signon for LAN co-op and Steam servers.\n"
        'In the Steam console (open steam://open/console), type "download_depot 620 624", '
        'wait for "Depot download complete", then re-run ./setup.sh.\n'
    )


def install(config):
    """Put the real client.dll in config['game_root'] (Portal 2 only).

    Returns the destination path, or None for another game. Raises
    MissingClientDll when neither the game copy nor depot 624 has a real file.
    """
    if (config.get('game') or 'portal2') != 'portal2':
        return None
    user_dir = config.get('user_dir')
    if user_dir:
        _remove_legacy_placeholders(Path(user_dir).expanduser())
    game_root = Path(config['game_root']).expanduser()
    destination = game_root / RELATIVE
    existing = _contents(destination)
    if existing and existing != LEGACY_PLACEHOLDER:
        return destination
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
