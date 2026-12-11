#!/usr/bin/env bash
# build.sh - builds the Kobo runtime that install.sh needs, into payload/runtime/:
#   bin/love  bin/fbink  lib/*  lib/dri/swrast_dri.so  env.sh
#
# Cross-compiles for the Kobo (ARMv7 hard-float, old glibc) with koxtoolchain, then builds:
#   zlib, libogg, libvorbis, mpg123, libmodplug, libtheora, freetype, openal-soft (null backend),
#   LuaJIT, libdrm, expat, Mesa (software GLES/EGL), SDL2 (offscreen video), LOVE 11.5, FBInk.
#
# Usage:   ./build.sh            build on a Debian/Ubuntu x86_64 host (needs sudo for apt)
#          ./build.sh docker [FOLDER]   same, inside a debian:12 amd64 container (macOS: use this).
#                                FOLDER (optional) = where the build lives, e.g. an external volume.
#                                Reset: docker volume rm balatro-kobo-build, or delete the sparsebundle.
#          ./build.sh clean      remove build dir (keeps the toolchain)
# Resumable: finished steps are stamped in build/.stamps. Delete a stamp to redo a step.
# Needs ~15 GB disk, internet, and 1-3 hours (the toolchain alone is ~1 h).
# UNTESTED on real hardware: Mesa/SDL-offscreen are the likeliest places to need tweaks.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
cd "$HERE"

# ---------------------------------------------------------------- versions
ZLIB_V=1.3.1;       OGG_V=1.3.5;      VORBIS_V=1.3.7;   MPG123_V=1.32.9
MODPLUG_V=0.8.8.5;  THEORA_V=1.1.1;   FREETYPE_V=2.13.2; OPENAL_V=1.23.1
EXPAT_V=2.6.2;      LIBDRM_V=2.4.120; MESA_V=22.3.7;    SDL_V=2.30.9
LOVE_V=11.5;        LUAJIT_REF=v2.1

HOST=arm-kobo-linux-gnueabihf
TC=${TC:-$HOME/x-tools/$HOST}
SYSROOT=$TC/$HOST/sysroot
B=${BUILD_DIR:-$HERE/build}
SRC=$B/src; OBJ=$B/obj; PFX=$B/prefix; STAMPS=$B/.stamps; LOGS=${LOG_DIR:-$HERE/logs}
OUT=$HERE/payload/runtime
JOBS=${JOBS:-$(nproc)}

