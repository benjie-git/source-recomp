# Portal 2, Half-Life 2, Portal and Portal Stories: Mel, statically recompiled for Apple silicon

[![Portal 2 running natively on iPhone (video)](https://img.youtube.com/vi/YWX2BeMnlQI/maxresdefault.jpg)](https://youtu.be/YWX2BeMnlQI)

*Video: Portal 2 running natively on an iPhone 15 Pro Max.*

<p>
  <img src="docs/images/iphone-menu.jpg" alt="Portal 2 main menu on iPhone, 60 fps" width="49%">
  <img src="docs/images/iphone-ingame.jpg" alt="Portal 2 in game on iPhone with touch controls" width="49%">
</p>

This project turns your own copy of a game into a native Mac or iPhone app. It
translates the x86 code of the game's Linux version into C, then compiles that
C for Apple silicon. No emulator, no Wine, no Rosetta.

> [!IMPORTANT]
> **You must own the games on Steam.** This repository has no game files, no
> Valve code and no Steam emulator: your Mac builds everything from your own
> copy. The result contains Valve's game, so keep the apps and the generated
> code for yourself.

**Contents**: [Status](#status) · [Quick start](#quick-start-mac) ·
[What you need](#what-you-need) · [Install on Mac](#install-on-mac) ·
[Install on iPhone](#install-on-iphone) · [Play](#play) ·
[Troubleshooting](#troubleshooting) · [How it works](#how-it-works) ·
[Roadmap and limits](#roadmap-and-limits) · [Documentation](#documentation) ·
[Contributing](#contributing)

## Status

Latest release:
[v0.5.2](https://github.com/kanapitsas/source-recomp/releases/tag/v0.5.2)
(17 December 2026).

| Game | Mac | iPhone | Details |
|---|---|---|---|
| **Portal 2** | **Playable** | **Playable**, steady 60 fps on an iPhone 15 Pro Max | below |
| **Half-Life 2** | **Playable**, played for hours by us and by several players | Experimental: 60 fps in a short test | [hl2.md](docs/hl2.md) |
| **Episode One, Episode Two, Lost Coast** | Experimental: first maps load, not played through | Experimental: data is copied, not played | [hl2.md](docs/hl2.md#known-limits) |
| **Portal** | Experimental: first chamber played, six more load and run | Experimental: a user played up to chamber 16 at 60 fps on an iPhone 18 Pro | [portal1.md](docs/portal1.md) |
| **Portal Stories: Mel** | Experimental: chambers of chapters 1–4 played, no full playthrough | Not supported yet | [mel.md](docs/mel.md) |

What works in Portal 2:

- **Single player** on Mac and iPhone, with controllers on both.
- **LAN co-op**: a Mac hosts, and an iPhone or a second copy on the same Mac
  joins. The connection and the map load are checked; nobody has played a full
  co-op course yet ([details](docs/usage.md#lan-co-op-portal-2)).
- **Puzzle Maker** on Mac: Build and Play works, as an
  [option of the install](docs/puzzlemaker.md). A contributor reports that
  publishing to the Workshop works; we have not tested it.
- **Native server plugins** on Mac ([details](docs/native-plugins.md)).

There are no Steam invites and no online play in any game, and Half-Life 2:
Deathmatch is not supported. Frame rates are in
[STATUS.md](STATUS.md#measurements).

## Quick start (Mac)

You need an Apple silicon Mac on **macOS 13 or newer**, and the game installed
in Steam with the account that owns it.

1. Download `Natif-Installer-<version>.zip` from the
   [latest release](https://github.com/kanapitsas/source-recomp/releases/latest),
   unzip it and open **Natif Installer**. It offers to install the Xcode
   command line tools if they are missing.
2. Tick your games in the installer and continue to its **Game Files** step.
   Click **Open Steam Console**, paste the command for each game (the
   installer shows them with a Copy button), and wait for "Depot download
   complete":

   | Game | Command | Size |
   |---|---|---|
   | Portal 2 | `download_depot 620 661 6767451192724244061` | about 90 MB |
   | Half-Life 2 | `download_depot 220 224` | about 320 MB |
   | Portal | `download_depot 400 404` | about 150 MB |
   | Portal Stories: Mel | `download_depot 317400 317404` | about 90 MB |

3. Continue to the **Build** step, click **Build**, and open the game when it
   is done. The first build takes 10 to 20 minutes per game. The apps go to
   `~/Applications`.

> [!TIP]
> If macOS refuses to open the installer, go to System Settings > Privacy &
> Security and click **Open Anyway**.

To use Terminal instead, see [Install on Mac](#install-on-mac). For the
iPhone, see [Install on iPhone](#install-on-iphone).

## What you need

**For any game**

- An Apple silicon Mac on macOS 13 or newer.
- The Xcode command line tools: `xcode-select --install`. They include
  Python 3.9.
- The game data and the Linux binaries, both from Steam (table below).

**Game data and Linux binaries**

The simplest way to get the game data is to install the game with Steam (for
Portal 2, the Windows version works too). You can also download it from the
Steam console, which opens with `open steam://open/console`. The Linux binaries
always come from the console.

| Game | Game data (if not installed with Steam) | Linux binaries |
|---|---|---|
| Portal 2 | `download_depot 620 621` (12.6 GB) | `download_depot 620 661 6767451192724244061` |
| Half-Life 2 | `download_depot 220 221` (without Episode One and Two) | `download_depot 220 224` |
| Portal | `download_depot 400 401` (without your Steam Cloud saves) | `download_depot 400 404` |
| Portal Stories: Mel | `download_depot 317400 317401` (8.6 GB, also needs Portal 2's data) | `download_depot 317400 317404` |

The long number for Portal 2 picks the release this project supports: Valve's
update of 7 December 2026, build 27196539.

**Optional**

- **Portal 2's Windows `client.dll`**, for LAN co-op and for joining
  Steam-hosted servers: `download_depot 620 624` (a few MB). You don't need it
  for single player, or if your game folder already has
  `portal2/bin/client.dll`. The build copies it into the app's user data, never
  into the game folder.
- **Rust** from [rustup](https://rustup.rs), to build the
  [Metal renderer](#renderer-metal-or-opengl) from source: 1.100 or newer on
  macOS 26, else 1.99. On Mac, a prebuilt renderer is used without it. On
  iPhone, Metal needs it.

**For the iPhone**

- Xcode with your Apple ID (a free account works).
- `brew install xcodegen cmake ninja`
- An iPhone on iOS 17 or newer, connected by cable, with Developer Mode on and
  about 12 GB free. We test on an iPhone 15 Pro Max; users have run it on other
  models, including the [iPhone Duo](docs/ios.md#sdk-uiscene-and-the-iphone-duo).

## Install on Mac

The Natif Installer app of the [quick start](#quick-start-mac) runs `setup.sh`
for you. To run it yourself:

```sh
git clone https://github.com/kanapitsas/source-recomp.git
cd source-recomp
./setup.sh
```

It finds the games and Linux binaries where Steam puts them, builds every game
that is complete, and creates its app in `~/Applications`: `Portal 2 Natif.app`,
`Half-Life 2 Natif.app`, `Portal Natif.app`, `Portal Stories Mel Natif.app`
("Natif" is French for native).

| Command | Effect |
|---|---|
| `./setup.sh --detect` | lists the games it would build, changes nothing |
| `./setup.sh --game hl2` | builds one game: `portal2`, `hl2`, `portal1` or `mel` (`all` requires all four) |
| `./setup.sh --puzzle-maker` | adds Portal 2's map compilers, for the [Puzzle Maker](docs/puzzlemaker.md) |
| `./setup.sh "/path/to/Portal 2" "/path/to/depot_661"` | uses folders that are not in the usual place |

You can run it again at any time: it skips what is done, and adding a game does
not rebuild the others. Each app holds its own executable and libraries, but
reads the game files where Steam put them, so keep the game installed.

<details>
<summary>What it downloads, where files go, and environment variables</summary>

`setup.sh` downloads Valve's `libsteam_api.dylib` (inside the Steamworks.NET
package) and, when needed, prebuilt SDL2, FreeType, Fontconfig and Metal
renderer libraries (about 4 MB, from this project's releases). Both are checked
by SHA-256. If you have run `brew install sdl2 freetype fontconfig`, Homebrew's
libraries are used instead.

| Path | Content |
|---|---|
| `deps/` | downloads and iOS libraries |
| `build/` | generated code and binaries |
| `~/Library/Application Support/<app name>/userdata` | saves and settings |
| `~/Library/Application Support/Portal 2 Natif Build` | the installer's copy of the code and its builds, about 5 GB per game |
| `~/Library/Logs/NatifInstaller.log` | the installer's log |

| Variable | Effect |
|---|---|
| `P2_APP_DIR` | puts the apps elsewhere than `~/Applications` |
| `P2_DEPS` | replaces `deps/` |
| `P2_HOST_DEPS=homebrew` or `bundle` | forces where SDL2, FreeType and Fontconfig come from |
| `P2_NO_METAL=1` | skips the Metal renderer: the game uses OpenGL |

After a manual rebuild or a change to `config/local.json`, update the app with
`python3 tools/make_app.py` (`--game hl2|portal1|mel` for another game, `--dest`
for another folder).

</details>

## Install on iPhone

Portal 2, Half-Life 2 and Portal only; the last two are experimental there.

1. Create an Apple Development certificate: Xcode > Settings > Accounts >
   Manage Certificates > + > Apple Development.
2. Connect and unlock the iPhone, then run:

   ```sh
   ./setup.sh --ios              # every game found; add --game hl2 for one
   ```

   It builds, signs and installs each app, then copies the game data once:
   about 11.5 GB for Portal 2, 10 GB for Half-Life 2, 4 GB for Portal.
3. On the phone, trust your account in Settings > General > VPN & Device
   Management.

> [!NOTE]
> With a free Apple account, apps stop launching after 7 days: run
> `./setup.sh --ios` again to renew them. A free account also allows only 3
> sideloaded apps.

After deleting and reinstalling the app, copy the data again with
`tools/ios_device.sh data`. `P2_TEAM_ID` sets the Apple team when it cannot be
read from the certificate, and `P2_DEVICE` picks the iPhone when several are
connected. More in [docs/ios.md](docs/ios.md).

## Play

**On Mac**, open Steam with the account that owns the game, then open the app
(it starts Steam if needed). The game follows
[your language](docs/usage.md#game-language).

**On iPhone**, move with the left stick and look with the right half of the
screen. In Portal 2 and Portal, fire portals by **tapping the back of the
phone** near its left or right edge. Everything can be adjusted in the
Settings app, on the game's page. Half-Life 2 has
[its own layout](docs/ios.md#half-life-2). There is no Steam on the iPhone, so
no achievements, invites or cloud saves.

**Controllers** work on Mac and iPhone (tested with an 8BitDo SN30 Pro). On
Mac, first turn Steam Input off for the game in Steam: Properties >
Controller. Otherwise Steam keeps the controller to itself
([why](docs/usage.md#controllers)).

**LAN co-op** (Portal 2) is explained in
[docs/usage.md](docs/usage.md#lan-co-op-portal-2). The LAN Co-op panel, opened
with <kbd>F8</kbd> on Mac, is newer than v0.5.2: build from `main` to get it.

**Saves** of Portal 2 can be
[copied between the Mac and the iPhone](docs/usage.md#saves-between-mac-and-iphone-portal-2).

## Renderer: Metal or OpenGL

The game uses **Metal** when its Metal library is available, and **OpenGL**
otherwise. Metal is much faster: a large Portal 2 room runs at 251 fps against
80 on an M3 Pro (macOS 26, 2560×1440, MSAA 4×), and an iPhone gains 20–25 %. It
also fixes OpenGL's too-dark image on iPhone. The end of `setup.sh` says which
one the Mac app uses.

- To force OpenGL on Mac, set `P2_RENDERER=opengl`. On iPhone, use the game's
  page in Settings > Renderer.
- <kbd>F3</kbd> shows the renderer and the frame rate on Mac. On iPhone, the
  counter in the top-left corner does.

Which library is used on which system, and how it is built:
[docs/d3d9-bridge.md](docs/d3d9-bridge.md).

## Troubleshooting

Logs are the first place to look:

| Game | Mac log |
|---|---|
| Portal 2 | `~/Library/Logs/Portal2Natif.log` |
| Half-Life 2 | `~/Library/Logs/HalfLife2Natif.log` |
| Portal | `~/Library/Logs/PortalNatif.log` |
| Portal Stories: Mel | `~/Library/Logs/PortalStoriesMelNatif.log` |

On iPhone, turn on Log in the game's Settings page; the log is
`Documents/game.log` in the app's files. Diagnostics variables are listed in
[usage.md](docs/usage.md#diagnostics) (Mac) and
[ios.md](docs/ios.md#diagnostics) (iPhone).

<details>
<summary><b>The game crashes and the log ends with <code>target not recompiled</code></b></summary>

The recompiler missed a function that is only reached indirectly. Please
[open an issue](https://github.com/kanapitsas/source-recomp/issues) with the
end of the log and where it happened.

</details>

<details>
<summary><b>"Steam is not running"</b></summary>

The game exits (status 100) without a logged-in Steam client, and the log shows
`steam: the Steam client is not running`. Open Steam first.

</details>

<details>
<summary><b>"Portal 2 game data is incomplete"</b></summary>

The game needs `portal2_dlc2/scripts/editoritems.txt`, even for the campaign.
The installer and the app both check that the file is there and not empty.

1. In Steam, right-click Portal 2 > Properties > Installed Files > Verify
   integrity of game files.
2. If that is not enough, download the complete data with
   `download_depot 620 621` and select `depot_621` in the installer.

You don't need to rebuild: the data is read at launch. An empty file in your
user data can also hide the original; the launch error names the file it read.
The check finds missing or empty files, not every damaged or modded one.

</details>

<details>
<summary><b>The build says a Portal 2 file has changed</b></summary>

The Linux binaries are not from the supported release. Use the exact command
with the manifest number, `download_depot 620 661 6767451192724244061`. If the
message stays, quit Steam, move the `depot_661` folder and the
`state_620_661.patch` file next to it somewhere else, and download again.

</details>

<details>
<summary><b>"Failed to create D3D9!"</b></summary>

`-vulkan` was passed, but the Metal library (`libd3d9` or `libd3d9metal`) is
missing or did not start. Remove `-vulkan` or set `P2_RENDERER=opengl`.

</details>

<details>
<summary><b>No music or voices</b></summary>

The audio plugins `mssmp3.asi`, `mssvoice.asi` or `binkawin.asi` are missing
from `bin/linux32/`; `setup.sh` warns about it. For Portal 2 they come with the
Linux game data (`download_depot 620 621`), and a Windows copy may lack them.
For Half-Life 2 and Portal they come with the Linux binaries.

</details>

<details>
<summary><b>"OUT OF MEMORY" on the first launch, with many Workshop chambers</b></summary>

At startup, Portal 2 downloads every chamber you subscribed to and keeps them
in memory (#72). The recompiled game has about 1.5 GB for that and everything
else. New downloads are refused once less than 256 MB is left
(`steam: Workshop download … not started` in the log), and the next launch
fetches the rest. If it still runs out, restart the game (chambers already on
disk are skipped), raise `P2_UGC_HEAP_RESERVE_MB`, or unsubscribe from chambers
you no longer play.

</details>

<details>
<summary><b>The iPhone app stops launching after a week</b></summary>

Free Apple accounts give 7-day profiles. Run `./setup.sh --ios` again.

</details>

## Uninstall

```sh
./uninstall.sh
```

For each game, it asks before moving the app and its log to the Trash, then
asks separately about the saves, and last about the installer's build folder.
It never touches the Steam game files or the Linux binaries.

## How it works

1. **Prepare**: `tools/elfprep.py` and `tools/gameprep.py` lay out the Linux
   modules (`engine.so`, `client.so`, ...) at fixed addresses and record their
   imports, exports and entry points.
2. **Translate**: `tools/lift.py` turns every x86 function into a C function,
   and `clang` compiles the result with the runtime into one ARM64 executable.
   Indirect call targets that this static pass misses ("roots") are collected
   at run time into `config/*-roots.json`.
3. **Run**: the runtime (`runtime/`) implements what the game imports: libc,
   threads, SDL2, OpenGL, Direct3D 9 and Steam. Guest threads are real threads,
   serialized by one lock ([fast-path.md](docs/fast-path.md)).
4. **Steam**: calls are forwarded to Valve's own arm64 `libsteam_api.dylib` and
   the real Steam client ([steam.md](docs/steam.md)).
5. **Render**: by default, the game's Direct3D 9 calls go to
   [mtld3d](https://github.com/athei/mtld3d), a native Direct3D 9 on Metal
   ([d3d9-bridge.md](docs/d3d9-bridge.md)). The fallback is Valve's own
   translation to OpenGL ([gl-audit.md](docs/gl-audit.md)), which goes through
   gl4es on iPhone ([ios.md](docs/ios.md#opengl-renderer-fallback)).

## Roadmap and limits

Each game is built and tested against one release of its Linux binaries;
another release may need new roots. For Portal 2, `tools/gameprep.py` checks
the files against `config/game-depot.json` and stops on another release, and
`tools/port_roots.py OLD_DEPOT NEW_DEPOT` ports the roots to a new one.

| Area | Item | Status |
|---|---|---|
| Portal | Mac: later chambers, a full playthrough | In progress |
| Half-Life 2 | Episodes and Lost Coast played through; longer iPhone sessions | In progress |
| Community | Browse and subscribe to Workshop chambers on Mac (bridged, not tested) | In progress |
| Co-op | A full co-op course with two people | Planned |
| Co-op | Steam invites, play over the internet, Windows and Linux players | Planned |
| iPhone | Learn each player's back taps from recordings, instead of fixed thresholds | Planned |
| Controllers | A full playthrough, and other controllers (Xbox, DualSense) | Planned |
| Community | Community maps copied by hand, loaded with `+map` | Planned |
| Controllers | Button prompts and default bindings that match the controller | Idea |
| Saves | Sync through iCloud (needs a paid Apple developer account) | Idea |
| Rendering | Ray-traced lighting with Metal on M3 and A17 Pro GPUs, in the spirit of Portal with RTX | Idea |

## Documentation

**Playing and installing**

- [usage.md](docs/usage.md): language, controllers, LAN co-op, saves, manual build, diagnostics
- [ios.md](docs/ios.md): the iPhone app, its controls and settings
- [hl2.md](docs/hl2.md), [portal1.md](docs/portal1.md), [mel.md](docs/mel.md): the other games
- [puzzlemaker.md](docs/puzzlemaker.md): Portal 2's Puzzle Maker

**Internals**

- [d3d9-bridge.md](docs/d3d9-bridge.md): Metal renderer (Direct3D 9 bridge)
- [steam.md](docs/steam.md): Steam bridge
- [native-plugins.md](docs/native-plugins.md): server plugins as macOS dylibs
- [backtap.md](docs/backtap.md): back-tap detector, recordings and dataset
- [fast-path.md](docs/fast-path.md): fast memory mode and direct calls
- [STATUS.md](STATUS.md): the development log, with every measurement

**Dated investigations**: [OpenGL audit](docs/gl-audit.md),
[lifter coverage](docs/lifter-coverage.md),
[Steam](docs/steam-investigation-2026-10-25.md),
[controllers](docs/controller-investigation-2026-11-05.md)

## Development and tests

```sh
make check                    # Python tests and runtime checks, no game files needed
make test INPUT_DIR=/path/to/depot_661/bin/linux32   # the full run, needs Portal 2's Linux binaries
make sanitize                 # the UBSan variant of the full run
P2_STEAM_TESTS=1 make test    # adds live Steam tests, with the client running
```

`INPUT_DIR` defaults to the `linux_root` of `config/local.json`. CI runs
`make check`, its UBSan variant, and the Python tests on 3.9; it cannot build a
game, whose files are not in the repository.

> [!CAUTION]
> `make clean` deletes all of `build/`, for every game. Rebuilding takes 10 to
> 20 minutes per game.

Manual build: [usage.md](docs/usage.md#manual-build). Releases:
[usage.md](docs/usage.md#releases). Project rules and bridge conventions:
[CLAUDE.md](CLAUDE.md).

<details>
<summary>Repository layout</summary>

| Folder | Content |
|---|---|
| `src/` | `main.c`, the host entry point |
| `runtime/` | the native runtime (libc, threads, SDL, GL, D3D9, Steam); `runtime/ios/` for the iPhone |
| `tools/` | ELF preparation, the lifter, build and run scripts, benchmarks |
| `tests/` | Python tests (`test_*.py`) and C checks (`checks_*.c`) linked into `abi-smoke` |
| `ios/` | app shell, Settings page, dependency build, signing project |
| `installer/` | the Mac installer app (SwiftUI): detection and build, window, demo mode |
| `config/` | the roots of each game; `local.json` is yours and ignored by git |
| `docs/` | the documents listed above |
| `experiments/` | the Steam init probe and the HID controller probe |
| `build/`, `deps/` | generated, ignored by git; one folder per game in `build/` |

</details>

## Contributing

- **Crash reports**: the end of the game's log and your Mac or iPhone model.
- **Test reports** for what is not tested yet: Portal's later chambers, a full
  co-op course, the Half-Life 2 episodes, other controllers, other Macs and
  iPhones.
- **Pull requests** that pass `make check`. For a new game or a large change,
  open an issue first, as in #29.

> [!WARNING]
> Never attach game files, generated C, built apps or binaries to an issue or a
> pull request: they contain Valve's game.

Contributions merged so far: d-ismlv (#1), lukedavid2 (#2), runty (Portal,
#31), hammerill (native plugins, #32), feolaney (Puzzle Maker, #42),
Zertrox123 (Workshop publishing #50, lifter #51, Portal Stories: Mel #52),
CobreDev (iPhone Duo, #54 and #56), Enzime (mouse and window focus, #60 to
#62), YJSoft (Chinese, Japanese and Korean fonts, #74), archie2x (GCC and Steam
fixes, #91 to #93) and benjie-git (LAN co-op panel, #87).

## Credits

- [mtld3d](https://github.com/athei/mtld3d) (zlib) by Alexander Theissen,
  the Direct3D 9 on Metal behind the Metal renderer; its Wine-free build is
  discussed in [athei/mtld3d#1193](https://github.com/athei/mtld3d/issues/1193).
- [gl4es](https://github.com/ptitSeb/gl4es) (MIT) by ptitSeb, patched for iOS.
- [SDL2](https://libsdl.org) (zlib), [FreeType](https://freetype.org) (FTL).
- [Steamworks.NET](https://github.com/rlabrecque/Steamworks.NET) (MIT), whose
  interface metadata generates the Steam bridge.
- Touch controls inspired by
  [MacNativeGames](https://github.com/ly05010419/MacNativeGames) (MIT).

Built in October and November 2026 by Raphaël Kanapitsas, with AI coding agents
(Anthropic's Claude Code and OpenAI's Codex) writing most of the code under
his direction. The history and [STATUS.md](STATUS.md) show the whole process.

## License

Copyright (C) 2026 Raphaël Kanapitsas and contributors.

[GNU GPL v3.0](LICENSE). It does not cover Portal 2, Half-Life 2, Portal,
Portal Stories: Mel or any Valve material.

Unofficial fan project, not affiliated with or endorsed by Valve. Portal,
Portal 2, Half-Life, Steam and Source are trademarks of Valve Corporation.
Provided as is, without warranty.
