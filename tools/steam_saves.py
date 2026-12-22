#!/usr/bin/env python3
"""Copies the saves made in a recompiled app to the Steam game folder, on request.

    steam_saves.py [--game NAME] status
    steam_saves.py [--game NAME] push [--dry-run] [--force]

Steam Cloud syncs these games' saves with Auto-Cloud: the Steam client itself
scans fixed save folders of its game folder when a game session ends. The apps
write their saves to their own user data (runtime/paths.c), which Steam never
scans. `push` copies them over; Steam does the upload. The app itself still
never writes there (docs/usage.md#saves-and-steam-cloud).

Same comparison as tools/save_sync.py, with the Steam folder on the other side:
a save changed on one side only since the last push is copied, one changed on
both sides or newer in the Steam folder is kept unless --force, and whatever is
replaced is backed up first. Nothing is ever deleted.
"""
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import games  # noqa: E402
import localconfig  # noqa: E402
import save_sync as ss  # noqa: E402

STEAM = Path.home() / 'Library/Application Support/Steam'
# Steam folder name, then the save folders Steam scans, with True when it scans
# one subfolder per SteamID64. Read in the "Evaluating rule" lines of Steam's
# logs/cloud_log.txt, except Portal's: its folder is where the engine saves.
SAVES = {
    'portal2': ('Portal 2', ('portal2/SAVE',), True),
    'hl2': ('Half-Life 2', ('hl2/save', 'episodic/save', 'ep2/save', 'lostcoast/save'), False),
    'portal1': ('Portal', ('portal/save',), False),
    'mel': ('Portal Stories Mel', ('portal_stories/SAVE',), True),
}
# .sav.kv: Half-Life 2 writes one next to a save. Not the *.hl?
# level states, which the engine rebuilds from the .sav.
SYNCED = re.compile(r'.+\.(sav|sav\.kv|tga)$', re.IGNORECASE)
LABELS = {ss.SAME: 'same', ss.MAC_NEWER: 'app newer', ss.IPHONE_NEWER: 'Steam folder newer',
          ss.MAC_ONLY: 'only in the app', ss.IPHONE_ONLY: 'only in the Steam folder',
          ss.CONFLICT: 'changed on both sides'}


def _vdf_values(path, key):
    text = path.read_text(errors='replace') if path.is_file() else ''
    return [re.sub(r'\\(.)', r'\1', value)
            for value in re.findall(r'"%s"\s+"((?:[^"\\]|\\.)*)"' % key, text, re.IGNORECASE)]


def steam_folder(name, steam=None):
    """The game folder whose saves Steam syncs: the installed one, else, for a game
    Steam runs without having installed it, <default library>/common/<name>, once
    Steam has put its cloud saves there. Not game_root, which may be a copy."""
    steam = STEAM if steam is None else Path(steam)
    folder, saves, _ = SAVES[name]
    libraries = [steam]
    for value in _vdf_values(steam / 'steamapps/libraryfolders.vdf', 'path'):
        if Path(value) not in libraries:
            libraries.append(Path(value))
    for library in libraries:
        manifest = library / f'steamapps/appmanifest_{games.GAMES[name]["steam_appid"]}.acf'
        for value in _vdf_values(manifest, 'installdir'):
            if (library / 'steamapps/common' / value).is_dir():
                return library / 'steamapps/common' / value
    default = steam / 'steamapps/common' / folder
    if any((default / save).is_dir() for save in saves):
        return default
    raise ss.SyncError(f'{folder} is not installed in Steam on this Mac: Steam has no folder to sync')


def find_saves(root, name):
    """{'<save folder>/[<SteamID64>/]<file>': (mtime, size, path)} under a game or user data folder."""
    _, folders, per_account = SAVES[name]
    found = {}
    for folder in folders:
        base = Path(root) / folder
        if not base.is_dir():
            continue
        places = [(folder, base)]
        if per_account:
            places = [(f'{folder}/{d.name}', d) for d in sorted(base.iterdir())
                      if d.is_dir() and re.fullmatch(r'\d{17}', d.name) and d.name != ss.IOS_STEAM_ID]
        for prefix, place in places:
            for path in sorted(place.iterdir()):
                if path.is_file() and SYNCED.match(path.name):
                    info = path.stat()
                    found[f'{prefix}/{path.name}'] = (int(info.st_mtime), info.st_size, path)
    return found