find_tc() { # locate an arm-kobo-linux-gnueabihf toolchain anywhere under $HOME; sets TC and SYSROOT
  local g
  g=$(find "$HOME" -maxdepth 6 -type f -name "$HOST-gcc" 2>/dev/null | head -1)
  [ -n "$g" ] || return 1
  TC=$(dirname "$(dirname "$g")"); SYSROOT=$TC/$HOST/sysroot
  chmod -R u+rwX "$TC" 2>/dev/null || true
  chmod +x "$TC"/bin/* 2>/dev/null || true
}
log()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
retry() { # retry <n> cmd...   (network flakes inside emulated containers are common)
  local n=$1 i; shift
  for i in $(seq 1 "$n"); do "$@" && return 0; echo "retry $i/$n failed: $*" >&2; sleep 10; done
  return 1
}

# ---------------------------------------------------------------- docker / clean
if [ "${1:-}" = "docker" ]; then
  command -v docker >/dev/null || die "docker not found (install Docker Desktop)"
  # amd64 is forced: the toolchain and LuaJIT's host build need x86. On Apple Silicon this runs
  # under emulation (enable 'Use Rosetta' in Docker Desktop for speed).
  # The build must live on a CASE-SENSITIVE filesystem (macOS default is not; it breaks glibc).
  #   ./build.sh docker                       -> inside a Docker volume (Docker's own disk image)
  #   ./build.sh docker "/Volumes/Apps/App Building"
  #       -> inside a case-sensitive APFS sparsebundle created in that folder (grows as needed,
  #          max 25 GB, detached automatically afterwards)
  MOUNT=(-v balatro-kobo-build:/home/builder)
  if [ -n "${2:-}" ]; then
    die "A folder argument is no longer supported: building on a Mac-mounted folder or disk image produced files full of NUL bytes (corrupt scripts, empty logs). Use './build.sh docker' and move Docker Desktop's disk image to the external drive instead (Settings > Resources > Disk image location)."
  fi
  docker run --rm -it --platform linux/amd64 \
    -v "$HERE":/work "${MOUNT[@]}" \
    -e BUILD_DIR=/home/builder/kb -w /work debian:12 bash -c '
    set -e
    apt-get update -qq && apt-get install -y -qq sudo >/dev/null
    id builder >/dev/null 2>&1 || useradd -m -s /bin/bash builder
    echo "builder ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/builder
    chown builder:builder /home/builder 2>/dev/null || true
    su builder -c "cd /work && ./build.sh"'
  exit $?
fi
if [ "${1:-}" = "clean" ]; then rm -rf "$B"; echo "build dir removed"; exit 0; fi
[ "$(id -u)" -ne 0 ] || die "do not run as root (crosstool-ng refuses). Use './build.sh docker' or a normal user."
[ "$(uname -m)" = x86_64 ] || die "x86_64 Linux host required (use './build.sh docker' elsewhere)."

mkdir -p "$SRC" "$OBJ" "$PFX" "$STAMPS" "$LOGS"

# The build dir must be a real Linux filesystem AND store data intact (NUL-filled files were seen on
# Mac-mounted disks). Test links, case-sensitivity, and that written data reads back identically.
( d=$B/.fscheck; rm -rf "$d"; mkdir -p "$d" && cd "$d" \
  && touch a && ln a b && ln -s a c && touch A && chmod 755 a && [ "$(ls | wc -l | tr -d ' ')" = 4 ] \
  && head -c 4194304 /dev/urandom > r && s1=$(sha1sum r | cut -d' ' -f1) && sync && sleep 2 \
  && s2=$(sha1sum r | cut -d' ' -f1) && [ "$s1" = "$s2" ] && [ "$(tr -d '\000' < r | wc -c)" -gt 4000000 ] \
  && printf '#!/bin/sh\necho hi\n' > t.sh && chmod +x t.sh && [ "$(./t.sh)" = hi ] \
  && cd / && rm -rf "$d" ) \
  || die "build dir $B failed the filesystem integrity check (links/case/data). Use './build.sh docker' with no folder argument."
echo "filesystem check ok ($B)"
step() { # step <name> <function>   (runs once, logs to build/logs/<name>.log, prints a heartbeat)
  local n=$1; shift
  if [ -f "$STAMPS/$n" ]; then echo "[skip] $n"; return; fi
  log "$n   (live log: $LOGS/$n.log)"
  rm -f "$LOGS/$n.log"
  ( set -euo pipefail; "$@" ) >> "$LOGS/$n.log" 2>&1 &
  local pid=$! t=0 last
  while kill -0 "$pid" 2>/dev/null; do
    sleep 5; t=$((t+5))
    if [ $((t % 30)) -eq 0 ]; then
      last=$(tail -c 2000 "$LOGS/$n.log" 2>/dev/null | tr -d '\000\r' | tail -n1 | cut -c1-90 || true)
      printf '   [%s, %dm] %s\n' "$(date +%H:%M)" $((t/60)) "$last"
    fi
  done
  if wait "$pid"; then touch "$STAMPS/$n"
  else
    # Copy readable logs next to this script so they survive on the Mac after the build disk detaches
    mkdir -p "$HERE/logs"
    # NOTE: never write to $LOGS/$n.log here (it can be the same file; '>' would truncate it first)
    tr -d '\000' < "$LOGS/$n.log" > "$HERE/logs/$n.clean.log" || true
    for f in $(find "$B" -maxdepth 7 -name build.log 2>/dev/null | head -3); do
      tr -d '\000' < "$f" | tail -400 > "$HERE/logs/ctng-$(basename "$(dirname "$f")")-build.log" || true
    done
    echo "---- last 60 lines of $n.log ----"; tr -d '\000' < "$LOGS/$n.log" | tail -60
    die "step '$n' failed. Readable logs copied to: $HERE/logs/  (send me $n.clean.log)"
  fi
}
fetch() { # fetch <url> [outname] [fallback-url...]   (tries each URL in turn)
  local f=$SRC/${2:-$(basename "$1")} u
  if [ ! -s "$f" ]; then
    local urls=("$1"); [ $# -gt 2 ] && urls+=("${@:3}")
    for u in "${urls[@]}"; do
      curl -fL --retry 3 -o "$f" "$u" && break
      rm -f "$f"
    done
    [ -s "$f" ] || return 1
  fi
  echo "$f"
}
unpack() { # unpack <archive> -> prints dir
  local d=$OBJ/$(basename "$1" | sed -E 's/\.(tar\.(gz|bz2|xz)|tgz)$//')
  [ -d "$d" ] || tar -xf "$1" -C "$OBJ"
  echo "$d"
}

# ---------------------------------------------------------------- 0. host packages
host_deps() {
  export DEBIAN_FRONTEND=noninteractive
  sudo -E apt-get update
  sudo -E apt-get install -y --no-install-recommends meson build-essential git curl ca-certificates pkg-config \
    gawk bison flex texinfo help2man libtool libtool-bin automake autoconf cmake ninja-build \
    unzip wget rsync python3 python3-dev python3-pip python3-mako python3-setuptools gperf \
    libncurses-dev libssl-dev gcc-multilib g++-multilib xz-utils bzip2 file patch
  meson --version >/dev/null 2>&1 \
    || python3 -m pip install --user --break-system-packages 'meson>=0.60' \
    || python3 -m pip install --user 'meson>=0.60'
}
# Never stamp this one: in docker mode the container is thrown away each run, so apt packages vanish
# while the stamped build dir persists.
rm -f "$STAMPS/host_deps"
step host_deps host_deps
export PATH="$HOME/.local/bin:$PATH"

# ---------------------------------------------------------------- 1. toolchain
toolchain() {
  find_tc && return 0
  mkdir -p "$B"
  git config --global http.version HTTP/1.1      # avoids GnuTLS "recv error -110" on flaky links
  git config --global http.postBuffer 524288000
  cd "$B"
  [ -d koxtoolchain ] || retry 5 git clone --depth 1 https://github.com/koreader/koxtoolchain.git
  cd koxtoolchain
  local i start
  for i in 1 2 3; do
    rm -rf build/CT-NG                            # a half-cloned ct-ng must not be reused
    start=$SECONDS
    ./gen-tc.sh kobo && return 0
    [ $((SECONDS - start)) -lt 600 ] || return 1  # only retry quick (network) failures
    echo "gen-tc.sh failed early (attempt $i/3), retrying..." >&2; sleep 15
  done
  return 1
}
step toolchain toolchain
find_tc || die "toolchain not found under $HOME after the toolchain step"
echo "toolchain: $TC"

export PATH="$TC/bin:$PFX/bin:$PATH"
export CC=$HOST-gcc CXX=$HOST-g++ AR=$HOST-ar RANLIB=$HOST-ranlib STRIP=$HOST-strip LD=$HOST-ld
ARCH_FLAGS="-march=armv7-a -mfpu=neon -mfloat-abi=hard"
export CFLAGS="-O2 -pipe $ARCH_FLAGS -I$PFX/include"
export CXXFLAGS="$CFLAGS"
export CPPFLAGS="-I$PFX/include"
export LDFLAGS="-L$PFX/lib -Wl,-rpath-link,$PFX/lib"
export PKG_CONFIG_LIBDIR="$PFX/lib/pkgconfig:$PFX/share/pkgconfig"
export PKG_CONFIG_PATH=""
export PKG_CONFIG_SYSROOT_DIR=""

autoconf_build() { # autoconf_build <srcdir> [configure args...]
  local d=$1; shift
  cd "$d"
  ./configure --host=$HOST --prefix="$PFX" --disable-static --enable-shared "$@"
  make -j"$JOBS" && make install
}

# ---------------------------------------------------------------- 2. libraries
b_zlib()    { d=$(unpack "$(fetch https://github.com/madler/zlib/releases/download/v$ZLIB_V/zlib-$ZLIB_V.tar.gz zlib-$ZLIB_V.tar.gz https://zlib.net/fossils/zlib-$ZLIB_V.tar.gz)"); cd "$d"
              CHOST=$HOST ./configure --prefix="$PFX"; make -j"$JOBS" && make install; }
b_ogg()     { d=$(unpack "$(fetch https://downloads.xiph.org/releases/ogg/libogg-$OGG_V.tar.xz)"); autoconf_build "$d"; }
b_vorbis()  { d=$(unpack "$(fetch https://downloads.xiph.org/releases/vorbis/libvorbis-$VORBIS_V.tar.xz)")
              autoconf_build "$d" --with-ogg="$PFX"; }
b_mpg123()  { d=$(unpack "$(fetch https://mpg123.de/download/mpg123-$MPG123_V.tar.bz2)")
              autoconf_build "$d" --with-cpu=generic_fpu --disable-components --enable-libmpg123 \
                --with-default-audio=dummy --disable-lfs-alias CFLAGS="$CFLAGS -D_GNU_SOURCE"; }   # old glibc math-finite.h needs lgamma_r declared
b_modplug() { d=$(unpack "$(fetch https://downloads.sourceforge.net/modplug-xmms/libmodplug-$MODPLUG_V.tar.gz)")
              autoconf_build "$d"; }
b_theora()  { d=$(unpack "$(fetch https://downloads.xiph.org/releases/theora/libtheora-$THEORA_V.tar.xz)")
              autoconf_build "$d" --with-ogg="$PFX" --with-vorbis="$PFX" --disable-examples \
                --disable-encode --disable-spec --disable-doc --disable-sdltest; }
b_freetype(){ d=$(unpack "$(fetch https://download.savannah.gnu.org/releases/freetype/freetype-$FREETYPE_V.tar.xz)")
              autoconf_build "$d" --with-harfbuzz=no --with-png=no --with-bzip2=no --with-brotli=no; }
b_openal()  { d=$(unpack "$(fetch https://github.com/kcat/openal-soft/archive/refs/tags/$OPENAL_V.tar.gz openal-soft-$OPENAL_V.tar.gz)")
              d=$OBJ/openal-soft-$OPENAL_V; [ -d "$d" ] || tar -xf "$SRC/openal-soft-$OPENAL_V.tar.gz" -C "$OBJ"
              cat > "$B/toolchain.cmake" <<EOF
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR arm)
set(CMAKE_C_COMPILER $TC/bin/$HOST-gcc)
set(CMAKE_CXX_COMPILER $TC/bin/$HOST-g++)
set(CMAKE_FIND_ROOT_PATH $SYSROOT $PFX)
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_C_FLAGS "$ARCH_FLAGS")
set(CMAKE_CXX_FLAGS "$ARCH_FLAGS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS -D__STDC_CONSTANT_MACROS")   # old glibc: PRId64 etc. in C++
EOF
              cmake -S "$d" -B "$d/b" -G Ninja -DCMAKE_TOOLCHAIN_FILE="$B/toolchain.cmake" \
                -DCMAKE_INSTALL_PREFIX="$PFX" -DCMAKE_BUILD_TYPE=Release -DLIBTYPE=SHARED \
                -DALSOFT_UTILS=OFF -DALSOFT_EXAMPLES=OFF -DALSOFT_TESTS=OFF -DALSOFT_INSTALL_CONFIG=OFF \
                -DALSOFT_BACKEND_ALSA=OFF -DALSOFT_BACKEND_OSS=OFF -DALSOFT_BACKEND_PULSEAUDIO=OFF \
                -DALSOFT_BACKEND_PIPEWIRE=OFF -DALSOFT_BACKEND_JACK=OFF -DALSOFT_BACKEND_PORTAUDIO=OFF \
                -DALSOFT_BACKEND_SNDIO=OFF -DALSOFT_BACKEND_WAVE=OFF -DALSOFT_REQUIRE_NEON=OFF
              ninja -C "$d/b" install; }
b_luajit()  { [ -d "$OBJ/luajit" ] || retry 4 git clone --depth 1 -b $LUAJIT_REF https://github.com/LuaJIT/LuaJIT.git "$OBJ/luajit" \
                || retry 3 git clone --depth 1 https://luajit.org/git/luajit.git "$OBJ/luajit"
              cd "$OBJ/luajit"
              # the exported ARM CFLAGS/LDFLAGS must not reach LuaJIT's x86 host tools (minilua, buildvm)
              env -u CFLAGS -u CXXFLAGS -u CPPFLAGS -u LDFLAGS -u CC -u CXX \
                make -j"$JOBS" HOST_CC="gcc -m32" CROSS=$HOST- TARGET_SYS=Linux \
                TARGET_FLAGS="$ARCH_FLAGS" PREFIX="$PFX" amalg
              env -u CFLAGS -u CXXFLAGS -u CPPFLAGS -u LDFLAGS -u CC -u CXX \
                make install HOST_CC="gcc -m32" CROSS=$HOST- TARGET_SYS=Linux PREFIX="$PFX"
              # pkg-config file expects this name
              ls "$PFX"/lib/libluajit-5.1.so* >/dev/null; }

meson_cross() {
  cat > "$B/cross.ini" <<EOF
[binaries]
c = '$TC/bin/$HOST-gcc'
cpp = '$TC/bin/$HOST-g++'
ar = '$TC/bin/$HOST-ar'
strip = '$TC/bin/$HOST-strip'
pkg-config = 'pkg-config'
pkgconfig = 'pkg-config'
[host_machine]
system = 'linux'
cpu_family = 'arm'
cpu = 'armv7'
endian = 'little'
[properties]
needs_exe_wrapper = true
sys_root = '$SYSROOT'
[built-in options]
c_args = ['-O2', '-march=armv7-a', '-mfpu=neon', '-mfloat-abi=hard', '-I$PFX/include', '-Dstatic_assert=_Static_assert', '-DSYS_kcmp=378', '-I$PFX/include/libdrm']
cpp_args = ['-O2', '-march=armv7-a', '-mfpu=neon', '-mfloat-abi=hard', '-I$PFX/include']
c_link_args = ['-L$PFX/lib']
cpp_link_args = ['-L$PFX/lib']
EOF
}

b_expat()   { d=$(unpack "$(fetch https://github.com/libexpat/libexpat/releases/download/R_${EXPAT_V//./_}/expat-$EXPAT_V.tar.xz)")
              autoconf_build "$d" --without-docbook --without-examples --without-tests; }
b_libdrm()  { d=$(unpack "$(fetch https://dri.freedesktop.org/libdrm/libdrm-$LIBDRM_V.tar.xz)"); meson_cross
              meson setup "$d/b" "$d" --cross-file "$B/cross.ini" --prefix="$PFX" --libdir=lib \
                -Dintel=disabled -Dradeon=disabled -Damdgpu=disabled -Dnouveau=disabled -Dvmwgfx=disabled \
                -Dfreedreno=disabled -Dvc4=disabled -Detnaviv=disabled -Dexynos=disabled -Domap=disabled \
                -Dtegra=disabled -Dcairo-tests=disabled -Dvalgrind=disabled -Dman-pages=disabled -Dtests=false
              ninja -C "$d/b" install; }
b_mesa()    { d=$(unpack "$(fetch https://archive.mesa3d.org/mesa-$MESA_V.tar.xz mesa-$MESA_V.tar.xz https://archive.mesa3d.org/older-versions/${MESA_V%%.*}.x/mesa-$MESA_V.tar.xz https://ftp.freedesktop.org/pub/mesa/$MESA_V/mesa-$MESA_V.tar.xz)"); meson_cross
              local opts=(--cross-file "$B/cross.ini" --prefix="$PFX" --libdir=lib -Dbuildtype=release
                -Dplatforms= -Dglx=disabled -Dllvm=disabled -Dgbm=disabled
                -Degl=enabled -Dgles1=disabled -Dgles2=enabled -Dopengl=true -Dshared-glapi=enabled
                -Dvulkan-drivers= -Dgallium-drivers=swrast -Ddri3=disabled -Dglvnd=false
                -Dlmsensors=disabled -Dlibunwind=disabled -Dzstd=disabled -Dshader-cache=disabled
                -Dbuild-tests=false -Dgallium-xa=disabled -Dgallium-nine=false -Dosmesa=false)
              rm -rf "$d/b"
              meson setup "$d/b" "$d" "${opts[@]}"
              ninja -C "$d/b" install; }
b_sdl2()    { d=$(unpack "$(fetch https://github.com/libsdl-org/SDL/releases/download/release-$SDL_V/SDL2-$SDL_V.tar.gz)")
              autoconf_build "$d" --disable-audio --disable-joystick-virtual --disable-haptic --disable-sensor \
                --disable-video-x11 --disable-video-wayland --disable-video-kmsdrm --disable-video-vulkan \
                --disable-video-opengl --enable-video-opengles --enable-video-opengles2 \
                --enable-video-offscreen --enable-video-dummy --disable-libudev --disable-dbus \
                --disable-ime --disable-ibus --disable-fcitx --disable-pulseaudio --disable-alsa \
                --disable-jack --disable-pipewire --disable-sndio --disable-oss --disable-hidapi \
                --disable-render --disable-diskaudio
              grep -q 'SDL_VIDEO_DRIVER_OFFSCREEN 1' "$d/include/SDL_config.h" \
                || { echo "SDL offscreen driver not enabled"; exit 1; }; }
b_love()    { d=$(unpack "$(fetch https://github.com/love2d/love/releases/download/$LOVE_V/love-$LOVE_V-linux-src.tar.gz)")
              [ -d "$d" ] || d=$OBJ/love-$LOVE_V
              cd "$d"; [ -x configure ] || { ./platform/unix/automagic; }
              export LUA_CFLAGS="-I$PFX/include/luajit-2.1" LUA_LIBS="-L$PFX/lib -lluajit-5.1"
              ./configure --host=$HOST --prefix="$PFX" --with-lua=luajit \
                --with-luajit-includes="$PFX/include/luajit-2.1" LUA_CFLAGS="$LUA_CFLAGS" LUA_LIBS="$LUA_LIBS"
              make -j"$JOBS" && make install; }
b_fbink()   { [ -d "$OBJ/FBInk" ] || retry 5 git clone --depth 1 --recursive https://github.com/NiLuJe/FBInk.git "$OBJ/FBInk"
              cd "$OBJ/FBInk"; make clean >/dev/null 2>&1 || true
              CROSS_TC=$HOST make -j"$JOBS" kobo
              fb=$(find "$OBJ/FBInk" -type f -name fbink -perm -u+x | head -1); [ -n "$fb" ] && cp "$fb" "$PFX/bin/fbink"; }   # keep it in the cached prefix

step zlib    b_zlib;    step ogg b_ogg;       step vorbis b_vorbis;   step mpg123 b_mpg123
step modplug b_modplug; step theora b_theora; step freetype b_freetype
step openal  b_openal;  step luajit b_luajit; step expat b_expat;    step libdrm b_libdrm
[ -x "$PFX/bin/fbink" ] || rm -f "$STAMPS/fbink"      # older caches never kept the binary: rebuild it once
step mesa    b_mesa;    step sdl2 b_sdl2;     step love b_love;       step fbink b_fbink

# ---------------------------------------------------------------- 3. stage into payload/runtime
stage() {
  rm -rf "$OUT/bin" "$OUT/lib"; mkdir -p "$OUT/bin" "$OUT/lib/dri"
  cp "$PFX/bin/love" "$OUT/bin/love"
  if [ -x "$PFX/bin/fbink" ]; then fb="$PFX/bin/fbink"; else fb=$(find "$OBJ/FBInk" -type f -name fbink -perm -u+x 2>/dev/null | head -1); fi
  [ -n "$fb" ] || die "fbink binary not found"
  cp "$fb" "$OUT/bin/fbink"
  $STRIP "$OUT/bin/love" "$OUT/bin/fbink" || true

  # The Kobo data partition is FAT: no symlinks. Copy real files under their SONAME-style names.
  copy_libs() { # copy_libs <dir>
    find "$1" -maxdepth 1 \( -type l -o -type f \) -name '*.so*' | while read -r f; do
      if [ -L "$f" ]; then cp -L "$f" "$OUT/lib/$(basename "$f")"
      elif ! find "$1" -maxdepth 1 -type l -lname "*$(basename "$f")" | grep -q .; then
        cp "$f" "$OUT/lib/$(basename "$f")"; fi
    done; }
  copy_libs "$PFX/lib"
  for l in libstdc++.so.6 libgcc_s.so.1; do
    p=$(find "$TC/$HOST" -name "$l" -not -path '*/debug/*' | head -1); [ -n "$p" ] && cp -L "$p" "$OUT/lib/$l"; done
  [ -d "$PFX/lib/dri" ] && cp -L "$PFX"/lib/dri/*.so "$OUT/lib/dri/" 2>/dev/null || true
  find "$PFX/lib" -name 'swrast_dri.so' -exec cp -L {} "$OUT/lib/dri/swrast_dri.so" \; 2>/dev/null || true
  $STRIP --strip-unneeded "$OUT"/lib/*.so* "$OUT"/lib/dri/*.so 2>/dev/null || true
  # headers/static leftovers never go on the device
  rm -f "$OUT"/lib/*.a "$OUT"/lib/*.la

  # Make sure every shared library a binary asks for (DT_NEEDED) is really in lib/: e.g. love needs the exact file
  # name liblove-11.5.so, which copy_libs skips when a liblove.so symlink points at it.
  READELF="${STRIP%strip}readelf"; command -v "$READELF" >/dev/null 2>&1 || READELF="${HOST}-readelf"
  SYSLIBS=" libc.so.6 libm.so.6 libdl.so.2 libpthread.so.0 librt.so.1 libutil.so.1 libresolv.so.2 ld-linux-armhf.so.3 libgcc_s.so.1 libstdc++.so.6 "
  for pass in 1 2 3 4 5 6; do
    added=0
    for f in "$OUT/bin/love" "$OUT"/lib/*.so* "$OUT"/lib/dri/*.so; do
      [ -f "$f" ] || continue
      for n in $("$READELF" -d "$f" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'); do
        [ -e "$OUT/lib/$n" ] && continue
        case "$SYSLIBS" in *" $n "*) continue ;; esac
        src=$(find "$PFX/lib" "$TC/$HOST" -name "$n" -not -path '*/debug/*' 2>/dev/null | head -1)
        if [ -n "$src" ]; then cp -L "$src" "$OUT/lib/$n"; echo "staged missing dependency $n"; added=1
        else echo "WARNING: $n needed by $(basename "$f") was not found"; fi
      done
    done
    [ $added -eq 0 ] && break
  done
  [ -e "$OUT/lib/liblove-11.5.so" ] || [ -e "$OUT/lib/liblove.so" ] || die "liblove missing from the runtime"

  cat > "$OUT/env.sh" <<'EOF'
# Sourced by launch.sh. BASE is set by launch.sh.
export EGL_PLATFORM=surfaceless
export LIBGL_ALWAYS_SOFTWARE=1
export GALLIUM_DRIVER=softpipe
export LIBGL_DRIVERS_PATH="$BASE/runtime/lib/dri"
export MESA_LOADER_DRIVER_OVERRIDE=swrast
export MESA_GLES_VERSION_OVERRIDE=3.0
export MESA_GLSL_VERSION_OVERRIDE=300
export MESA_NO_ERROR=1
export ALSOFT_DRIVERS=null
export SDL_VIDEODRIVER=offscreen
export LOVE_GRAPHICS_USE_OPENGLES=1
EOF
}
rm -f "$STAMPS/stage" 2>/dev/null; step stage stage   # packaging always re-runs (cheap, and it must reflect the current script)

log "verification"
file "$OUT/bin/love" "$OUT/bin/fbink" | sed 's/, BuildID.*//'
$HOST-readelf -d "$OUT/bin/love" | grep NEEDED || true
echo "runtime size: $(du -sh "$OUT" | cut -f1)"
log "DONE. Now run: ./install.sh   (then check /mnt/onboard/.adds/balatro/log.txt on first launch)"
