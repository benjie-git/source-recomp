# iOS port

The iPhone app of Portal 2, Half-Life 2 and Portal. To install it, follow the
[README](../README.md#install-on-iphone); this page covers the controls, the
settings and how the port works.

| Game | State |
|---|---|
| Portal 2 | Playable on an iPhone 15 Pro Max (iOS 27): menus, gameplay, level transitions, voice lines, touch controls |
| [Half-Life 2](#half-life-2) | First short test on the same phone, at 60 fps |
| [Portal](#portal) | Experimental; a user played up to chamber 16 on an iPhone 18 Pro |

**Playing**: [Touch controls](#touch-controls-portal-2) ·
[Back taps](#back-taps) · [Gyro aiming](#gyro-aiming) ·
[Settings](#settings-ios-settings-app) · [LAN co-op](#lan-co-op-portal-2) ·
[Half-Life 2](#half-life-2) · [Portal](#portal)<br>
**Building**: [Building and running](#building-and-running) ·
[iPhone Duo](#sdk-uiscene-and-the-iphone-duo) · [Diagnostics](#diagnostics)<br>
**Internals**: [Metal](#metal-renderer-default) ·
[OpenGL](#opengl-renderer-fallback) · [Leaving the app](#leaving-the-app) ·
[Performance](#performance) · [Pitfalls](#ios-specific-pitfalls)

## Touch controls (Portal 2)

Hidden in menus and when a controller, hardware keyboard or mouse/trackpad is
connected (`runtime/ios/touch_layout.c`, `touch_controls.m`); with a keyboard or
trackpad it stays hidden even when the screen is touched (set On-screen
controls to Always or Never in Settings to override).

| Where | Button |
|---|---|
| left half | move stick |
| right half | camera stick or trackpad |
| right edge | jump (middle), use (bottom), crouch (left of them) |
| top left and right | blue and orange portals, only when back taps are off |
| top right, small | pause; ✗ to report a wrong back tap while recording taps |
| bottom left, small | camera mode (stick or trackpad) |

The controls stay inside the safe area. The iPhone Duo reports none on its
sides in landscape, so there (and only there) the app keeps at least 28 pt from
the sides and 20 pt from the top.

## Back taps

Hold the phone in landscape and tap its back with an index finger: near the
left edge for the blue portal, near the right edge for the orange one. No
permission is needed.

Back taps replace the on-screen portal buttons, which come back without a
motion sensor (simulator) or when back taps are off. The game's Settings page
turns them on or off, sets the sensitivity, swaps left and right, and records
taps.

How the detector works, its variables, recordings and the tap dataset:
[backtap.md](backtap.md).

## Gyro aiming

Turning the phone turns the camera, on top of the touch camera: the thumb for
large turns, the wrists for aiming. It is on by default in Half-Life 2. It is
off in Portal 2 and Portal, where each back tap would shake the camera; the
setting or `P2_GYRO=1` turns it on.

<details>
<summary>How it works</summary>

The code is in `runtime/ios/gyro_aim.c` (tested by `tests/checks_gyro_aim.c`)
and `gyro_ios.m`.

- **Yaw** follows the real vertical, so turning on the spot turns the view
  however the phone is tilted. **Pitch** follows the screen's horizontal axis
  (top of the screen toward you: look up).
- **Lying on your side**, the real vertical lines up with that horizontal axis,
  so yaw moves to the screen's vertical axis instead (gradually, between 37°
  and 60° of roll); otherwise an up/down motion would aim diagonally.
- **Drift**: rotations slower than `P2_GYRO_TIGHTEN` (0.05 rad/s) are damped in
  proportion, so a phone held still does not drift.
- **Speed**: at Normal, the camera turns 1.5 times the phone's rotation at the
  game's default mouse sensitivity (3); the game's `sensitivity` scales it like
  the mouse.
- The sensors stop after 2 s in a menu or with the overlay hidden for a
  controller, and at once when the app is left.

</details>

## Settings (iOS Settings app)

Each game has its page in the Settings app, in English, or in French on a
device set to French. Changes take effect the next time the game starts.

| Setting | Variable | Values |
|---|---|---|
| Resolution | `P2_IOS_RENDER_SCALE` (+ the game's `-w`/`-h`) | native, ×2 (default), ×1.5, ×1 |
| Frames per second | `P2_IOS_MAX_FPS` | 30, 40, 60 (default), 120; see [Frame rate cap](#frame-rate-cap) |
| Auto power saving | `P2_IOS_POWER_SAVE` | on by default: at most 30 fps in Low Power Mode or when the phone is hot |
| FPS counter | `P2_SHOW_FPS` | shown by default; tapping the top-left corner shows or hides it (choice is remembered) |
| Renderer | `P2_RENDERER` | Metal: `d3d9` (default), `opengl`; see [Metal renderer](#metal-renderer-default) |
| Upscaling (MetalFX) | `P2_IOS_UPSCALE` | Off (1, default), Quality (0.75), Performance (0.5); Metal only |
| On-screen controls | `P2_TOUCH_CONTROLS` | automatic (hidden when a controller is connected), always, never |
| Trackpad camera | key `P2TouchTrackpad` | also toggled by the button at the bottom left (top left in Half-Life 2) |
| Camera speed | `P2_TOUCH_LOOK` | ×0.5 to ×3 |
| Trackpad acceleration | `P2_TOUCH_ACCEL` | none (1) to strong (4), normal 2.5 |
| Gyro aiming | `P2_GYRO` | on by default in Half-Life 2, off otherwise; see [Gyro aiming](#gyro-aiming) |
| Gyro speed | `P2_GYRO_SPEED` | ×0.5 to ×2, normal 1 |
| Back taps | `P2_BACKTAP` | enabled by default |
| Vibrate when firing | `P2_HAPTICS` | on by default: a light tap for each portal fired from the overlay (button or back tap) |
| Tap sensitivity | `P2_BACKTAP_SENSITIVITY` | 0.75 / 1 / 1.33: thresholds are divided by this value |
| Swap left and right | `P2_BACKTAP_INVERT` | off (on top of the correction the app applies on an iPhone Duo) |
| Record taps | `P2_BACKTAP_RAW=Documents/backtap/` | off; see [backtap.md](backtap.md) |
| Portal buttons | `P2_PORTAL_BUTTONS` | automatic (when back taps are off), always, never |
| Enable LAN co-op | key `P2LanCoop` / `P2_LAN_UI` | off by default; see [LAN co-op](#lan-co-op-portal-2) |
| Log | `P2_LOG_FILE=Documents/game.log` | off by default |

A variable that is already set (devicectl, simctl) takes precedence over the
setting, and a setting that was never touched leaves the code's default in
place. The page is `ios/Settings.bundle`, copied into the app by
`tools/build_ios.py`; `runtime/ios/settings.c` turns it into variables at
launch, and `tests/checks_ios_settings.c` checks that the keys match. In the
simulator: `xcrun simctl spawn <device> defaults write <bundle id>
P2ResolutionScale -string 1.5`.

### LAN co-op (Portal 2)

Turn on **Enable LAN co-op** in Settings > Portal 2. The **LAN Co-op** button
then appears in the game's menus. How to host and join is in
[usage.md](usage.md#lan-co-op-portal-2); the iPhone's panel follows the Mac's.

What is specific to iOS:

- Allow local network access the first time iOS asks.
- iOS has no Steam Workshop: the **Workshop maps** tab lists the maps you
  downloaded from another LAN host.
- The setting is read live when the panel is shown. `P2_LAN_UI` only applies if
  the setting was never touched.

### Frame rate cap

`P2_IOS_MAX_FPS` (Frames per second) is the ceiling, read at launch by
`runtime/ios/power_ios.m`:

- **Metal**: `present.maxFps=<cap>` in `MTLD3D_CONFIG`; mtld3d holds presents to
  it.
- **OpenGL**: 60 and 120 are paced by the display; under 60 the runtime waits
  before each present (`gl_ios.m`, `limit_frame_rate`).
- **Display**: 120 and 40 ask the ProMotion panel for 120 Hz, so that 40 fps
  lands on every third refresh. On a phone without ProMotion, 40 fps would
  alternate one and two refreshes: choose 30.

**Auto power saving** (`P2_IOS_POWER_SAVE=0` turns it off) lowers the cap to 30
in Low Power Mode or when the thermal state is serious or critical, and logs
`[ios] économie d'énergie (<reason>) : 30 i/s au lieu de <cap>`. With Metal the
check happens at launch only, because mtld3d reads its configuration once (a
later change is logged as applying at the next launch). With OpenGL the cap
follows changes during play.

## Half-Life 2

See [hl2.md](hl2.md) for the game itself. To build and install:

```sh
./setup.sh --game hl2 --ios                # Mac build, then the iPhone app (--ios alone: every game)
# or by hand, as for Portal 2:
python3 tools/build_ios.py --game hl2 --target device --release --deps deps/ios-deps/device
tools/ios_device.sh --game hl2 install && tools/ios_device.sh --game hl2 data   # ~10 GB: bin platform hl2 episodic ep2 lostcoast hl2_complete
tools/run_ios_sim.sh --game hl2 120        # simulator, headless: build/hl2/ios/sim/game.log
```

With a free account, Half-Life 2 and Portal 2 take 2 of the 3 sideloaded-app
slots, and both need `./setup.sh --ios` again every 7 days.

### Touch controls

Same style as Portal 2: hidden in menus and with a controller, move stick on
the left half, camera stick or trackpad on the right half, plus
[gyro aiming](#gyro-aiming). The commands are Half-Life 2's
(`runtime/ios/touch_layout.c`):

| Where | Button | Key | Notes |
|---|---|---|---|
| bottom right, largest | fire | left click | dragging the finger while firing also aims (trackpad speed) |
| left of fire | alt-fire | right click | aims while dragged too |
| above fire | jump, reload | Space, R | |
| below fire | crouch | Ctrl | toggle: tap to crouch, tap again to stand; jump while it is lit to crouch-jump |
| bottom, left of crouch | use | E | |
| left, above the stick | sprint | Shift | toggle; stops when the thumb leaves the move stick |
| top centre, small | previous / next weapon | mouse wheel | the game's weapon list opens; fire picks the weapon (lines `+hud_fastswitch` and `1` in `Documents/launch.args` switch at once) |
| top right, small | flashlight, quick save, pause | F, F6, Escape | hold quick save for half a second to quick load (F9), with a vibration |
| top left, after the FPS counter, small | camera mode | | stick or trackpad, as in Portal 2 |

Crouch and sprint are toggles because each thumb is already busy: a held button
would stop you from steering or aiming.

Back taps are off, and the Settings page has no Portals group. A back tap is a
50 ms click, while automatic weapons fire as long as the button is held, and an
accidental shot wastes ammo or alerts enemies. `P2_BACKTAP=1` turns them back on
(left tap: fire, right tap: alt-fire).

### Status

Checked on an iPhone 15 Pro Max (8 November 2026, short session): install and
signing, data copy (about 5 minutes over the cable), Metal, 60 fps, moving,
firing, flashlight. Earlier, the iOS Simulator (software rendering, 2–6 fps)
checked the menu, the stick, aiming, the weapon list and quick save.

Not verified yet: memory and thermal behaviour, a long session, sound,
`setup.sh --ios` end to end. The ammo readout at the bottom right sits partly
under the crouch and use buttons.

<details>
<summary>How the Half-Life 2 app differs technically</summary>

- `tools/build_ios.py --game hl2` reads the game profile (`tools/games.py`) for
  the lift roots, the program (`hl2_linux`), the build paths (app in
  `build/hl2/ios/<target>/HalfLife2.app`), the name and the icon, and writes
  `P2Game` = `hl2` into the Info.plist.
- At launch `runtime/ios/game_ios.c` reads that key: saves in
  `Documents/hl2-userdata`, `SteamAppId` 220 for the Steam stub, `-game
  hl2_complete`, back taps off, the HL2 touch layout.
- The app identifier must differ from Portal 2's, or installing one replaces
  the other. `setup.sh` derives `local.hl2recomp.<team>` (Portal 2 keeps
  `local.portal2recomp.<team>`) and stores it in `games.hl2.ios_bundle_id`
  (`tools/ios_bundle_id.py --game hl2` prints it). It needs its own
  provisioning profile.
- The Steam stub answers HL2's SDK 1.60 start-up
  (`SteamInternal_SteamAPI_Init`) and the interfaces it calls by vtable slot
  (`tools/gen_steam_stub.py` generates a table per version).
- The minimal fontconfig accepts the game's own fonts
  (`FcConfigAppFontAddFile`).
- HL2 always gets `-w`/`-h` at the render size (it would start at 640×480).
- Steam Input reloads its action manifest every few seconds in game (one small
  file read; harmless, not fixed).

</details>

## Portal

See [portal1.md](portal1.md) for the game itself and
[what was tested](portal1.md#what-was-tested). To build and install:

```sh
./setup.sh --game portal1 --ios            # Mac build, then the iPhone app
# or by hand, as for Portal 2:
python3 tools/build_ios.py --game portal1 --target device --release --deps deps/ios-deps/device
tools/ios_device.sh --game portal1 install && tools/ios_device.sh --game portal1 data   # ~4 GB: platform portal hl2
tools/run_ios_sim.sh --game portal1 120    # simulator, headless
```

It uses **Portal 2's touch layout** and Settings page: both portal buttons, and
back taps fire the portals. `tools/ios_device.sh saves` is Portal 2 only, so
copy Portal's saves by hand for now.

Our own test (12 November 2026) is a short session on an iPhone 17 Pro Max: it
installs, starts and renders, and we saw the menu and the touch layout but
played no chamber. The devices were locked for the last run of that checkout,
so the app was not exercised again.

`tools/build_ios.py --game portal1` writes `P2Game` = `portal1` into the
Info.plist and builds `build/portal1/ios/<target>/Portal.app`. That key gives
saves in `Documents/portal-userdata`, `SteamAppId` 400 for the Steam stub and
`-game portal`. The identifier is `local.portal1recomp.<team>`
(`games.portal1.ios_bundle_id` in `config/local.json`), so the app sits next to
the others.

## Building and running

What `./setup.sh --ios` runs, step by step (`python3 tools/gameprep.py`
first if it was not done for macOS):

```sh
P2_IOS_DEPS=deps/ios-deps ios/deps/build.sh device      # SDL2, FreeType, gl4es (once, or after changing the patch)
python3 tools/build_ios.py --target device --release --deps deps/ios-deps/device   # for playing: -O2 without memory checks
tools/ios_device.sh install                       # installs on the connected iPhone (unlocked, Developer Mode on)
tools/ios_device.sh data                          # copies the game data (~11.5 GB, once)
tools/ios_device.sh run [seconds] [VAR=value…]    # launches with P2_FRAME_LOG=1, waits (180 s by default), pulls back Documents/game.log into build/ios/device/
```

- **Dependencies**: `ios/deps/build.sh` writes to `P2_IOS_DEPS` (default
  `../work/ios-deps`) and `build_ios.py --deps` reads the matching
  `<prefix>/device`; `setup.sh` uses `deps/ios-deps` (`P2_DEPS` moves it).
- **Several iPhones**: `P2_DEVICE=<UDID or name>` picks one.
- **Saves**: `tools/ios_device.sh saves status|pull|push` copies them between
  the Mac and the iPhone
  ([details](usage.md#saves-between-mac-and-iphone-portal-2)), Portal 2 only.
- **Game arguments**: `Documents/launch.args` in the app's container adds some,
  one per line, for example `+map` followed by `sp_a2_laser_intro`.
- **Language**: written into `launch.args` when the app is built, chosen as
  [on the Mac](usage.md#game-language). To change it, set `"language"` in
  `config/local.json` and rebuild.

### Signing

A free account gives 7-day profiles, obtained through
`xcodebuild -allowProvisioningUpdates` on `ios/signing/project.yml`;
`build_ios.py` then calls `ios/signing/sign.py`. Launching fails if the iPhone
is locked.

The app identifier must belong to your Apple account: set `ios_bundle_id` in
`config/local.json`, or `P2_BUNDLE_ID`. That variable applies to every game, so
`setup.sh --ios` refuses it when it builds more than one. Every tool reads the
identifier through `tools/ios_bundle_id.py`; the probe app adds `.probe`.

First profile, once per identifier (then again every 7 days):

```sh
cd ios/signing
export P2_BUNDLE_ID=$(python3 ../../tools/ios_bundle_id.py)   # --game hl2 for Half-Life 2
xcodegen
xcodebuild -project P2Signing.xcodeproj -scheme Portal2 -destination generic/platform=iOS \
  -allowProvisioningUpdates DEVELOPMENT_TEAM=YOURTEAMID build
```

Replace `YOURTEAMID` with your team ID (Xcode > Settings > Accounts, or the
`OU` field of your Apple Development certificate). `setup.sh` takes the team of
the first Apple Development certificate in the keychain: with several Apple
accounts in Xcode, set `P2_TEAM_ID` to the one you want.

### Simulator

Run `ios/deps/build.sh sim`, `python3 tools/build_ios.py`, then
`tools/run_ios_sim.sh <seconds>`. `P2_SIM_DEVICE=<UDID>` picks a simulator, and
`P2_SIM_AUDIO=1` plays the sound, muted otherwise.

The simulator has no Metal renderer. It renders in software and interpolates
triangles clipped at the near plane incorrectly (`ios/probe/clip_test.c`):
these artifacts do not exist on a real device.

### SDK, UIScene and the iPhone Duo

The app is linked against the current iOS SDK. The iPhone Duo needs 27.1 or
newer: `build_ios.py` warns with an older Xcode, and the app still works on other
devices. An app linked against an older SDK runs in compatibility mode on the Duo:
the game sees a 667×375-point screen (1334×750 at the default Resolution) with
black bars.

The app follows the Duo display it is on, survives folding and unfolding during
play, and in portrait on the inner display puts the game in the top half and
the touch controls in the bottom half (`P2_PORTRAIT_SPLIT=0` turns that off).

Checked with the game in the iPhone Duo simulator (iOS 27.2), on the inner display
(951×669 points) and the outer one (678×466): the menus, tapping, a level with the
touch controls, leaving the app and coming back, and folding and unfolding
mid-game; in portrait on the inner display: menus, pause from the bottom half,
rotating back and forth, starting the app and then rotating the phone. The game
also starts full screen in landscape on an iPhone 16 Pro simulator (iOS 18.4).
The Duo has two displays; the app follows the one it is on. Also tried on a Duo:
gyro aiming and back taps in portrait and landscape, and the portrait layout.
Not checked: the half-open pose.

<details>
<summary>UIScene and the Duo's inner display</summary>

The link used to declare SDK 18 to keep the classic UIKit lifecycle,
because SDL2 2.30.9 knows nothing about UIScene, which SDK 27 requires. Now:

- `ios/Info.plist.in` declares a scene manifest whose delegate is
  `P2SceneDelegate` (`runtime/ios/scene_ios.m`), which records the connected
  `UIWindowScene`;
- `rt_ios_create_window` (`runtime/ios/sdl_ios.m`) waits for the scene, lets
  SDL create its window, then sets `windowScene` on the SDL `UIWindow`
  (`rt_ios_scene_adopt`). Without a scene the window stays detached: black,
  and in portrait. UIKit then sizes it to the scene. SDL itself is not patched;
- SDL 2.30.9 reads the screen orientation from `-[UIApplication statusBarOrientation]`,
  which a scene-based app no longer keeps up to date: it announced the Duo as a
  portrait display (466×678). `scene_ios.m` overrides it with the scene's
  orientation (landscape before a scene exists: the app is landscape-only);
- on the Duo's inner display, `UIScreen.mainScreen`, and so SDL's display, stays
  the outer display's size (678×466) while the window is 951×669 points. SDL
  builds its desktop display mode from it and snaps its fullscreen window back to
  that mode whenever the app returns to the foreground, so the game ended up in a
  corner of the screen, and the footer buttons of the Options and pause menus
  (BACK, SELECT, DONE) could not be tapped. `scene_ios.m` makes
  `mainScreen.bounds` the scene's screen size once a scene is connected (the same
  size on other devices), and `ios/main_ios.c` waits for the scene before SDL
  reads the screen.

</details>

<details>
<summary>Folding and unfolding</summary>

Folding or unfolding the Duo while the game runs is handled too:

- folding disconnects a `UIScreen`, and SDL's `SDL_DisplayWatch` crashed in
  `UIKit_DelDisplay` handling it. The app only uses one display, so
  `rt_ios_create_window` removes SDL's screen connect/disconnect observers
  (`rt_ios_scene_ignore_screen_changes`);
- the window and the GL surface follow the scene (UIKit layout), but SDL's desktop
  display mode keeps its launch size and SDL snaps the fullscreen window back to it
  when the app returns to the foreground (the game ended up cropped on the outer
  display after being started on the inner one). `rt_ios_poll_event` calls
  `rt_ios_scene_resync`, which forces a layout pass whenever SDL's window size and
  its view's size differ, so SDL sends the real size again.

</details>

<details>
<summary>Portrait on the inner display, back taps and gyro on the Duo</summary>

Portrait on the Duo's inner display works like a two-screen console: the game takes
the top half of the screen and the touch controls the bottom half, with the same
buttons as in landscape.

- `Info.plist.in` allows portrait, but SDL only accepts it on a phone display whose
  short side is at least 500 points (the inner display: 669; other iPhones: 440 at
  most), through `SDL_HINT_ORIENTATIONS` kept up to date by `scene_ios.m` as the
  Duo folds and unfolds. `P2_PORTRAIT_SPLIT=0` turns the split off. The geometry request that
  keeps the app in landscape is a setting of the scene, not a one-off: made at a launch on the
  outer display, it stayed in force after unfolding and the inner display never rotated to
  portrait. `scene_ios.m` therefore asks again each time the display changes (log:
  `[ios] orientations demandées`). Upside-down portrait is not available: SDL drops it on every
  phone, and even when the view controller allows it (and `Info.plist` lists it), iOS refuses on
  this phone (`None of the requested orientations are supported by the view controller.
  Requested: portraitUpsideDown; Supported: portrait, landscapeLeft, landscapeRight`);
- in portrait, `apply_layout` (`scene_ios.m`, run from `rt_ios_scene_resync`) shrinks
  the SDL `UIWindow` to the top half (669×475) and puts a second `UIWindow` on the
  bottom half. `mainScreen.bounds` is the game's half too, so SDL and the engine see a
  landscape-shaped display of that size and the rotation reaches the engine as an
  ordinary resize event;
- the touch controls move into that second window (`rt_ios_scene_controls_view`).
  Their area has no top inset (it is the middle of the screen) and 20 pt on the
  sides; both sticks rest 5 % of the width further in than in landscape
  (`rt_touch_stick_rest`). Back taps and gyro aiming work in landscape and portrait on both
  displays. As on any iPhone, the interface orientation the scene reports says which device axis
  is horizontal on the screen; gravity is never used for that (lying on one side, it points along
  the screen's side while the game stays in landscape). The Duo only adds fixed offsets, taken
  from recordings of a real Duo (`tools/backtap_replay.c` replays them):
  - on the outer display the sensors are laid out like any iPhone's;
  - on the inner display they are turned a quarter turn in the plane of the screen (held in
    landscape, gravity runs along y), so the samples are first turned back (`x' = -y, y' = x`)
    while the scene is that display (`rt_ios_scene_wide_display`, `rt_backtap_set_turn`,
    `rt_gyro_params.turn`). Landscape is then read as on `main`, and portrait with x to the
    right;
  - back-tap side: rotation about the screen's vertical axis (x in landscape, y in portrait),
    the push along the horizontal one for edge taps, and the in-plane rotation; the light-tap
    (gyroscope) path looks at the same vertical axis;
  - gyro: yaw follows the real vertical (the only use of gravity; the screen's vertical axis
    when lying on the side) and pitch is the rotation about the horizontal axis;
  - the physical sign gives the opposite portal on a Duo (model `iPhone19,4`, logged at startup
    as `[ios] modèle …`), so the app mirrors left and right by itself
    (`rt_backtap_params.mirror`, set in `backtap_ios.m`; other iPhones are unchanged). It is
    independent of the "Swap left and right" setting, which still flips the result once more
    on any device. The sensor log (`P2_BACKTAP_LOG=1`) helps if a side is still off;
- the app follows the orientation iOS gives the scene at launch (it knows how the phone is
  held, including the Duo's inner display). On the inner display it keeps that choice:
  landscape, or portrait split in two; the game window is set to the game's half
  (`rt_ios_scene_adopt` calls `apply_layout`) before the engine creates its surface, so the
  engine starts at the right size (669x475 in portrait). On other phones the app is
  landscape-only: the scene is asked for landscape on connect, and `rt_ios_scene_wait` waits
  for it, since a portrait surface left the game in a corner. The app never reads
  `UIDevice.orientation` (the body's orientation, not the inner display's: held in the
  Duo's wide position it says portrait, which rotated the game when a level loaded) and
  never asks for portrait itself.

</details>

<details>
<summary>Mouse coordinates, on-screen keyboard and safe area</summary>

Two more Duo details:

- the engine runs fullscreen at the desktop display mode SDL gave it at launch and
  does not follow later window resizes, so when the window no longer has that size
  (the top half in portrait, or an inner display opened after a launch on the outer
  one) its mouse coordinates were off by the ratio: taps on the menus landed beside
  the buttons. `rt_ios_poll_event`, `rt_ios_get_mouse_state` and
  `rt_ios_warp_mouse_in_window` (`sdl_ios.m`) now scale by desktop mode ÷ window
  size (1 when they match, so other devices are unchanged);

- the on-screen keyboard is off (`SDL_HINT_ENABLE_SCREEN_KEYBOARD=0`;
  `P2_SCREEN_KEYBOARD=1` brings it back). The engine asks for text input and SDL
  then raised the keyboard, which nothing in the touch controls can dismiss: after
  starting the app folded and unfolding it, it covered the bottom half of the game.
  A hardware keyboard still types in the console: while a real hardware keyboard
  is attached (tracked through `GCKeyboard` notifications, with a short UIKit-key
  fallback for keyboards that do not appear in `GCKeyboard`), `runtime/ios/sdl_ios.m`
  makes a small `UITextField` first responder on the game window only (empty
  `inputView`, so no on-screen keyboard) and resigns and removes it when the
  keyboard goes away. Text comes from `insertText:` and, because UIKit does not
  consistently call it for hardware keys, from printable `press.key.characters`;
  both paths reject C0/C1 controls, DEL, private-use values and `UIKeyInput`
  special-key constants, and suppress text while Command or Control is held.
  Arrows, Escape, Home/End, Page Up/Down and function keys still arrive as key
  events (SDL's own `GCKeyboard` handler, or `SDL_SendKeyboardKey` when SDL has
  no `GCKeyboard`);
- a mouse or trackpad needs `UIApplicationSupportsIndirectInputEvents` in
  `Info.plist`, otherwise iOS turns it into touches and SDL ignores its
  `GCMouse` events. With that key, SDL 2.30.9 tracks `GCMouse` and answers
  `prefersPointerLocked` from its `GCMouse` relative mode. The guest engine does
  not enable relative mouse mode on iOS, so `sdl_ios.m` requests it on the
  transitions into and out of gameplay, through the same `sdl_input.c` entry
  point as the game's `SDL_SetRelativeMouseMode` calls (which still records the
  request for `runtime/native_plugin.c`'s mouse release/restore). Only
  transitions call SDL, so a console, pause menu, plugin or engine release is
  not undone by a stale iOS cache. UIKit sometimes ignores the first pointer
  lock update (notably while a map is loading), so while gameplay wants the
  lock `sdl_ios.m` asks the view controller to re-evaluate it every 500 ms until
  `pointerLockState.isLocked` is true. The view controller's
  `prefersPointerLocked` is overridden to answer from that gameplay request
  (SDL's own answer follows `SDL_GCMouseRelativeMode()`, which can disagree
  after the engine's own relative-mode calls); `touch_controls.m` has no hover
  motion or click fallback.
  `sdl_ios.m` installs a `GCMouse` motion handler during gameplay because SDL
  2.30.9's handler truncates trackpad deltas and uses `SDL_GetMouseFocus()`;
  the main thread publishes the gameplay state and game window through atomics,
  so the handler queue never reads game state unsafely. In gameplay the touch
  overlay hides the system pointer with `hiddenPointerStyle`; in menus its
  `hitTest:` returns nil so SDL's view handles absolute pointer motion and
  clicks. UIKit only honors pointer lock in a full-screen scene;
  `UIRequiresFullScreen` was removed because on iPadOS 26+ its compatibility
  mode puts the scene in a scaled, resizable window instead of a full-screen
  scene (and iPadOS 27 ignores the key anyway). The game follows scene resizes
  and launches full screen.
- `apply_layout` always sets the game window to the scene's size (or the top half in
  portrait). UIKit does not always resize it itself: started folded and then
  unfolded, the game stayed in a corner at the outer display's size.

The touch controls log the safe-area insets the device reports (`[ios] zone sûre
…`). The simulator's Duo reports 0 on the sides and top and 34 pt at the bottom
on the inner display, and 84 pt on the right of the outer display (the camera).

</details>

## Metal renderer (default)

The app renders through the native Direct3D 9 path of
[d3d9-bridge.md](d3d9-bridge.md): `shaderapivk.so` → bridge → libd3d9metal →
Metal. It is about 20–25 % faster than OpenGL on an iPhone 15 Pro Max
([measurements](../STATUS.md#measurements)) and fixes OpenGL's too-dark image.

It is the default when the app is built with the library and the GPU supports BC
textures; otherwise the app uses gl4es. To choose: Settings > the game >
Renderer, or `P2_RENDERER=opengl` or `=d3d9` in `tools/ios_device.sh run`.
`Documents/game.log` then shows `[ios] renderer: Metal (...)`,
`d3d9: libd3d9metal (linked in) ready` and `[ios] Metal view: ...`.

`./setup.sh --ios` builds the library when Rust 1.99+ from rustup is installed
(Homebrew's `rust` has no iOS target). It comes from a
[fork of mtld3d](https://github.com/kanapitsas/mtld3d/tree/feat/native-host)
(branch `feat/native-host`), pinned by `MTLD3D_FORK_REV` in
`deps/mtld3d-native`, since upstream mtld3d has no iOS build. By hand:

```sh
# in the mtld3d checkout (branch feat/native-host), once per mtld3d change:
make native-ios PROFILE=production        # native/target/aarch64-apple-ios/production/libd3d9metal.a
# here: gameprep must have kept shaderapivk.so
python3 tools/build_ios.py --target device --release \
    --d3d9metal ../mtld3d/native/target/aarch64-apple-ios/production/libd3d9metal.a
tools/ios_device.sh install
tools/ios_device.sh prep                  # the app's module layout includes shaderapivk.so now
```

`"d3d9metal_ios": {"device": "/path/to/libd3d9metal.a"}` in
`config/local.json` replaces `--d3d9metal`.

- **Linking**: static (`RT_D3D9METAL_STATIC` in `runtime/d3d9.c`), since iOS
  does not `dlopen` a dylib outside the signed app. Without the library the app
  is OpenGL only.
- **Device check** (`runtime/ios/metal_ios.m`): Source's textures are DXT, and
  mtld3d creates BC textures with no CPU fallback. A GPU whose
  `supportsBCTextureCompression` is false stays on OpenGL, with a log line.
- **Resolution**: the Metal view takes the app's render scale, like the GL
  view, so the drawable is the game's back buffer size and mtld3d does not
  resample.
- **Frame counting**: the FPS counter and back taps count frames on `Present`
  (`rt_d3d9_on_present`).
- **Cache**: shaders and pipelines go to `Library/Caches/d3d9metal`
  (`P2_D3D9_CACHE` moves it). Memory caps are the same `MTLD3D_CONFIG` defaults
  as on macOS.
- **Simulator**: not available, since the iOS Simulator SDK has no MetalFX,
  which mtld3d links.
- **Testing the library alone**: `make d3d9metal-check
  D3D9METAL_A=…/libd3d9metal.a`, with the macOS build of the library; the same
  source links against the iOS library.

### Upscaling (MetalFX)

Settings > Upscaling makes mtld3d render the scene at 75 % (Quality) or 50 %
(Performance) of the game's back buffer, then enlarge it with the MetalFX
spatial scaler. A texture LOD bias keeps the detail of textures
(`render.lodBias`, on by default). The interface is scaled with the world. It
has not been measured on the phone yet.

It multiplies on top of Resolution. On an iPhone 15 Pro Max:

| Resolution | Upscaling | Rendered | Upscaled to |
|---|---|---|---|
| ×2 | Quality | 1398×645 | 1864×860, then stretched by the display to 2796×1290 |
| Native | Quality | 2097×968 (about the pixel count of ×2.25) | the full native image |

The setting (`P2_IOS_UPSCALE`) puts `render.scale=0.75` or `0.5` in
`MTLD3D_CONFIG`; a `render.scale` you set there yourself comes later and wins.
The log says `[ios] MetalFX : rendu à 75 % du tampon arrière` when it is active,
and `[ios] MetalFX : agrandissement … ignoré` with OpenGL, which ignores it.

## OpenGL renderer (fallback)

togl (D3D9 → OpenGL 2.1) → `runtime/gl.c` → `runtime/ios/gl_ios.m` → gl4es
(static, `ios/deps/gl4es-ios.patch`) → OpenGL ES 3 (OpenGLES.framework).

- `runtime/ios/essl3.c` rewrites every GLSL ES 1.00 shader emitted by gl4es as
  ES 3.00: sRGB emulation (decode per texture unit, encode per output),
  texture borders, and BGRA color swizzling for the `vN` attributes.
- `runtime/ios/srgb.c` tracks sRGB/border state between togl and gl4es and sets
  the uniforms before each draw.
- `gl_ios.m`, at the gl4es → ES boundary: ES 3 sized formats, 16-bit textures
  as half floats, unsynchronized `glBufferSubData` writes
  (`glMapBufferRange` + `GL_MAP_UNSYNCHRONIZED_BIT`).

## Leaving the app

When the app stops being active (app switcher, home gesture, Control Center,
incoming call, screen locked), the game pauses at its next frame and resumes
where it was.

| Variable | Default | Purpose |
|---|---|---|
| `P2_IOS_BACKGROUND_PAUSE` | 1 | `0`: no pause at all (the old behavior) |
| `P2_IOS_BACKGROUND_AUDIO` | 1 | `0`: the pause leaves the OpenAL context alone |

<details>
<summary>How the pause works, and how to check it on a phone</summary>

`runtime/ios/lifecycle_ios.m` stops the main thread, which is the game's, in
`SDL_PollEvent`. It finishes pending OpenGL ES work (`glFinish`; iOS kills an
app that uses the GPU through OpenGL ES in the background, and refuses Metal
submissions), suspends and detaches the OpenAL context, then waits, serving
UIKit's run loop, until the app is active again
(`UIApplicationDidBecomeActive`).

Other game threads keep running (the guest lock is released while it waits). The
touch overlay treats the pause like a menu (held fingers released, no input
sent) and the back-tap sensors stop at once. A frame presented by another
thread while in the background is dropped without any OpenGL call. Log lines:
`[ios] app inactive : jeu en pause`, `[ios] app en arrière-plan`,
`[ios] app active : reprise après N s`.

To check on the phone, with the Log setting on, in game:

1. open the app switcher and come back;
2. go to the home screen, wait 30 s, reopen;
3. pull down Control Center over the game, then dismiss it;
4. lock the screen and unlock.

Each time the game must come back where it was (a restart means iOS killed it),
with sound, and `game.log` must show the pause and resume lines. Also try during
a level load, and once with the OpenGL renderer.

</details>

## Performance

60 fps by default, steady on an iPhone 15 Pro Max. `P2_IOS_MAX_FPS=120`
requests 120 Hz; the frame rate then lands between 60 and 120, since the
ProMotion display shows a frame taking more than 8.3 ms at 60. The GPU is the
bottleneck, so the render scale is ×2 by default.

`tools/ios_bench.py` measures a scene (`--renderer d3d9` for Metal). Metal
against OpenGL and the OpenGL optimisation history:
[STATUS.md](../STATUS.md#measurements).

## Diagnostics

`P2_FRAME_LOG`, `P2_GATE_TIMING`, `P2_TRACE_*`, `P2_NATIVE_<NAME>=0`,
`P2_GL_STREAM_UNSYNC=0` and the other runtime variables work as
[on the Mac](usage.md#diagnostics). These are specific to iOS:

| Variable | Effect |
|---|---|
| `P2_LOG_FILE=Documents/game.log` | log file (relative to the container) |
| `P2_PROFILE_DELAY=60`, `P2_PROFILE_RAW=1` | built-in profiler (with `P2_FRAME_LOG=1`); with `RAW`, `tools/ios_symbolize.py` resolves driver functions using the device's symbols (Xcode, iOS DeviceSupport) |
| `P2_TOUCH_CONTROLS=0/1` | touch controls disabled / always shown |
| `P2_TOUCH_ACCEL_LOW=300`, `_HIGH=1500`, `_SMOOTH=0.5`, `_LOG=1` | trackpad acceleration: gain of 1 below `_LOW` pt/s, ramping up to the `P2_TOUCH_ACCEL` multiplier at `_HIGH` pt/s; speed is smoothed (weight `_SMOOTH`); `P2_TOUCH_ACCEL=1` disables it, `_LOG` logs speed and gain |
| `P2_BACKTAP=0` | disables back taps (enabled by default if the sensor exists; see [Back taps](#back-taps)) |
| `P2_BACKTAP_LOG=1` | logs every candidate (from half the thresholds) and the background noise every 5 s |
| `P2_IOS_RENDER_SCALE=1/2/native` | render scale (points → pixels); `tools/ios_bench.py` compares antialiasing × scale (`--renderer opengl` by default, `--renderer d3d9` for Metal) |
| `P2_IOS_NO_PRESENT=1` | frames rendered but never presented, so the display cap does not limit the measured rate (OpenGL only; Metal holds presents to `P2_IOS_MAX_FPS`) |
| `P2_IOS_AUTOEXEC="cmd; convar=value; pause 5; …"` | console commands, convar settings and pauses (seconds) run in order once the menu is gone, starting 5 s later |
| `P2_IOS_BGRA=0`, `P2_IOS_SRGB=0` | OpenGL: disable the BGRA fast path or the sRGB emulation |
| `P2_FONT_DIRS=<dir>:<dir>` | font directories indexed by the minimal fontconfig (default `/System/Library/Fonts`) |
| `P2_FONT_LOG=1` | logs every font match (by default only the first request per family) |

<details>
<summary>Debug build only</summary>

These OpenGL diagnostics need a build made with `P2_IOS_GL_DEBUG=1` or
`tools/build_ios.py --debug`.

| Variable | Effect |
|---|---|
| `P2_IOS_SHADER_DUMP=<directory>` | converted shaders |
| `P2_IOS_DRAW_LOG=<frame>` | draws for one frame |
| `P2_IOS_GL_TRACE=1` | logs each distinct texture upload combination once (function, target, level, formats, GL error) and traces shader compilation and program linking |
| `P2_IOS_PROBE_FRAMES=1` | every 120 frames, reads a few pixels of the system framebuffer before presenting (all black = nothing drawn) |
| `P2_IOS_DEBUG_UV=1` | every fragment shader that receives `oT0` shows `fract(oT0.xy)` instead (texture coordinate check) |
| `P2_IOS_SKIP_DRAWS=<n>` or `<a>-<b>` | skips draw n (or a up to b, excluded) of every frame, counted as in `P2_IOS_DRAW_LOG` |
| `P2_IOS_SKIP_PROGRAMS=45,802` | skips every draw made with these GL program ids |
| `P2_IOS_PROGRAM_DUMP=<directory>` | writes the shader sources of the programs described by `P2_IOS_DRAW_LOG` |
| `P2_IOS_SRGB_TRACE=1` | sRGB and border-state statistics every 2 000 draws |

</details>

<details>
<summary>Simulator only (no finger on the screen)</summary>

| Variable | Effect |
|---|---|
| `P2_TOUCH_TEST_CLICK=s,x,y` | left click at (x, y) points, s seconds after the first menu |
| `P2_TOUCH_TEST_MOVE=f,s` + `_SECONDS`, `_DELAY`, `_ANGLE`, `P2_TOUCH_TEST_WASD` | forced deflections of the movement stick |

</details>

Game console: `-condebug` writes it to
`Documents/portal2-userdata/portal2/console.log` (Half-Life 2: under
`Documents/hl2-userdata/`).

## iOS-specific pitfalls

- The ES linker rejects a program whose fragment shader reads an output
  that the vertex shader does not write (desktop GL accepts it):
  the skipped draws broke the view through portals and froze the
  Options menu. `essl3.c` initializes these outputs.
- Case-sensitive file system: the engine writes and reads in
  lowercase (`portal2/save/…`); `runtime/paths.c` and
  `runtime/ios/case_path.c` recover the actual case.
- SDL never sees the game "capture" the mouse: the menu/gameplay state comes from the
  engine (`IEngineVGui::IsGameUIVisible`, `runtime/ios/game_state.c`).
- Touch controls: a UIKit view placed on top of the window, made of fixed
  layers (one `CAShapeLayer` per stick and button, a small bitmap for the FPS
  counter) moved without animation and flushed once per run-loop pass (SDL's
  loop never commits UIKit transactions).
