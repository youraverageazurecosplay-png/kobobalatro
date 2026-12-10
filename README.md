# Balatro for Kobo Libra 2 (N418, FW 4.38.23852, NickelMenu)

## What is in here
- `payload/game/`   your Balatro 1.0.1o (Steam macOS build, Mac binaries removed) + the e-ink patch layer in `game/kobo/`
- `payload/scripts/launch.sh`  stops Nickel, flashes the panel, runs LOVE, reboots back to Nickel on exit
- `install.sh`      checks model/firmware/NickelMenu/free space, copies everything, adds the NickelMenu entry
- `payload/runtime/` **empty: you must supply it (see below)**

## Status: untested on hardware
`install.sh` was dry-run against a simulated Kobo volume. The Lua patch layer and launcher were
written without a Lua interpreter or a Kobo available, so nothing has been executed on a device.
Expect to debug using `/mnt/onboard/.adds/balatro/log.txt`.

## The runtime (the hard part): `./build.sh`
`./build.sh` (or `./build.sh docker`) cross-compiles the whole runtime into `payload/runtime/` (1-3 h, ~15 GB).
Then run `./install.sh`. Details below.
**macOS:** use `./build.sh docker` (Docker Desktop). Recommended: `./build.sh docker`, with Docker Desktop's disk image moved to your external drive (Settings > Resources > Disk image location). Fallback: `./build.sh docker "/Volumes/Apps/App Building"` (case-sensitive sparsebundle; slower and less reliable).

Balatro needs OpenGL shaders for every card, and the Libra 2 has no GL stack. You need a LOVE 11.x
ARM build that renders in software (e.g. Mesa) into an offscreen SDL2 surface; the patch layer then
captures each settled frame, converts to greyscale, rotates it and pushes it with FBInk.
No such build is shipped here. Expect slow frames on the 1 GHz CPU; that is why the game only
renders when something changes.

## Install
    ./install.sh                 # auto-detects the mounted Kobo
    ./install.sh /path/to/mount  # or give the path
    ./install.sh --no-runtime    # game files only
Then eject; "Balatro" appears in the NickelMenu main menu. Power button quits the game.
Uninstall: `sh /mnt/onboard/.adds/balatro/uninstall.sh [--purge]`.

## Anti-ghosting design (kobo/patch.lua, kobo/backend.lua)
1. Movement is snapped (no spring physics), event delays are zeroed, text pop-in/float/bump removed,
   screenshake/juice/CRT/shadows off, game speed 4x.
2. Only settled frames are shown (0.30 s after the last input/event), plus a progress frame every
   2 s during long scoring cascades. Idle frames are not even drawn.
3. GL16 waveform only (never A2/DU) and a full black/white flash every 6 settled frames or when
   the game state changes. Tune in `kobo/config.lua`.

## Things to verify on the device
- FBInk flags (`-g file=...`, `-W GL16`, `-f`, `-c`) are from memory: check `fbink --help`.
- NickelMenu line syntax in `.adds/nm/balatro` against the NickelMenu README.
- Touch axes: if taps land mirrored, set `BAL_TOUCH_SWAP=1`, `BAL_TOUCH_MIRX=1` or `BAL_TOUCH_MIRY=1`
  (e.g. in `runtime/env.sh`). Orientation: `BAL_ROTATE=cw|ccw`.

## Alternative: build the runtime on GitHub (nothing on your Mac)
Push this folder to a GitHub repo (`payload/game` is git-ignored), open Actions > build-runtime > Run workflow,
download the `kobo-runtime` artifact, unzip `runtime.zip` so you get `payload/runtime/`, then run `./install.sh`.
