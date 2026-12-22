# Usage details

More detail than the [README](../README.md) needs.

## Game language

The game starts in the language chosen by `tools/language.py`, which adds
`-language <name>` to the launch. First match wins:

1. a `-language <name>` you pass yourself (for example
   `python3 tools/make_app.py -- -game portal2 -novid -language french`);
2. the environment variable `P2_LANGUAGE`
   (`P2_LANGUAGE=german "$HOME/Applications/Portal 2 Natif.app/Contents/MacOS/launcher"`);
3. `"language": "french"` in `config/local.json` (the app keeps a copy of
   this file: re-run `python3 tools/make_app.py` after changing it);
4. the language set in the game's Steam properties, read from
   `appmanifest_620.acf` (`appmanifest_220.acf` for Half-Life 2, `appmanifest_400.acf` for Portal) in the `steamapps/` folder that contains `common/`
   (then from Steam's own `steamapps/`);
5. your macOS system language;
6. English.

Names are Steam's: `french`, `german`, `spanish`, `italian`, `russian`,
`schinese`, `brazilian`, `koreana`, and so on (one `gameui_<name>.txt` per
language in `portal2/resource/`, `hl2/resource/` for Half-Life 2, `portal/resource/` for Portal). A language missing from your game folder
falls back to English. Steam only downloads the voices of the language set in
its properties: if you installed the game in English, menus and subtitles are
translated but the voices stay English. To get them, switch the language in
Steam (Properties > Language) and let it update the game first.

`python3 tools/language.py --explain` prints the choice and where it comes
from (for Portal 2; the other games follow the same rules with their own keys). On the iPhone, the language is written into the app at build time
(same rules, rebuild after changing `config/local.json`).

## Controllers

**Mac**: turn Steam Input off for the game in Steam (*Properties →
Controller → Disable Steam Input*). With Steam Input on, Steam takes the
controller as soon as the game starts and applies a gamepad-emulation
template to it. On macOS that emulation only reaches games that Steam itself
launches, so this app gets no input: the controller shows as connected, but
nothing works. Tested with an 8BitDo SN30 Pro over Bluetooth in Switch mode
(seen as a Nintendo Switch Pro Controller). With `P2_INPUT_LOG=1`, the log
(`~/Library/Logs/Portal2Natif.log`, `HalfLife2Natif.log` for Half-Life 2,
`PortalNatif.log` for Portal) prints the controller state every half
second, accelerometer included: if those values stay at zero, Steam still has
the controller.

**iPhone**: there is no Steam client, so nothing to set. When a controller
connects, the on-screen controls hide themselves and remove the virtual
controller they give the game. The game keeps one controller slot per
split-screen player and player 1 reads only the first; a controller that
connected while the virtual one held that slot would drive the menus but not
the game, so the app unplugs and replugs it for the game, which then puts it
in the first slot (`runtime/ios/touch_controls.m`).

## LAN co-op (Portal 2)

Two copies of the game on the same network can play co-op without a Steam lobby.
Both the Mac and iOS **LAN Co-op** panels have **Host** and **Join** tabs.
On the Mac the panel can always be opened or closed at any time (including
while playing) with **F8**. The floating **LAN Co-op** menu button is hidden by
default; open the panel with **F8** and tick **Show LAN Co-op button** to enable
it. On iPhone/iPad the panel is shown only when **LAN Co-op** is enabled in the
app's Settings page. On both platforms `P2_LAN_UI=1` (environment variable)
enables the UI by default as a launch/dev fallback: the floating Mac button,
or the iOS panel when the Settings switch was never set; `P2_LAN_UI=0` keeps
it off unless toggled in the UI/Settings.

The Host tab has **Built-in maps** and **Workshop maps** tabs. The built-in map
list is generated from the installed VPK files, so both sides already have the
game data and no files need to be transferred. Both sides can also host
Workshop maps; the Mac lists Steam-subscribed Workshop maps (and can import a
`.bsp` or map folder), while iOS lists Workshop maps that were previously
downloaded over LAN because it has no Steam Workshop access. Hosting built-in
levels needs no HTTP server; for Workshop maps the host serves missing files
only until the joining device has downloaded them, then closes the HTTP server.

Whenever a Mac or iOS client downloads a map from a LAN host, it saves the
map, assets and pack/title metadata in a dedicated `lan_coop/received` folder
inside its user data (not the normal user overlay, which single-player reads).
That folder is only exposed while a LAN map session is active, so files
received from a host cannot override game or single-player assets. Received
maps appear in that device's **Workshop maps** tab under LAN received and can
be hosted later to another device; use **Import** to add a map to the normal
local library if you want it in single-player.

- Choose a level or Workshop map and **Host selected**. The host shows a
  pairing code; the joining device must enter it before downloading or
  connecting. While hosting, the Join tab is disabled and the host is hidden
  from its own nearby-host list. **Stop hosting** ends the session and restores
  the host's LAN settings.
- On the other device open **LAN Co-op**, switch to **Join**, pick the nearby
  host (or type its address manually), enter the host's pairing code and choose
  **Download & Join** (built-in levels connect without a download). The panel
  shows download progress and can cancel; after transfer it connects
  automatically.
- Enable the developer console in the game's keyboard options to host or join
  manually instead: **Host** `sv_lan 1` then `map mp_coop_lobby_3`; **Partner**
  `connect <host LAN address>`, for example `connect 192.168.1.21`. Use the LAN
  address even when both copies run on the same Mac: `127.0.0.1` does not reach
  the other copy.

On Mac, enable **Show LAN Co-op button** in the panel (or use **F8**). On
iPhone/iPad, enable **LAN Co-op** in the app's Settings switch. The
**Join LAN Game** button then appears in the game menus. iOS asks once for
local network access: allow it. The panel can host built-in levels (and
Workshop maps already downloaded over LAN), or join a nearby Mac; touch
controls are suppressed while the panel is open. See [ios.md](ios.md#lan-co-op).

| Case | Status |
|---|---|
| Two copies on one Mac | Tested: the partner loads the map and stays connected |
| Mac hosts, iPhone/iPad joins | Tested, same result |
| Two Macs | Should work the same way; not tested |
| iPhone/iPad hosts built-in or saved Workshop maps, Mac joins | Supported by the LAN Co-op panel; not tested |
| Steam invites and lobbies | Not tested; some Steam calls used by matchmaking are not bridged yet |
| Over the internet | Not tested; the host needs `sv_lan 0` and UDP port 27015 open |
| With a Windows or Linux PC | Not tested |

Only the connection and the map load were checked. A full co-op map played
by two people has not been tried yet.

## Saves between Mac and iPhone (Portal 2)

Portal and Half-Life 2 are not supported yet (their iPhone saves are in
`Documents/portal-userdata` and `Documents/hl2-userdata`). Over the cable, with the iPhone unlocked and the game quit on both sides
(`tools/ios_device.sh`, logic in `tools/save_sync.py`):

```sh
tools/ios_device.sh saves status             # both sides, dates, which is newer per file
tools/ios_device.sh saves pull --dry-run     # what pull would do, without copying
tools/ios_device.sh saves pull               # iPhone -> Mac
tools/ios_device.sh saves push               # Mac -> iPhone
```

What is copied: the save files (`*.sav`, and `*.tga` screenshots if there are
any) of `portal2/SAVE/<SteamID64>/`, nothing else:

- Mac: `<user_dir>/portal2/SAVE/<your SteamID64>/` (the folder with the most
  recent change; `P2_SAVE_ID=<SteamID64>` picks another one). Saves the game
  sees in the Steam game folder (`<game_root>/portal2/SAVE/<id>/`, under the
  user data) count as Mac saves for `push`, unless deleted in the game.
- iPhone: `Documents/portal2-userdata/portal2/SAVE/76561197960265729/`, the ID
  of the offline Steam stub (`runtime/ios/steam_stub.c`). A file keeps its name
  and moves to the other side's folder.
- Not copied: `cfg/config.cfg` and `update/cfg/video.txt` (bindings, mouse,
  controller and touch settings, video modes: different on each device),
  `*.hl1`/`*.hl2`/`*.hl3` (level state that the engine rebuilds from a `.sav`),
  `steam_autocloud.vdf` (Steam Cloud's account marker),
  `update/save/game_instructor_counts.txt` (hint counters). Chapter progress
  in the menu: `sv_unlockedchapters` in `config.cfg` stays at 1 on the Mac even
  with late saves, so it is not what unlocks chapters on PC; not synced.

Never silently overwritten: after each copy, `~/Library/Application
Support/Portal 2 Natif/save-sync/<device>.json` records both sides' date and
size. A file changed on one side only since then is copied that way; with no
record yet, the newer date wins and the same size within 2 s counts as the
same file. A file newer on the destination, or changed on both sides, is kept
and named in the output; `--force` copies it anyway. Before any overwrite, the
old copy goes to `save-sync/backups/<date>-pull|push/` (for `push`, pulled from
the iPhone first). A pulled save arrives as `<name>.p2part` and replaces the
save only once complete, with the iPhone's date (the game sorts saves by date).
`pull` refuses to run while `portal2-native` runs on the Mac (`--force`
overrides it). `./uninstall.sh`
treats `save-sync/` like the rest of the app's folder (Trash, after asking).

Deletions are not synced: devicectl cannot delete a file on the device, so a
save deleted on one side comes back from the other on the next copy.

Steam Cloud is separate: see [below](#saves-and-steam-cloud). `saves pull`
never writes into the Steam game folder. The iPhone has no Steam client.

A version over iCloud, without the cable, needs the iCloud capability, which
free Apple developer accounts cannot sign: it would need a paid account.

## Saves and Steam Cloud

Steam syncs these games' saves by itself: when a session of the game ends, the
Steam client scans fixed save folders of the game folder it installed
(`portal2/SAVE/<SteamID64>/`; `hl2/save/`, `episodic/save/`, `ep2/save/` and
`lostcoast/save/` for Half-Life 2). The apps never write there while playing:
they read that folder under their own user data and write their saves to
`user_dir`. So progress from Steam shows up in the app, but saves made in the
app stay on this Mac until you copy them:

```sh
python3 tools/steam_saves.py status            # both sides, which is newer per file
python3 tools/steam_saves.py push --dry-run    # what push would do, without copying
python3 tools/steam_saves.py push              # app -> Steam game folder
```

Add `--game hl2`, `portal1` or `mel` before the command for another game.
Quit the game first. `push` only copies files into Steam's folder; the upload is
Steam's: with Steam open and online, open the game and quit it, then check the
Cloud status in the Steam library. Checked on 22 December 2026 with Portal 2:
Steam uploaded four new saves and four replaced autosaves at the end of the
next session.

- Copied: `*.sav`, `*.sav.kv` and `*.tga`. Nothing is deleted on either side.
- A save that is newer in the Steam folder, or changed on both sides since the
  last push, is kept and named in the output; `--force` replaces it. Names such
  as `autosave.sav` are reused, so run `--dry-run` first: the newer date wins.
- Whatever is replaced is first copied to `save-sync/backups/<date>-steam-push/`
  in the app's folder (`~/Library/Application Support/<game> Natif/`).
- The app's own copy hides a file of the same name in the Steam folder: an
  `autosave.sav` that comes back newer from another computer shows as
  `Steam folder newer` in `status`, and the app keeps loading its own.

## Manual build

`config/local.json` (ignored by git; `setup.sh` writes it):

```json
{
  "game_root": "/path/to/Portal 2",
  "linux_root": "/path/to/depot_661",
  "windows_root": "/path/to/depot_624",
  "steam_appid": 620,
  "steam_api_dylib": "/path/to/steam_api.bundle/Contents/MacOS/libsteam_api.dylib",
  "user_dir": "/path/to/saves",
  "language": "french",
  "d3d9metal_dylib": "/path/to/libd3d9.dylib",
  "d3d9metal_ios": {"device": "/path/to/libd3d9metal.a"},
  "ios_bundle_id": "com.yourname.portal2",
  "host_prefix": "/path/to/deps/p2-host-deps-2-macos-arm64",
  "depot_id": 661,
  "games": {
    "hl2": {
      "game_root": "/path/to/Half-Life 2",
      "linux_root": "/path/to/depot_224",
      "steam_appid": 220,
      "steam_api_dylib": "/path/to/steamworks-2024.8.0/libsteam_api.dylib"
    },
    "portal1": {
      "game_root": "/path/to/Portal",
      "linux_root": "/path/to/depot_404",
      "steam_appid": 400,
      "steam_api_dylib": "/path/to/steamworks-2024.8.0/libsteam_api.dylib"
    }
  }
}
```

- One file for all games. The top-level keys are shared (`language`,
  `d3d9metal_dylib`, `d3d9metal_ios`, `host_prefix`) or Portal 2's own
  (`game_root`, `linux_root`, `windows_root`, `steam_appid`, `depot_id`,
  `steam_api_dylib`, `user_dir`, `ios_bundle_id`), as in older single-game
  configs; each other game's own keys go in `games.hl2` or
  `games.portal1` (`localconfig.game_config` merges them). An older Half-Life 2 checkout's
  config (`"game": "hl2"` with its keys at the top level) is still read, and
  `setup.sh` moves those keys into `games.hl2`.
- Which game a tool works on: `--game portal2|hl2|portal1` (`GAME=` for
  `make game`), else `P2_GAME`, else `"game"` in this file, else the only
  game set up, else Portal 2. Portal 2 builds in `build/game` (binary
  `build/portal2-native`, iPhone builds in `build/ios`), Half-Life 2 in
  `build/hl2` (binary `build/hl2/hl2-native`, iPhone builds in
  `build/hl2/ios`), Portal in `build/portal1` (binary
  `build/portal1/portal1-native`, iPhone builds in `build/portal1/ios`).

- `language`, `d3d9metal_dylib` and `d3d9metal_ios` are optional:
  [game language](#game-language), [Metal renderer](d3d9-bridge.md#using-it),
  [Metal on iPhone](ios.md#metal-renderer-default).
- `ios_bundle_id` must be unique to your Apple account (free accounts cannot
  share identifiers); it can also be given with `P2_BUNDLE_ID`.
- Without `user_dir`, the game keeps saves in
  `~/Library/Application Support/Portal 2 Natif/userdata` (`Half-Life 2 Natif`
  for Half-Life 2; `tools/localconfig.py`,
  the same default for `run_game.py`, `make_app.py` and `bench_renderer.py`);
  `tools/make_app.py` copies the older default `../work/portal2-userdata`
  there once if it exists (the original stays).
- `host_prefix` is where SDL2, FreeType and Fontconfig are compiled from
  (`tools/localconfig.py`; `P2_HOST_PREFIX` overrides it, the Makefile reads
  it too): `setup.sh` sets it to the prebuilt bundle when Homebrew lacks
  them, and removes it to build against `/opt/homebrew`.
- `windows_root` is Portal 2's optional Windows-binaries depot (Steam depot
  624, `download_depot 620 624`). The build tools copy its real
  `portal2/bin/client.dll` into the user data (`<user_dir>/portal2/bin/client.dll`,
  never `game_root`, which may be a shared Steam install): the Linux engine
  checks that file's CRC at signon for LAN co-op and Steam servers.
  Single-player works without
  it; `setup.sh`, the installer and the build tools only warn, and the LAN
  panel explains how to add it. A Windows Steam install already has it in
  `game_root`, which the build also accepts as a source.
- `depot_id` is written by `setup.sh` for information only: nothing in the
  repository reads it.

macOS:

```sh
python3 tools/gameprep.py                 # prepare the Linux modules (seconds)
python3 tools/build_game.py --release     # to play: -O2 without memory checks (~10 min the first time)
python3 tools/build_game.py               # diagnostics: -O1, checked memory (~20 min the first time)
python3 tools/run_game.py --show --timeout 3600
python3 tools/make_app.py                 # optional: an app for the Dock / Finder (re-run after a rebuild)
```

The same with `--game hl2` or `--game portal1` on each command for the other
games (10 to 20 minutes for the first `--release` build).

iPhone: see [Building and running](ios.md#building-and-running) in ios.md.

## Run

With the Steam client open, `run_game.py` sets `SteamAppId` and `P2_STEAM_API_DYLIB` from the game's
`steam_appid` and `steam_api_dylib` when they are not in the environment
(the runtime itself only reads the top-level, Portal 2 keys). Without
`--show`, the window is hidden (`P2_HIDDEN_WINDOWS=1`), vsync is disabled and
the game runs on a copy of the user data
(`<user_dir>/../portal2-userdata-diag`, `hl2-userdata-diag` and
`portal-userdata-diag` for the other games)
with the sound muted. It also sets `P2_D3D9METAL` from `d3d9metal_dylib` (so
it runs on Metal), passes `-windowed -w 1280 -h 720` by default, writes the
output to `<build dir>/launch.log` and prints its end. The default
`--timeout` is 60 s, after which the game is stopped.

The binary itself (`build/portal2-native`; `build/hl2/hl2-native` and
`build/portal1/portal1-native` for the other games; what `run_game.py` and
the app launch) takes `--images <prep dir> --game-dir <game> [--linux-root <depot>]
[--user-dir <saves>] -- <game arguments>` (`src/main.c`).

The app (`python3 tools/make_app.py`, see the README) holds a copy of the
binary, its host dylibs, Valve's `libsteam_api.dylib` and the Metal library
(`libd3d9.dylib`, or the fork's `libd3d9metal.dylib`) in `Contents/Frameworks`, and the prep files, `language.py`, a copy of the
config and the Fontconfig configuration in `Contents/Resources`. It passes no
`-w/-h`: resolution and mode come from the Video menu, saved in
`update/cfg/video.txt`.

Retina (on by default, `P2_RETINA=0` restores the old behavior): the screen
is reported in pixels (e.g. 3024×1964 on a 14-inch MacBook Pro), so the Video menu also offers the large
resolutions from the game's table (up to 2560×1600). A resolution that fits
on screen in points gives a normal window (×1 rendering); a larger one gives a
Retina window half its size in points (2560×1440 → 1280×720-point window,
native rendering). Same rule on Metal; on OpenGL
`wantsBestResolutionOpenGLSurface` is toggled on the fly.
Fullscreen not verified in Retina.
F3 shows/hides a host frame counter (`P2_FPS=1`: visible from the start).

## Diagnostics

Environment variables read by the runtime on Mac (the iPhone list is in
[ios.md](ios.md#diagnostics), the Metal renderer's in
[d3d9-bridge.md](d3d9-bridge.md#using-it)). Output goes to stderr, so to the log.
Rows marked *OpenGL* do nothing on Metal.

| Variable | Effect |
|---|---|
| `P2_FRAME_LOG=1` | frame count and fps every 60 frames, on OpenGL and on the Direct3D 9 (Metal) renderer |
| `P2_FRAME_TIMES=<file>` | one line per present on both renderers (start time, time inside the call, CPU time); read by `tools/bench_renderer.py` |
| `P2_GPU_TIMING=1` | *OpenGL*: GPU time per frame (`GL_TIME_ELAPSED` queries; slows the game) |
| `P2_GL_TIMING=1` | *OpenGL*: time spent in each GL entry point (including the unsynchronized `glBufferSubData` path) and in the buffer swap |
| `P2_GATE_TIMING=1` | time the main thread spends waiting for the guest gate (`runtime/scheduler.c`) |
| `P2_BLIT_TRACE=<n>` | *OpenGL*: 300 `glBlitFramebuffer` copies starting from the n-th, with the draws made into the source surface since the previous copy |
| `P2_PASS_TRACE=<s>` | *OpenGL*: traces one frame's render passes after s seconds |
| `P2_FRAME_DUMP=/path/to/file.ppm` | *OpenGL*: back-buffer capture |
| `P2_FPS=1` | host frame counter visible from the start (F3 toggles it) |
| `P2_HIDDEN_WINDOWS=1` | hidden window, vsync off (what `run_game.py` does without `--show`) |
| `P2_FAKE_FOCUS=1` | tells the game once that its window has focus, then hides focus losses from it (benchmarks: a window opened behind another app would otherwise sleep 50 ms per frame) |
| `P2_SYS_ERROR_CRASH=1` | do not add `-nominidumps`: a fatal engine error (`Sys_Error`) crashes on guest address 0 as on Linux, with the guest backtrace, instead of exiting with status 100 |
| `P2_RETINA=0` | screen reported in points instead of pixels |
| `P2_RENDERER=opengl` / `d3d9` (or `gl` / `metal`) | force OpenGL, or make a missing Metal library an explicit message |
| `P2_D3D9METAL=<dylib>` | the Metal library to load (the app uses its bundled copy) |
| `MTLD3D_CONFIG=render.scale=0.75` | Metal renderer: render the scene at 75 % of the back buffer (the Video menu resolution) and upscale it with MetalFX; `0.5` is faster and softer, any value in (0, 1] works, and other mtld3d keys can follow after `;`. From the app: `MTLD3D_CONFIG=render.scale=0.75 "$HOME/Applications/Portal 2 Natif.app/Contents/MacOS/launcher"` |
| `P2_INPUT_LOG=1` | timestamped mouse, keyboard, touch, controller and joystick events, grabs and warps as the game receives them; controller state (accelerometer included) every 0.5 s |
| `P2_SDL_TRACE=1` | every SDL video call made by the game, with arguments and result (`RT_SDL_TRACE` is the older name) |
| `P2_TRACE_WAIT=1` | `SDL_WaitEventTimeout` calls with their timeout and caller |
| `P2_TRACE_STAT=1` | every `stat`/`lstat` call and its result |
| `P2_TRACE_FILES=<text>` | file opens, deletions and renames whose path contains the text |
| `P2_TRACE_MMAP=1` | failed `mmap` and `malloc` calls with the arena and mapped sizes |
| `P2_WATCH_CALL=0x<address>` | arguments of a guest call (needs `--traced-calls`, see [fast-path.md](fast-path.md)) |
| `P2_GUEST_CPUS=<n>` | number of CPUs reported to the game (1 by default, up to 16; 2 or 4 measured slower) |
| `P2_NATIVE_<NAME>=0` | restores the translated function behind a native replacement (`PATHMATCH`, ... in `tools/lift.py` `NATIVE_OVERRIDES`) |
| `P2_IMPORT_COUNTS=1` | counts calls per import |
| `P2_PROFILE=<file>` | built-in SIGPROF profiler (over-weights system calls on macOS) |
| `P2_PE_TRACE=1` | Miles plugin functions called (`.asi`, MP3 voices) |
| `P2_GL_STREAM_UNSYNC=0` | *OpenGL*: disables unsynchronized `glBufferSubData` appends |

Host faults are translated into a guest address plus a guest stack.

## Releases

Maintainer steps; users never need them.

1. **Host libraries**, when a version in `tools/build_host_deps.sh` or
   `MTLD3D_REV` or `MTLD3D_FORK_REV` in `setup.sh` changes: bump `BUNDLE_VERSION`, run
   `tools/build_host_deps.sh` (needs `cmake`, `ninja`, `pkg-config`, Rust 1.100+;
   meson goes in a venv), upload `p2-host-deps-<n>-macos-arm64.tar.xz` to a
   release tagged `host-deps-<n>`, then set `HOST_DEPS_NAME`,
   `HOST_DEPS_URL` and `HOST_DEPS_SHA256` in `setup.sh`. The script checks
   that every library is relocatable (`@rpath`), targets macOS 13 (upstream
   mtld3d's `libd3d9`: macOS 26, upstream's own target; the fork's
   `libd3d9metal` stays beside it for older macOS) and holds no path of
   the build machine. Sources and checksums are Homebrew's.
2. **Signing, once per Mac**: a "Developer ID Application" certificate in
   the keychain (Xcode > Settings > Accounts > your team > Manage
   Certificates > + > Developer ID Application; the team's Account Holder
   creates it) and a notarytool profile with an app-specific password from
   account.apple.com:
   `xcrun notarytool store-credentials p2-notary --apple-id <Apple ID> --team-id <team ID>`.
3. **Installer**: tag the release, run `tools/build_installer.sh` (the app
   embeds `git archive HEAD`, so commit first) and upload
   `build/installer/Natif-Installer-<tag>.zip` (the name is
   `INSTALLER_NAME` in the script). With the certificate and
   the profile, the script signs with the hardened runtime, notarizes, staples
   and checks the result with `spctl`; it prints which of these it did.
   Signed without notarization (no profile, or Apple has not answered yet),
   or ad hoc signed without the certificate, users go through System Settings
   > Privacy & Security > Open Anyway once. `P2_SIGN_IDENTITY` picks another
   certificate (`-` forces ad hoc), `P2_NOTARY_PROFILE` another profile.
