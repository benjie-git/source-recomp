# Usage details

More detail than the [README](../README.md) needs.

**Playing**: [Game language](#game-language) · [Controllers](#controllers) ·
[LAN co-op](#lan-co-op-portal-2) ·
[Saves between Mac and iPhone](#saves-between-mac-and-iphone-portal-2) ·
[Saves and Steam Cloud](#saves-and-steam-cloud)<br>
**Building**: [Manual build](#manual-build) · [Run](#run) ·
[Diagnostics](#diagnostics) · [Releases](#releases)

## Game language

The game normally starts in the language set in Steam. To choose another one,
set `"language": "french"` in `config/local.json` and re-run
`python3 tools/make_app.py` (the app keeps a copy of that file).

`tools/language.py` makes the choice; the first match wins:

1. a `-language <name>` you pass yourself, for example
   `python3 tools/make_app.py -- -game portal2 -novid -language french`;
2. the environment variable `P2_LANGUAGE`, for example
   `P2_LANGUAGE=german "$HOME/Applications/Portal 2 Natif.app/Contents/MacOS/launcher"`;
3. `"language"` in `config/local.json`;
4. the language in the game's Steam properties, read from
   `appmanifest_<app id>.acf` (620 for Portal 2, 220 for Half-Life 2);
5. your macOS system language;
6. English.

Names are Steam's: `french`, `german`, `spanish`, `italian`, `russian`,
`schinese`, `brazilian`, `koreana`, and so on. A language missing from your
game folder (no `gameui_<name>.txt` in `portal2/resource/`, or `hl2/resource/`
for Half-Life 2) falls back to English.

> [!NOTE]
> Steam only downloads the voices of the language set in its properties. If
> your menus are translated but the voices are English, change the language in
> Steam (Properties > Language) and let it update the game.

- **iPhone**: the language is written into the app when it is built, with the
  same rules. Rebuild after changing it.
- `python3 tools/language.py --explain` prints the choice and its origin, for
  Portal 2.

## Controllers

**Mac**: turn Steam Input off for the game in Steam: *Properties → Controller →
Disable Steam Input*. Otherwise Steam takes the controller when the game starts
and replaces it with an emulated gamepad, which on macOS only reaches games
that Steam itself launches. The controller then shows as connected, but nothing
works.

Tested with an 8BitDo SN30 Pro over Bluetooth in Switch mode (seen as a
Nintendo Switch Pro Controller). To check yours, run with `P2_INPUT_LOG=1`: the
log prints the controller state every half second, accelerometer included. If
those values stay at zero, Steam still has the controller.

**iPhone**: nothing to set. The on-screen controls hide themselves when a
controller connects.

<details>
<summary>How the iPhone app gives the controller to player 1</summary>

The game keeps one controller slot per split-screen player, and player 1 reads
only the first. The on-screen controls use a virtual controller that holds that
slot, so a real controller that connected meanwhile would drive the menus but
not the game. The app therefore removes the virtual controller, then unplugs
and replugs the real one for the game, which puts it in the first slot
(`runtime/ios/touch_controls.m`).

</details>

## LAN co-op (Portal 2)

Two copies of the game on the same network can play co-op without a Steam
lobby.

> [!NOTE]
> The panel described here is newer than v0.5.2: build from `main` to get it.
> With v0.5.2, use the [developer console](#lan-co-op-from-the-console).

**Open the panel**

- Mac: press <kbd>F8</kbd> at any time. Tick **Show LAN Co-op button** in the
  panel to also get a button in the menus.
- iPhone or iPad: turn on **Enable LAN co-op** on the game's Settings page. The
  **LAN Co-op** button then appears in the game's menus. Allow local network
  access when iOS asks.

**Host**: in the **Host** tab, choose a level or a Workshop map, then **Host
selected**. The host shows a pairing code. **Stop hosting** ends the session
and restores the host's LAN settings.

**Join**: in the **Join** tab, pick the nearby host (or type its address),
enter its pairing code and choose **Download & Join**. The panel downloads the
map if needed, then connects by itself.

Both devices need Portal 2's Windows `client.dll`
([how to get it](../README.md#what-you-need)); the panel says so when it is
missing. For the iPhone, get it on the Mac, rebuild the app, then run
`tools/ios_device.sh data` again.

| Case | Status |
|---|---|
| Two copies on one Mac | Tested: the partner loads the map and stays connected |
| Mac hosts, iPhone/iPad joins | Tested, same result |
| Two Macs | Should work the same way; not tested |
| iPhone/iPad hosts built-in or saved Workshop maps, Mac joins | Supported by the panel; not tested |
| Steam invites and lobbies | Not tested; some Steam calls used by matchmaking are not bridged yet |
| Over the internet | Not tested; the host needs `sv_lan 0` and UDP port 27015 open |
| With a Windows or Linux PC | Not tested |

Only the connection and the map load were checked. A full co-op map played by
two people has not been tried yet.

### LAN co-op from the console

Enable the developer console in the game's keyboard options, then:

- host: `sv_lan 1`, then `map mp_coop_lobby_3`;
- partner: `connect <host LAN address>`, for example `connect 192.168.1.21`.

Use the LAN address even when both copies run on the same Mac: `127.0.0.1` does
not reach the other copy.

### Maps and downloads

- **Built-in maps** are listed from the installed VPK files. Both sides already
  have them, so nothing is transferred.
- **Workshop maps**: the Mac lists the maps you subscribed to on Steam, and can
  import a `.bsp` or a map folder. iOS has no Steam Workshop, so it lists the
  maps it downloaded over LAN before.
- The host serves missing files over HTTP only until the other device has them,
  then closes the server.
- Received files go to `lan_coop/received` in the app's user data, which the
  game only sees during a LAN session: a host cannot replace your game or
  single-player files. These maps appear under **Workshop maps**, where you can
  host them again. **Import** adds one to your normal library.
- `P2_LAN_UI=1` turns the button (Mac) or the panel (iOS) on when its setting
  was never touched; `P2_LAN_UI=0` keeps it off.

On iOS, touch controls are suppressed while the panel is open. See also
[ios.md](ios.md#lan-co-op-portal-2).

## Saves between Mac and iPhone (Portal 2)

Over the cable, with the iPhone unlocked and the game quit on both sides:

```sh
tools/ios_device.sh saves status             # both sides, dates, which is newer per file
tools/ios_device.sh saves pull --dry-run     # what pull would do, without copying
tools/ios_device.sh saves pull               # iPhone -> Mac
tools/ios_device.sh saves push               # Mac -> iPhone
```

A newer save is never silently overwritten. If a file is newer on the
destination, or changed on both sides, it is kept and named in the output;
`--force` copies it anyway. The old copy is backed up before any overwrite.

> [!NOTE]
> - Deletions are not synced: a save deleted on one side comes back from the
>   other on the next copy.
> - Saves made in this app, or pulled from the iPhone, do not reach Steam
>   Cloud.

Portal and Half-Life 2 are not supported yet. Their iPhone saves are in
`Documents/portal-userdata` and `Documents/hl2-userdata`.

<details>
<summary>What is copied, and how conflicts are decided</summary>

The logic is in `tools/save_sync.py`. It copies the save files (`*.sav`, and
`*.tga` screenshots if any) of `portal2/SAVE/<SteamID64>/`:

- **Mac**: `<user_dir>/portal2/SAVE/<your SteamID64>/`, the folder with the
  most recent change (`P2_SAVE_ID=<SteamID64>` picks another). Saves the game
  sees in the Steam game folder (`<game_root>/portal2/SAVE/<id>/`) count as Mac
  saves for `push`, unless deleted in the game.
- **iPhone**: `Documents/portal2-userdata/portal2/SAVE/76561197960265729/`, the
  ID of the offline Steam stub (`runtime/ios/steam_stub.c`). A file keeps its
  name and moves to the other side's folder.

Not copied:

- `cfg/config.cfg` and `update/cfg/video.txt`: bindings, mouse, controller,
  touch and video settings differ on each device;
- `*.hl1`, `*.hl2`, `*.hl3`: level state that the engine rebuilds from a
  `.sav`;
- `steam_autocloud.vdf`, Steam Cloud's account marker;
- `update/save/game_instructor_counts.txt`, hint counters;
- chapter progress in the menu: `sv_unlockedchapters` in `config.cfg` stays at
  1 on the Mac even with late saves, so it is not what unlocks chapters on PC.

After each copy, `~/Library/Application
Support/Portal 2 Natif/save-sync/<device>.json` records both sides' date and
size. A file changed on one side only since then is copied that way. With no
record yet, the newer date wins, and the same size within 2 s counts as the
same file.

Backups go to `save-sync/backups/<date>-pull|push/` (for `push`, pulled from
the iPhone first). A pulled save arrives as `<name>.p2part` and replaces the
save only once complete, with the iPhone's date (the game sorts saves by date).
`pull` refuses to run while `portal2-native` runs on the Mac (`--force`
overrides it). `./uninstall.sh` treats `save-sync/` like the rest of the app's
folder.

Deletions cannot be synced because `devicectl` cannot delete a file on the
device.

Steam Cloud is separate: see [below](#saves-and-steam-cloud). `saves pull`
never writes into the Steam game folder. The iPhone has no Steam client.

A version over iCloud, without the cable, needs the iCloud capability, which
free Apple developer accounts cannot sign.

</details>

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

`setup.sh` does all of this. By hand:

```sh
python3 tools/gameprep.py                 # prepare the Linux modules (seconds)
python3 tools/build_game.py --release     # to play: -O2 without memory checks (~10 min the first time)
python3 tools/build_game.py               # diagnostics: -O1, checked memory (~20 min the first time)
python3 tools/run_game.py --show --timeout 3600
python3 tools/make_app.py                 # optional: an app for the Dock / Finder (re-run after a rebuild)
```

Add `--game hl2`, `--game portal1` or `--game mel` to each command for the
other games (10 to 20 minutes for the first `--release` build). For the iPhone,
see [Building and running](ios.md#building-and-running).

Each game has its own build folder:

| Game | `--game` | Build folder | Binary | iPhone builds |
|---|---|---|---|---|
| Portal 2 | `portal2` | `build/game` | `build/portal2-native` | `build/ios` |
| Half-Life 2 | `hl2` | `build/hl2` | `build/hl2/hl2-native` | `build/hl2/ios` |
| Portal | `portal1` | `build/portal1` | `build/portal1/portal1-native` | `build/portal1/ios` |
| Portal Stories: Mel | `mel` | `build/mel` | `build/mel/mel-native` | none |

Without `--game` (`GAME=` for `make game`), tools use `P2_GAME`, else `"game"`
in `config/local.json`, else the only game set up, else Portal 2.

### config/local.json

One file for all games, ignored by git and written by `setup.sh`:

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

Keys shared by all games, at the top level:

| Key | Meaning |
|---|---|
| `language` | optional: the [game language](#game-language) |
| `d3d9metal_dylib` | optional: the [Metal renderer](d3d9-bridge.md#using-it)'s library on Mac |
| `d3d9metal_ios` | optional: the same [for the iPhone](ios.md#metal-renderer-default) |
| `host_prefix` | where SDL2, FreeType and Fontconfig are compiled from. `setup.sh` sets it to the prebuilt bundle when Homebrew lacks them, and removes it to use `/opt/homebrew`. `P2_HOST_PREFIX` overrides it |

Keys of one game, at the top level for Portal 2 and in `games.<game>` for the
others:

| Key | Meaning |
|---|---|
| `game_root` | the game folder |
| `linux_root` | the Linux binaries |
| `windows_root` | optional, Portal 2: the Windows depot 624. The build copies its `portal2/bin/client.dll` into the user data, never into `game_root`: the Linux engine checks that file's CRC when it joins a LAN or Steam server. A Windows Steam install already has it in `game_root`, which the build also accepts |
| `steam_appid`, `steam_api_dylib` | the Steam app and Valve's library for it |
| `user_dir` | saves and settings. Default: `~/Library/Application Support/<app name>/userdata` |
| `ios_bundle_id` | must be unique to your Apple account; also `P2_BUNDLE_ID` |
| `depot_id` | written for information only: nothing reads it |

`localconfig.game_config` merges the two levels. Older layouts still work: an
old Half-Life 2 config (`"game": "hl2"` with its keys at the top level) is
read, and `setup.sh` moves its keys into `games.hl2`; `tools/make_app.py`
copies the older saves folder `../work/portal2-userdata` to the default one
once (the original stays).

## Run

`run_game.py` is for tests and diagnostics; keep the Steam client open. By
default it runs for 60 s (`--timeout`) on Metal, in a hidden 1280×720 window,
with vsync and sound off, on a **copy** of your user data. `--show` shows the
window, with sound and your real user data.

It writes the output to `<build folder>/launch.log` and prints its end.

<details>
<summary>What run_game.py sets, and running the binary directly</summary>

- `SteamAppId` and `P2_STEAM_API_DYLIB`, from the game's `steam_appid` and
  `steam_api_dylib`, when they are not in the environment (the runtime itself
  only reads the top-level, Portal 2 keys);
- `P2_D3D9METAL`, from `d3d9metal_dylib`;
- `-windowed -w 1280 -h 720`, when you pass no game arguments;
- without `--show`, `P2_HIDDEN_WINDOWS=1` and the copy of the user data, in
  `<user_dir>/../portal2-userdata-diag` (`hl2-`, `portal1-` or
  `mel-userdata-diag` for the other games).

The binary, which `run_game.py` and the app launch, takes
`--images <prep dir> --game-dir <game> [--linux-root <depot>] [--user-dir <saves>] -- <game arguments>`
(`src/main.c`).

</details>

**The app** made by `make_app.py` holds a copy of the binary, its libraries,
Valve's `libsteam_api.dylib` and the Metal library in `Contents/Frameworks`,
and the prepared modules, `language.py`, a copy of the config and the
Fontconfig configuration in `Contents/Resources`. It passes no `-w`/`-h`:
resolution and mode come from the Video menu, saved in `update/cfg/video.txt`.

**Retina** is on by default (`P2_RETINA=0` turns it off): the screen is
reported in pixels, so the Video menu also offers large resolutions, up to
2560×1600. A resolution that fits on screen in points gives a normal window; a
larger one gives a Retina window half its size in points (2560×1440 gives a
1280×720-point window, rendered natively). On OpenGL,
`wantsBestResolutionOpenGLSurface` is toggled on the fly. Fullscreen in Retina
is not verified.

<kbd>F3</kbd> shows or hides the frame counter.

## Diagnostics

Environment variables read by the runtime on Mac. The iPhone's are in
[ios.md](ios.md#diagnostics), the Metal renderer's in
[d3d9-bridge.md](d3d9-bridge.md#using-it). Output goes to stderr, so to the
log. Host faults are translated into a guest address and a guest stack.

**Display and renderer**

| Variable | Effect |
|---|---|
| `P2_RENDERER=opengl` / `d3d9` (or `gl` / `metal`) | force OpenGL, or make a missing Metal library an explicit message |
| `P2_D3D9METAL=<dylib>` | the Metal library to load (the app uses its bundled copy) |
| `MTLD3D_CONFIG=render.scale=0.75` | Metal: render the scene at 75 % of the Video menu resolution and upscale it with MetalFX. Any value in (0, 1] works; `0.5` is faster and softer. Other mtld3d keys can follow after `;` |
| `P2_RETINA=0` | screen reported in points instead of pixels |
| `P2_FPS=1` | frame counter visible from the start (F3 toggles it) |
| `P2_HIDDEN_WINDOWS=1` | hidden window, vsync off (what `run_game.py` does without `--show`) |
| `P2_FAKE_FOCUS=1` | tells the game once that its window has focus, then hides focus losses from it (for benchmarks: a window opened behind another app would otherwise sleep 50 ms per frame) |

To set one for the app, start its launcher from Terminal:

```sh
MTLD3D_CONFIG=render.scale=0.75 "$HOME/Applications/Portal 2 Natif.app/Contents/MacOS/launcher"
```

**Performance**

| Variable | Effect |
|---|---|
| `P2_FRAME_LOG=1` | frame count and fps every 60 frames, on both renderers |
| `P2_FRAME_TIMES=<file>` | one line per present, on both renderers (start time, time inside the call, CPU time); read by `tools/bench_renderer.py` |
| `P2_GATE_TIMING=1` | time the main thread spends waiting for the guest gate (`runtime/scheduler.c`) |
| `P2_PROFILE=<file>` | built-in SIGPROF profiler (over-weights system calls on macOS) |
| `P2_IMPORT_COUNTS=1` | counts calls per import |
| `P2_GUEST_CPUS=<n>` | number of CPUs reported to the game (1 by default, up to 16; 2 or 4 measured slower) |

**Input, files and memory**

| Variable | Effect |
|---|---|
| `P2_INPUT_LOG=1` | timestamped mouse, keyboard, touch and controller events, grabs and warps as the game receives them; controller state (accelerometer included) every 0.5 s |
| `P2_SDL_TRACE=1` | every SDL video call made by the game, with arguments and result (`RT_SDL_TRACE` is the older name) |
| `P2_TRACE_WAIT=1` | `SDL_WaitEventTimeout` calls with their timeout and caller |
| `P2_TRACE_STAT=1` | every `stat`/`lstat` call and its result |
| `P2_TRACE_FILES=<text>` | file opens, deletions and renames whose path contains the text |
| `P2_TRACE_MMAP=1` | failed `mmap` and `malloc` calls with the arena and mapped sizes |
| `P2_UGC_HEAP_RESERVE_MB=<n>` | guest heap kept free by refusing new Workshop downloads (256 by default, 1024 at most, `0` disables the check); a refusal logs `steam: Workshop download … not started` |

**Generated code and crashes**

| Variable | Effect |
|---|---|
| `P2_SYS_ERROR_CRASH=1` | do not add `-nominidumps`: a fatal engine error (`Sys_Error`) crashes on guest address 0 as on Linux, with the guest backtrace, instead of exiting with status 100 |
| `P2_WATCH_CALL=0x<address>` | arguments of a guest call (needs `--traced-calls`, see [fast-path.md](fast-path.md)) |
| `P2_NATIVE_<NAME>=0` | restores the translated function behind a native replacement (`PATHMATCH`, ... in `tools/lift.py` `NATIVE_OVERRIDES`) |
| `P2_PE_TRACE=1` | Miles plugin functions called (`.asi`, MP3 voices) |

<details>
<summary>OpenGL only (these do nothing on Metal)</summary>

| Variable | Effect |
|---|---|
| `P2_GPU_TIMING=1` | GPU time per frame (`GL_TIME_ELAPSED` queries; slows the game) |
| `P2_GL_TIMING=1` | time spent in each GL entry point (including the unsynchronized `glBufferSubData` path) and in the buffer swap |
| `P2_BLIT_TRACE=<n>` | 300 `glBlitFramebuffer` copies starting from the n-th, with the draws made into the source surface since the previous copy |
| `P2_PASS_TRACE=<s>` | traces one frame's render passes after s seconds |
| `P2_FRAME_DUMP=/path/to/file.ppm` | back-buffer capture |
| `P2_GL_STREAM_UNSYNC=0` | disables unsynchronized `glBufferSubData` appends |

</details>

## Releases

Maintainer steps; users never need them.

1. **Host libraries**, when a version in `tools/build_host_deps.sh`, or
   `MTLD3D_REV` or `MTLD3D_FORK_REV` in `setup.sh`, changes:
   1. bump `BUNDLE_VERSION` and run `tools/build_host_deps.sh` (needs `cmake`,
      `ninja`, `pkg-config` and Rust 1.100+; meson goes in a venv);
   2. upload `p2-host-deps-<n>-macos-arm64.tar.xz` to a release tagged
      `host-deps-<n>`;
   3. set `HOST_DEPS_NAME`, `HOST_DEPS_URL` and `HOST_DEPS_SHA256` in
      `setup.sh`.

   The script checks that every library is relocatable (`@rpath`), targets
   macOS 13 (macOS 26 for upstream mtld3d's `libd3d9`; the fork's
   `libd3d9metal` stays beside it for older macOS) and holds no path of the
   build machine. Sources and checksums are Homebrew's.
2. **Signing**, once per Mac: a "Developer ID Application" certificate in the
   keychain (Xcode > Settings > Accounts > your team > Manage Certificates > + >
   Developer ID Application; the team's Account Holder creates it) and a
   notarytool profile, with an app-specific password from account.apple.com:

   ```sh
   xcrun notarytool store-credentials p2-notary --apple-id <Apple ID> --team-id <team ID>
   ```
3. **Installer**: tag the release, run `tools/build_installer.sh` (the app
   embeds `git archive HEAD`, so commit first) and upload
   `build/installer/Natif-Installer-<tag>.zip`.
   To look at a screen of the installer without building a game, start the
   app's `Contents/MacOS/installer` with `--demo building` (the other screens
   are listed in `installer/Demo.swift`).

With the certificate and the profile, the script signs with the hardened
runtime, notarizes, staples and checks the result with `spctl`; it prints which
of these it did. Without notarization or without the certificate, users have to
click Open Anyway once in System Settings > Privacy & Security.
`P2_SIGN_IDENTITY` picks another certificate (`-` forces ad hoc),
`P2_NOTARY_PROFILE` another profile.
