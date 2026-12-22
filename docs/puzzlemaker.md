# Puzzle Maker on macOS

Portal 2's Puzzle Maker needs the game's map compilers (VBSP, VVIS and VRAD) to
build a chamber. They are recompiled like the game, as an option: about ten more
minutes of build and 220 MB in the app. Without them the editor opens, but Build
and Play cannot compile the chamber.

## Install

Turn on the Puzzle Maker switch in the Build step of the Natif Installer, or run:

```sh
./setup.sh --puzzle-maker
```

If the Linux depot has no `vbsp_linux`, or the compilers do not build, the game
is still installed without them.

> [!IMPORTANT]
> Running `./setup.sh` again without `--puzzle-maker` makes an app without the
> compilers. Pass the option each time.

Your chambers and saves stay in their existing folders; nothing is migrated or
deleted. The compilers contain Valve's code, like the game binary: keep them
private.

By hand, with your own Linux depot and game files:

```sh
python3 tools/gameprep.py --game portal2
python3 tools/build_game.py --game portal2 --release
python3 tools/build_puzzlemaker.py
python3 tools/make_app.py --game portal2
```

## How it works

**Exporting the chamber.** The Linux filesystem rejects absolute writes outside
its mounted search paths before calling `fopen`, so creating a writable SDK
folder is not enough. App packaging, the app launcher and `run_game.py`
regenerate the user-data copy of `portal2/gameinfo.txt` from the Steam file and
add an `SDKCONTENT` search path. Its custom path ID keeps the priority of GAME
assets unchanged. The usual overlay redirects exported VMF and BSP files to the
user data.

**Running the compilers.** The app holds one native host,
`Contents/MacOS/portal2-map-compiler`, and its images in
`Contents/Resources/map-compiler/prep`. The game's child launches of
`vbsp_linux`, `vvis_linux` and `vrad_linux` are intercepted and run that host
with the same arguments, pipes and user data.

- VBSP has a separate layout, because its ET_EXEC address range overlaps the
  game's libraries. VVIS and VRAD use their `launchable_dll_1` interfaces in
  that host.
- ELF COPY relocations are applied after loading all images and imported
  objects, before constructors run.
- The host starts its mmap area at `0x30000000` to leave room for its static
  segments.

**Noticing the end.** The runtime defers the host's SIGCHLD until the guest next
polls, calls the registered guest handler and restores the CPU registers. The
game's handler reaps the compiler and records its exit status. The end of a
process also invalidates the parent's overlay lookups, since files were written
outside it.

## Diagnostics

- Compiler launches print `[map-compiler]` lines in the log.
- `P2_TRACE_FILES=preview.vmf` traces the file's opens. It cannot show a write
  that the guest filesystem rejects before `fopen`.
- When running from the repository, the host is found next to `portal2-native`,
  with images in `build/tools/vbsp/prep`. `P2_MAP_COMPILER` and
  `P2_MAP_COMPILER_IMAGES` override these paths.
