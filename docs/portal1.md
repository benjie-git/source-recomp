# Portal (experimental)

The native Mac and iPhone apps for **Portal** (Steam app 400, the Source 2013
Linux build, mod `portal`).

| Platform | State |
|---|---|
| Mac | Starts, plays the first chamber and loads six more, on Metal or OpenGL. Later chambers are untested and may crash |
| iPhone | A user played up to chamber 16 on an iPhone 18 Pro ([#53](https://github.com/kanapitsas/source-recomp/issues/53)); our own test is a short session |

> [!IMPORTANT]
> **You must own Portal.** Everything is generated from your own copy and
> nothing from Valve is in this repository. Keep the app and the generated code
> for yourself.

## Install

You need [what Portal 2 needs](../README.md#what-you-need), plus:

1. **The game data.** Install Portal with Steam (the version with `portal/` and
   `platform/`).
2. **The Linux binaries.** Open the Steam console
   (`open steam://open/console`), type `download_depot 400 404` (about 150 MB)
   and wait for "Depot download complete". The older June 2013 Linux build (a
   5 KB `hl2_linux`, no `bin/shaderapivk.so`) is not supported, and `setup.sh`
   refuses it.
3. **The app.** Tick Portal in the Natif Installer, or run
   `./setup.sh --game portal1` in a [checkout](../README.md#install-on-mac),
   the same one as Portal 2 if you have it. The first build takes about 10
   minutes and a few GB.

Then open Steam with the account that owns Portal, and open
`~/Applications/Portal Natif.app`.

<details>
<summary>Without a Steam install, or with folders in another place</summary>

`download_depot 400 401` in the Steam console downloads the game data too, but
without your saves and progress from Steam Cloud: Steam syncs them into the
folder of the game it installed, which the app reads.

If you built from `depot_401` first and installed Portal later, pass the Steam
folder to `setup.sh` (or pick it in the installer): run again without a path,
it keeps the folder it used before.

`setup.sh` looks in `~/Library/Application Support/Steam/steamapps/common/Portal`
or `depot_401`, and in `depot_404`. Otherwise pass the folders:

```sh
./setup.sh --game portal1 "/path/to/Portal" "/path/to/depot_404"
```

</details>

- Saves and settings: `~/Library/Application Support/Portal Natif/userdata`.
- Log: `~/Library/Logs/PortalNatif.log`.
- To force OpenGL: `open --env P2_RENDERER=opengl -a "Portal Natif"`.
- The game follows the [language rules](usage.md#game-language) of the other
  games.
- `./uninstall.sh` asks about this app and its saves separately from the other
  games.

## iPhone

```sh
./setup.sh --game portal1 --ios
```

This builds the Mac app, then the iPhone app ("Portal" on the home screen, next
to Portal 2's and Half-Life 2's), installs it and copies about 4 GB of data. The
steps by hand are in [ios.md](ios.md#portal).

The touch layout and the Settings page are Portal 2's: both portal buttons, and
back taps fire the portals.

> [!TIP]
> If back taps don't fire reliably, try Settings > Portal > Tap sensitivity.
> The thresholds were set on an iPhone 15 Pro Max, and a user found them
> unreliable on an iPhone 18 Pro. A recording (Settings > Record taps,
> [backtap.md](backtap.md)) helps us tune them.

Saves are in the app's `Documents/portal-userdata`. `tools/ios_device.sh saves`
is Portal 2 only, so copy them by hand for now.

Two build messages are expected and harmless:

- `PE plugin mssvoice.asi not found`: the voice chat codec, which a
  single-player game does not need;
- one function not compiled in `mssmixer.mix`: an indexed jump the lifter does
  not decode. Half-Life 2 shows the same message, and its audio works.

## What was tested

**Mac**, from this checkout on an M5 Max (12 November 2026):

- the menu, then `testchmb_a_00`, played from the app;
- `testchmb_a_01` to `testchmb_a_05` and `testchmb_a_10`, each started with
  `+map` and left running 70 s: the map loads, the game loop runs, no
  `target not recompiled` and no crash (Metal, window hidden). The only
  warnings worth noting are the normal `env_cubemap` ones from unbuilt maps.

**iPhone**:

- by us: install, signing, launch, the menu and the touch layout in a short
  session, no chamber;
- by a user (#53, 23 November 2026): iPhone 18 Pro, iOS 27.3, built with Xcode
  27.2 on a MacBook Air M5; played up to chamber 16 at a steady 60 fps without
  a crash, with audio.

**Not tested**: a full playthrough, chambers with energy balls, the advanced
chambers, performance measurements.

To reach a chamber without the menu, with Steam running (arguments after `--`
go to the game):

```sh
~/Applications/Portal\ Natif.app/Contents/MacOS/launcher -- -novid +map testchmb_a_02
```

## Known limits

Indirect call targets are still being discovered. If a crash ends with
`target not recompiled`, please open an issue with the end of the log and where
it happened. `tools/discover_game.py --game portal1` finds them from real runs
(arguments after `--` go to the game, e.g. `+load <save>`).

## Manual setup

Follow the [manual build](usage.md#manual-build) with `--game portal1` on each
command. Portal's keys (`game_root`, `linux_root`, `steam_api_dylib`,
`steam_appid` 400, `depot_id` 404) go under `games.portal1` in
`config/local.json`.

## What differs from Portal 2

- **Game profile** (`tools/games.py`): program `hl2_linux`, game libraries
  under `bin/` and `portal/bin/`, roots in `config/portal1-roots.json` (three
  found so far), build in `build/portal1`.
- **Linux binaries**: depot 404, built like Half-Life 2's depot 224. Sound and
  voices come from its Miles plugins (`bin/linux32/mssmp3.asi`,
  `mssmixer.mix`, `binkawin.asi`), not from the game folder. That is why the
  iPhone copy leaves the game's `bin/` out and takes the whole Linux depot.
- **Steamworks**: SDK 1.60 interfaces, the same set as Half-Life 2's
  (`SteamClient021`, `SteamUser023`, `SteamUtils010`, ...), called by vtable
  slot against the `libsteam_api.dylib` of Steamworks.NET 2024.8.0, which
  `setup.sh` downloads. See [steam.md](steam.md).
- **Renderer**: the same engine generation as Half-Life 2, so the same bridge
  applies (`shaderapivk.so` creates Direct3D through `Direct3DCreate9Ex`).
- **Portal gun**: Portal keeps the dual portal gun for most of the game, so
  Portal 2's touch layout fits as it is.
