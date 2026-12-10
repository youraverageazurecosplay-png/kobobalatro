#!/bin/sh
# Balatro -> Kobo Libra 2 (N418) installer.
# Works from a PC (Kobo mounted over USB) or on the device itself (via SSH/telnet).
#   ./install.sh [/path/to/kobo/mount] [--force] [--no-runtime]
set -eu
export COPYFILE_DISABLE=1   # macOS: stop cp/tar adding ._ files on the FAT volume

HERE=$(cd "$(dirname "$0")" && pwd)
PAYLOAD="$HERE/payload"
WANT_MODEL="N418"            # Libra 2
WANT_FW="4.38.23852"
FORCE=0; NORUNTIME=0; TARGET=""

for a in "$@"; do
  case "$a" in
    --force) FORCE=1 ;;
    --no-runtime) NORUNTIME=1 ;;
    -h|--help) sed -n '2,5p' "$0"; exit 0 ;;
    *) TARGET="$a" ;;
  esac
done

say()  { printf '%s\n' "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }

# ---- 1. find the Kobo ---------------------------------------------------
if [ -z "$TARGET" ]; then
  for c in /mnt/onboard /Volumes/KOBOeReader "/media/$USER/KOBOeReader" \
           "/run/media/$USER/KOBOeReader" /media/KOBOeReader; do
    [ -d "$c/.kobo" ] && { TARGET="$c"; break; }
  done
fi
[ -n "$TARGET" ] || die "Kobo not found. Plug it in (USB, 'Connect') or pass the mount path."
[ -d "$TARGET/.kobo" ] || die "$TARGET is not a Kobo volume (no .kobo directory)."
say "Kobo volume: $TARGET"

# ---- 2. verify model + firmware ----------------------------------------
VF="$TARGET/.kobo/version"
if [ -f "$VF" ]; then
  SERIAL=$(cut -d, -f1 "$VF"); FW=$(cut -d, -f3 "$VF")
  say "Serial: $SERIAL   Firmware: $FW"
  case "$SERIAL" in "$WANT_MODEL"*) ;; *)
    [ $FORCE -eq 1 ] || die "This is not a Libra 2 ($WANT_MODEL). Use --force to override." ;;
  esac
  [ "$FW" = "$WANT_FW" ] || warn "Firmware is $FW (tested target: $WANT_FW)."
else
  [ $FORCE -eq 1 ] || die "Cannot read $VF. Use --force to skip checks."
fi

# ---- 3. NickelMenu ------------------------------------------------------
NM="$TARGET/.adds/nm"
[ -d "$NM" ] || die "NickelMenu not found ($NM). Install NickelMenu first."

# ---- 4. runtime present? ------------------------------------------------
if [ $NORUNTIME -eq 0 ]; then
  [ -f "$PAYLOAD/runtime/bin/love" ]  || die "payload/runtime/bin/love missing. See README.md section 'The runtime', or use --no-runtime to install only the game."
  [ -f "$PAYLOAD/runtime/bin/fbink" ] || die "payload/runtime/bin/fbink missing. See README.md."
fi

# ---- 5. free space (KiB) ------------------------------------------------
NEED=$(du -sk "$PAYLOAD" | cut -f1)
HAVE=$(df -k "$TARGET" | awk 'NR==2{print $4}')
[ "$HAVE" -gt $((NEED + 51200)) ] || die "Not enough space: need ~$((NEED/1024)) MiB, have $((HAVE/1024)) MiB."

# ---- 6. install ---------------------------------------------------------
DEST="$TARGET/.adds/balatro"
say "Installing to $DEST ..."
mkdir -p "$DEST"
# Keep saves/profile across reinstalls: only replace code + runtime
rm -rf "$DEST/game"
cp -R "$PAYLOAD/game" "$DEST/game"
cp "$PAYLOAD/scripts/launch.sh" "$DEST/launch.sh"
if [ $NORUNTIME -eq 0 ]; then
  rm -rf "$DEST/runtime"
  cp -R "$PAYLOAD/runtime" "$DEST/runtime"
else
  mkdir -p "$DEST/runtime/bin" "$DEST/runtime/lib"
fi
chmod +x "$DEST/launch.sh" "$DEST/runtime/bin/"* 2>/dev/null || true   # no-op on FAT, harmless

# uninstaller
cat > "$DEST/uninstall.sh" <<'UEOF'
#!/bin/sh
# Removes Balatro from the Kobo. Pass --purge to also delete save data.
D=$(cd "$(dirname "$0")" && pwd)
rm -f "$D/../nm/balatro"
if [ "${1:-}" = "--purge" ]; then rm -rf "$D"; else rm -rf "$D/game" "$D/runtime" "$D/launch.sh" "$D/log.txt"; fi
echo "Balatro removed."
UEOF
chmod +x "$DEST/uninstall.sh" 2>/dev/null || true

# NickelMenu entry
cat > "$NM/balatro" <<'NEOF'
menu_item :main :Balatro :cmd_spawn :quiet:/bin/sh /mnt/onboard/.adds/balatro/launch.sh
NEOF

sync
say ""
say "Done. Eject the Kobo safely (Nickel will rescan). 'Balatro' appears in the main menu."
say "If it fails to start, read $DEST/log.txt. Press the power button to quit the game."