def copy_save(source, target):
    """Copy with its date (the game sorts saves by date); never a half-written save."""
    target.parent.mkdir(parents=True, exist_ok=True)
    part = target.with_name(target.name + ss.PART)
    try:
        shutil.copy2(source, part)
        part.replace(target)
    finally:
        if part.exists():
            part.unlink()


def game_running():
    return subprocess.run(['pgrep', '-qx', '|'.join(games.EXECUTABLES)]).returncode == 0


def push(app, steam, target_root, sync_dir, force=False, dry_run=False):
    """Copies app -> Steam folder; returns the number of files copied."""
    state_path = sync_dir / 'steam.json'
    state = json.loads(state_path.read_text()) if state_path.exists() else {}
    copies, skipped, unchanged = ss.plan('push', app, steam, state, force)
    for key, verdict in skipped:
        print(f'kept {key}: {LABELS[verdict]} (--force replaces it)')
    backup = sync_dir / 'backups' / f'{time.strftime("%Y%m%d-%H%M%S")}-steam-push'
    if copies and not dry_run:
        sync_dir.mkdir(parents=True, exist_ok=True)

    def record(key, target):
        info = target.stat()
        state[key] = {'mac': list(app[key][:2]), 'iphone': [int(info.st_mtime), info.st_size]}

    try:
        for key in copies:
            print(f'{"would copy" if dry_run else "copy"} {key}'
                  f'{" (old copy backed up)" if key in steam and not dry_run else ""}')
            if dry_run:
                continue
            if key in steam:
                (backup / key).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(steam[key][2], backup / key)
            target = target_root / key
            copy_save(app[key][2], target)
            record(key, target)
        for key in unchanged:
            record(key, steam[key][2])
    finally:   # copies made before an error stay recorded
        if not dry_run and state:
            sync_dir.mkdir(parents=True, exist_ok=True)
            tmp = state_path.with_suffix('.tmp')
            tmp.write_text(json.dumps(state, indent=1, sort_keys=True) + '\n')
            tmp.replace(state_path)
    if backup.exists():
        print(f'backups: {backup}')
    return 0 if dry_run else len(copies)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    games.add_argument(parser)
    sub = parser.add_subparsers(dest='command', required=True)
    sub.add_parser('status', help='compare both folders, copy nothing')
    p = sub.add_parser('push', help='copy the app\'s saves to the Steam game folder')
    p.add_argument('--dry-run', action='store_true', help='only say what would be copied')
    p.add_argument('--force', action='store_true', help='also replace saves that are newer or changed in Steam')
    args = parser.parse_args(argv)
    config = localconfig.for_game(args.game)
    try:
        user_dir = localconfig.user_dir(config)
        target = steam_folder(config['game'])
        sync_dir = localconfig.support_dir(config) / 'save-sync'
        app, steam = find_saves(user_dir, config['game']), find_saves(target, config['game'])
        # A save folder linked to Steam's (a workaround seen in #59) is already there.
        app = {k: v for k, v in app.items() if not (k in steam and os.path.samefile(v[2], steam[k][2]))}
        print(f'app:   {user_dir}\nSteam: {target}')
        if args.command == 'status':
            state_path = sync_dir / 'steam.json'
            state = json.loads(state_path.read_text()) if state_path.exists() else {}
            for key in sorted(set(app) | set(steam)):
                print(f'{key}: {LABELS[ss.compare(app.get(key), steam.get(key), state.get(key))]}')
            return 0
        if not args.dry_run and game_running():
            raise ss.SyncError('a recompiled game is running: quit it first (it rewrites its saves)')
        copied = push(app, steam, target, sync_dir, args.force, args.dry_run)
        if copied:
            print(f'{copied} copied. Steam looks at this folder when a session of the game ends: '
                  'with Steam open and online, open the game and quit it.')
        elif not args.dry_run:
            print('nothing copied')
        return 0
    except (ss.SyncError, OSError, ValueError) as error:
        print(f'steam saves: {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
