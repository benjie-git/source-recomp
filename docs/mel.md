# Portal Stories: Mel (experimental)

The native Mac app for **Portal Stories: Mel** (Steam app 317400), a Portal 2
community mod shipped with its own 2021 Linux build of the Portal 2 engine (mod
`portal_stories`).

The app starts, plays the Bink menu video, loads chambers of chapters 1–4 on
Metal or OpenGL, and saves and loads games. A full playthrough has not been
completed. It is **macOS only** for now.

> [!IMPORTANT]
> **You must own Portal 2 and have Portal Stories: Mel on Steam** (the mod is
> free for Portal 2 owners). Everything is generated from your own copy, and
> nothing from Valve or Prism Studios is in this repository. Keep the app and
> the generated code for yourself.

## Install

You need [what Portal 2 needs](../README.md#what-you-need), plus:

1. **The game data.** Install Portal Stories: Mel with Steam.
2. **The Linux engine binaries.** Open the Steam console
   (`open steam://open/console`), type `download_depot 317400 317404` (about
   90 MB) and wait for "Depot download complete".
3. **The app.** Tick Portal Stories Mel in the Natif Installer, or run
   `./setup.sh --game mel` in a [checkout](../README.md#install-on-mac). The
   first build takes about 15 minutes.

Then open Steam with your account, and open
`~/Applications/Portal Stories Mel Natif.app`.

<details>
<summary>Without a Steam install, or with folders in another place</summary>

`download_depot 317400 317401` (about 8.6 GB) in the Steam console downloads
the game data too, but only `portal_stories/`. Mel also needs `portal2/`,
`portal2_dlc2/` and `platform/`, which a Steam install of Mel has. When they
are missing, `setup.sh` takes them from your Portal 2 game data (Steam install
or depot 621), which is then required:

- it makes a folder of links to Mel's data and to those three Portal 2 folders,
  `~/Library/Application Support/Portal Stories Mel Natif/game-links`, which
  the app reads;
- `config/local.json` keeps Mel's real folder (`game_root`) beside it
  (`game_links`), and each `setup.sh` run makes the links again. **Re-run it if
  you move Portal 2.**

Without `--game`, Mel is skipped with a warning when Portal 2's data is not
found.

`setup.sh` looks in
`~/Library/Application Support/Steam/steamapps/common/Portal Stories Mel` or
`depot_317401`, and in `depot_317404`. Otherwise pass the folders:

```sh
./setup.sh --game mel "/path/to/Portal Stories Mel" "/path/to/depot_317404"
```

</details>

<details>
<summary>What setup.sh downloads for Mel</summary>

- Valve's `libsteam_api.dylib` from Steamworks.NET 20.1.0, the same as for
  Portal 2.
- Two Debian bullseye i386 packages, `libstdc++6` and `libgcc-s1` (SHA-256
  checked), for `libstdc++.so.6` and `libgcc_s.so.1`. They come from
  deb.debian.org, else from the dated copy on snapshot.debian.org
  (`archive/debian/20210111T024320Z`, the same files), and only if they are not
  already there.

</details>

- Saves and settings: `~/Library/Application Support/Portal Stories Mel Natif/userdata`.
- Log: `~/Library/Logs/PortalStoriesMelNatif.log`.
- To force OpenGL: `open --env P2_RENDERER=opengl -a "Portal Stories Mel Natif"`.
- `./uninstall.sh` asks about this app and its saves separately from the other
  games.

## What was tested

On Apple silicon (macOS, 20 November 2026) with `--release`:

- the main menu on Metal: Bink background video, fonts, localized UI, Steam
  logon, Miles audio;
- `sp_a1_tramride`, `sp_a2_underbounce`, `sp_a3_paint_fling` and
  `sp_a4_overgrown` on Metal, and `sp_a2_underbounce` on OpenGL, loaded with
  `+map` and run without crashing;
- saving and reloading a game in `sp_a2_underbounce` on Metal, checked with
  screenshots;
- the app itself, with its icon converted from `portal2.ico`.

To jump straight to a chamber, with Steam running:

```sh
~/Applications/Portal\ Stories\ Mel\ Natif.app/Contents/MacOS/launcher -- -novid +map sp_a2_underbounce
```

## Known limits

- **macOS only**: `--ios` is not enabled (`ios=False` in `tools/games.py`).
- **Not tested yet**: a full playthrough, later chapters, Steam achievements,
  performance over a long session.
- **Indirect call roots**: if a crash ends with `target not recompiled`, please
  open an issue with the end of the log, or run
  `tools/discover_game.py --game mel` to find the missing root.

## Manual setup

Follow the [manual build](usage.md#manual-build) with `--game mel` on each
command. Mel's keys (`game_root`, `linux_root`, `system_lib_dir`,
`steam_api_dylib`, `steam_appid` 317400, `depot_id` 317404) go under
`games.mel` in `config/local.json`.

## What differs from Portal 2

- **Game profile** (`tools/games.py`): program `portal2_linux`, engine
  libraries under `bin/` (`lib_dirs`), mod libraries under
  `portal_stories/bin/` in the game data (`game_lib_dirs`), i386 system
  libraries (`system_libs`, path in `system_lib_dir`), roots in
  `config/mel-roots.json`, build in `build/mel`.
- **Non-PIE executable**: Mel's `portal2_linux` is an `ET_EXEC` binary linked
  at `0x08048000` (Portal 2's is PIE), so `tools/gameprep.py` keeps its linked
  base at `0`.
- **Dynamic `libstdc++` and `libgcc_s`**: Portal 2 links `libstdc++`
  statically; Mel's modules load `libstdc++.so.6` (including `STB_GNU_UNIQUE`
  template statics such as the COW `std::string` empty storage) and
  `libgcc_s.so.1`.
- **Steamworks SDK 1.40**: Mel asks for older Steam interfaces, for which no
  arm64 dylib exists. The bridge calls them by vtable slot, extracted from
  Mel's own `libsteam_api.so`; see [steam.md](steam.md).
- **12-byte D3D9 vertex elements**: the 2021 DXVK-native headers compiled into
  Mel's `shaderapivk.so` define `WORD` as 32 bits, so `D3DVERTEXELEMENT9` is 12
  bytes (`Stream` and `Offset` as `uint32_t`). `runtime/d3d9.c` detects the
  12-byte sentinel `{0xff, 0, D3DDECLTYPE_UNUSED}` and converts to and from the
  standard 8-byte layout.
- **Bink code sections**: `engine.so` and `valve_avi.so` embed Bink in custom
  executable sections (`BINK*`) with inline jump tables that throw `objdump`'s
  linear sweep out of step. `tools/elfprep.py` collects `data_ptrs` across all
  executable sections, and `LazyInsns._resync` in `tools/lift.py` re-decodes
  missed function entries on demand; together they find 52 of the 100 entries
  first listed by hand. `config/mel-roots.json` keeps the other 48 (24 in each
  module): their address is only written as an immediate in non-PIC code,
  through `R_386_RELATIVE` relocations located in `.text`, which `elfprep.py`
  does not collect (it only keeps relocations outside code).
- **Additional runtime shims**: FreeType `FT_Bitmap_New`/`Convert`/`Done`
  (`runtime/fonts.c`), fortified `__recv_chk`, `__wcscpy_chk`, `__wcsncat_chk`,
  and `_IO_getc`/`_IO_putc`.
