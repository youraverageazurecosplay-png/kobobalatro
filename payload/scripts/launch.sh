#!/bin/sh
# Balatro launcher for Kobo Libra 2 (N418). Runs from NickelMenu.
BASE=/mnt/onboard/.adds/balatro
cd "$BASE" || exit 1
exec >"$BASE/log.txt" 2>&1
echo "== Balatro launch $(date) =="

# Runtime contract: runtime/bin/love (LOVE 11.x, ARM, with GLES2/GL + SDL2 'offscreen'),
# runtime/bin/fbink (FBInk CLI), runtime/lib/* (shared libs), optional runtime/env.sh
if [ ! -x "$BASE/runtime/bin/love" ] && [ ! -f "$BASE/runtime/bin/love" ]; then
  echo "runtime/bin/love missing - see README.md"; exit 1
fi
[ -f "$BASE/runtime/bin/fbink" ] || { echo "runtime/bin/fbink missing"; exit 1; }

export LD_LIBRARY_PATH="$BASE/runtime/lib:$LD_LIBRARY_PATH"
export HOME="$BASE/home"; mkdir -p "$HOME"          # LOVE save dir lives here (survives updates)
export XDG_DATA_HOME="$HOME/.local/share"
export SDL_VIDEODRIVER="${SDL_VIDEODRIVER:-offscreen}"
export LOVE_GRAPHICS_USE_OPENGLES="${LOVE_GRAPHICS_USE_OPENGLES:-1}"
[ -f "$BASE/runtime/env.sh" ] && . "$BASE/runtime/env.sh"   # Mesa/EGL tuning goes here

# Free RAM and the panel: stop Nickel and friends (same set KOReader stops)
killall -q -TERM nickel hindenburg sickel fickel adobehost foxitpdf iink \
        dhcpcd-dbus dhcpcd fmon 2>/dev/null
sleep 1
sync
echo 3 > /proc/sys/vm/drop_caches 2>/dev/null

# Clear ghosting from Nickel's last screen with a full flash
"$BASE/runtime/bin/fbink" -q -c -f 2>/dev/null

chmod +x "$BASE/runtime/bin/"* 2>/dev/null
"$BASE/runtime/bin/love" "$BASE/game"
rc=$?
echo "love exited with $rc"

"$BASE/runtime/bin/fbink" -q -c -f 2>/dev/null
sync
# Nickel can't be restarted cleanly from here; a reboot is the safe way back.
reboot
