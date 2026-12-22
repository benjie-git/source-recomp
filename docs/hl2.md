# Half-Life 2

The native Mac and iPhone apps for **Half-Life 2** (Steam app 220, 20th
anniversary build, mod `hl2_complete`).

| Part | State |
|---|---|
| Main game, Mac | Playable: played for a few hours by us and by several players without a crash; nobody has reported a start-to-end playthrough yet |
| Episode One, Episode Two, Lost Coast | Experimental: first maps load and render, not played through |
| iPhone | Experimental: one short session on an iPhone 15 Pro Max, at 60 fps |

> [!IMPORTANT]
> **You must own Half-Life 2.** Everything is generated from your own copy and
> nothing from Valve is in this repository. Keep the app and the generated code
> for yourself.

## Install

You need [what Portal 2 needs](../README.md#what-you-need), plus:

1. **The game data.** Install Half-Life 2 with Steam (the current version,
   which has `hl2_complete/`).
2. **The Linux binaries.** Open the Steam console
   (`open steam://open/console`), type `download_depot 220 224` (about 320 MB)
   and wait for "Depot download complete".
3. **The app.** Tick Half-Life 2 in the Natif Installer, or run
   `./setup.sh --game hl2` in a [checkout](../README.md#install-on-mac), the
   same one as Portal 2 if you have it. The first build takes 10 to 20 minutes
   and about 4 GB.

Then open Steam with the account that owns the game, and open
`~/Applications/Half-Life 2 Natif.app`.

<details>
<summary>Without a Steam install, or with folders in another place</summary>

`download_depot 220 221` in the Steam console downloads the game data too, but
only the main game and Lost Coast. Episode One and Episode Two (`episodic/`,
`ep2/`) are in other depots, which Steam adds when it installs the game.
Without them `setup.sh` warns, and the episodes close when started from the
menu ([#59](https://github.com/kanapitsas/source-recomp/issues/59)).

If you built from `depot_221` first and installed the game later, pass the
Steam folder to `setup.sh` (or pick it in the installer): the folder of the
last build is remembered and comes first.

`setup.sh` looks in
`~/Library/Application Support/Steam/steamapps/common/Half-Life 2` or
`depot_221`, and in `depot_224`. Otherwise pass the folders:

```sh
./setup.sh --game hl2 "/path/to/Half-Life 2" "/path/to/depot_224"
```

</details>

- Saves and settings: `~/Library/Application Support/Half-Life 2 Natif/userdata`.
- Log: `~/Library/Logs/HalfLife2Natif.log`.
- To force OpenGL: `open --env P2_RENDERER=opengl -a "Half-Life 2 Natif"`.
- `./uninstall.sh` asks about this app and its saves separately from the other
  games.

## Dark interiors

Half-Life 2 is meant to be dark indoors. Use the flashlight (<kbd>F</kbd>), or
raise **Options > Video > Brightness** (Mac only: not checked on iPhone).

<details>
<summary>Why, and how Brightness works here</summary>

The maps cap the automatic exposure at 2× (`env_tonemap_controller`,
`SetAutoExposureMax 2` on map spawn), and the canals and later areas expect the
suit flashlight. Measured on 8 November 2026 at the start of
`d1_trainstation_03`: Metal and OpenGL give the same image, the exposure logic
computes the same values as the Source SDK 2013 code (target 10×, clamped to
2×), and the default gamma ramp is the identity, so the default picture matches
Windows.

Source applies Brightness as a Direct3D 9 gamma ramp, which Direct3D 9 (and
libd3d9metal) only applies to a fullscreen device. On the Mac the game runs
windowed or in desktop fullscreen, so the runtime forwards the ramp to the game
window (`SDL_SetWindowGammaRamp`, as Portal 2's OpenGL path does). macOS
applies it to the whole display while the game has focus, and SDL removes it
when the game loses focus or quits.

</details>

## Episodes and Lost Coast

Start them from the main menu (Lost Coast is under Extras). Their first maps
(`ep1_citadel_00`, `ep2_outland_01`, `d2_lostcoast`) load and render on Metal.

`+map ep1_citadel_00` alone says "No such map", because the menu switches the
game's search paths (`SwitchExpansion`). To reach an episode without the menu,
launch with `-gamepadui`, run `gamepadui_switchexpansion episodic` (or `ep2`,
`lostcoast`), then `map <name>`.

## iPhone

```sh
./setup.sh --game hl2 --ios
```

This builds the Mac app, then the iPhone app, installs it next to Portal 2's
and copies about 10 GB of data (about 5 minutes over the cable). `setup.sh
--ios` has not been tested end to end for Half-Life 2; the
[steps by hand](ios.md#half-life-2) are what ran on the phone.

In short: move stick (left), camera stick or trackpad (right) plus gyro aiming,
fire at the bottom right (drag it to aim), crouch and sprint as toggles, and
quick save in the top bar (hold it to quick load). Back taps are off. A
controller hides the overlay. The full layout, what was checked and the
technical details are in [ios.md](ios.md#half-life-2).

Saves are in the app's `Documents/hl2-userdata`; copying them with
`tools/ios_device.sh saves` is Portal 2 only for now.

## Performance

On an M3 Pro at 1280×720, a `--release` build holds the display's 120 fps with
Metal, and about 91 with OpenGL. Players report mostly 60 fps (dips to 50) on
an M4 Air at 2560×1664 with maximum settings, an hour without an issue on an
M4 Pro, and that it runs on M2 and M5 Macs.

Measurements and rejected experiments:
[STATUS.md](../STATUS.md#half-life-2-78-november-2026).

## Known limits

- Indirect call targets are still being discovered. If a crash ends with
  `target not recompiled`, please open an issue with the end of the log and
  where it happened. `tools/discover_game.py --game hl2` finds them from real
  runs (arguments after `--` go to the game, e.g. `+load <save>`).
- The game wants the `en_US.UTF-8` locale and warns about glyph support: the
  runtime only provides `C` and `C.UTF-8`.

## Manual setup

Follow the [manual build](usage.md#manual-build) with `--game hl2` on each
command. Half-Life 2's keys (`game_root`, `linux_root`, `steam_api_dylib`,
`steam_appid` 220, `depot_id` 224) go under `games.hl2` in
`config/local.json`.

## What differs from Portal 2

- **Game profile** (`tools/games.py`): program `hl2_linux`, game libraries
  under `bin/` and `hl2_complete/bin/`, roots in `config/hl2-roots.json`, build
  in `build/hl2`.
- **Linux binaries**: depot 224 (all i386) includes Miles' audio plugins
  (`bin/linux32/*.asi`), which Portal 2 takes from the game folder.
- **Steamworks**: `client.so` asks for interfaces from SDK 1.60 and 1.61, newer
  than Portal 2's. The bridge calls them by vtable slot
  (`tools/gen_steam.py`) against the `libsteam_api.dylib` of Steamworks.NET
  2024.8.0, which `setup.sh` downloads. See [steam.md](steam.md).
- **Renderer**: `shaderapivk.so` creates Direct3D through `Direct3DCreate9Ex`
  and has no fallback, so the bridge also covers `IDirect3D9Ex`,
  `IDirect3DDevice9Ex` and `IDirect3DSwapChain9Ex`
  ([d3d9-bridge.md](d3d9-bridge.md)). On OpenGL, the runtime adds
  `-gl_disablesamplerobjects`: macOS's legacy OpenGL context has no sampler
  objects, and HL2's togl would otherwise lose all texture filtering.
- **Newer toolchain**: the build is vectorised with SSSE3, uses glibc's
  fortified functions, and its Crypto++ picks AES-NI from CPUID. The lifter
  handles SSSE3, traps CPUID-gated instructions where they stand (they are
  never reached, since the reported CPU lacks them), and recognises more GCC
  switch forms (moves scheduled inside the jump sequence, fused table loads,
  pre-scaled indexes).
