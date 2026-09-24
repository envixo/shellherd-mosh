#!/usr/bin/env bash
#
# Build mosh-client for Android with the NDK, as an executable named
# libmoshclient.so (spike (a), plan 04-09; findings only, nothing ships yet).
#
#   native/mosh/build.sh                       every ABI in versions.env
#   native/mosh/build.sh --abi x86_64          one ABI (repeat --abi for more)
#   native/mosh/build.sh --jobs 8 --clean      clean build with 8 jobs
#
# Options:
#   --abi ABI     build this ABI (arm64-v8a or x86_64); may be repeated
#   --jobs N      parallel make/ninja jobs (default: nproc)
#   --clean       delete build/mosh and build/mosh-work first (the tarball
#                 cache in build/mosh-cache is kept; it is re-verified anyway)
#
# Environment:
#   ANDROID_HOME        Android SDK (falls back to ANDROID_SDK_ROOT,
#                       local.properties sdk.dir, then ~/Android/Sdk)
#   HOST_PROTOC_MODE    auto (default): build host protoc with the host
#                       compiler, and in a debian:bookworm container if that
#                       fails; host: host compiler only; docker: container only
#   MOSH_WORK_DIR       scratch tree (default build/mosh-work)
#   MOSH_CACHE_DIR      tarball cache (default build/mosh-cache)
#
# Output, all under the gitignored build/ directory:
#   build/mosh/<abi>/libmoshclient.so          stripped executable
#   build/mosh/<abi>/libmoshclient.so.sha256
#   build/mosh/<abi>/build.log                 every tool's output for that ABI
#   build/mosh/host-protoc.log
#
# Why an executable is named like a library: Android (W^X) only lets an app
# exec files from nativeLibraryDir, and the package manager only extracts
# lib*.so files from jniLibs there (with useLegacyPackaging = true). The file is
# exec'd as a separate process, never loaded, which is also what keeps this
# GPLv3 program out of the app (mere aggregation).
#
# Never used here: -static-pie. The reference build (StaticHumStudio/
# mosh-android-build) found that a -static-pie mosh-client segfaults on device
# while passing every build and CI check, so the binary stays a dynamically
# linked PIE against bionic, and verify.sh rejects a binary with no INTERP
# segment.
#
# Hazards carried over from the reference build, each of which once produced a
# false pass there:
#   1. Pristine sources per ABI. A copied or reused tree leaves stale objects
#      from another ABI (a mixed-member libcrypto.a passes readelf -h).
#   2. A reset environment per ABI. Flags exported for one ABI leak into the
#      next one's dependency builds. Here each ABI builds in its own subshell.
#   3. Every artifact check fails on a MISSING file instead of skipping it.
#   4. Exit statuses are checked directly, never through a later `echo $?`.
#
# This script never runs sudo and never installs host packages. A missing host
# tool is reported with an install command for the user to run.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
# shellcheck disable=SC1091
source "$SCRIPT_DIR/versions.env"

die() { echo "build.sh: error: $*" >&2; exit 1; }
step() { echo; echo "=== $* ==="; }

usage() { awk 'NR > 2 && /^# Why/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$0"; }

# --- arguments ----------------------------------------------------------------

TARGET_ABIS=""
JOBS=$(nproc 2>/dev/null || echo 4)
CLEAN=0
while [ $# -gt 0 ]; do
  case $1 in
    --abi) [ $# -ge 2 ] || die "--abi needs a value"; TARGET_ABIS="$TARGET_ABIS $2"; shift 2 ;;
    --abi=*) TARGET_ABIS="$TARGET_ABIS ${1#--abi=}"; shift ;;
    --jobs) [ $# -ge 2 ] || die "--jobs needs a value"; JOBS=$2; shift 2 ;;
    --jobs=*) JOBS=${1#--jobs=}; shift ;;
    --clean) CLEAN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
TARGET_ABIS=$(echo "${TARGET_ABIS:-$ABIS}" | xargs)
case $JOBS in ''|*[!0-9]*) die "--jobs must be a positive integer, got '$JOBS'" ;; esac
[ "$JOBS" -ge 1 ] || die "--jobs must be at least 1"
for abi in $TARGET_ABIS; do
  case " $ABIS " in *" $abi "*) ;; *) die "unsupported ABI '$abi' (supported: $ABIS)" ;; esac
done

# --- host prerequisites -------------------------------------------------------

resolve_sdk() {
  if [ -n "${ANDROID_HOME:-}" ]; then echo "$ANDROID_HOME"; return; fi
  if [ -n "${ANDROID_SDK_ROOT:-}" ]; then echo "$ANDROID_SDK_ROOT"; return; fi
  if [ -f "$REPO_ROOT/local.properties" ]; then
    local d
    d=$(sed -n 's/^sdk\.dir=//p' "$REPO_ROOT/local.properties" | tail -n 1)
    if [ -n "$d" ]; then echo "$d"; return; fi
  fi
  echo "$HOME/Android/Sdk"
}
SDK=$(resolve_sdk)
NDK=$SDK/ndk/$NDK_VERSION
[ -d "$NDK" ] || die "NDK $NDK_VERSION not found at $NDK.
Install it with: $SDK/cmdline-tools/latest/bin/sdkmanager 'ndk;$NDK_VERSION'
(or set ANDROID_HOME to the SDK that has it)."
TOOLCHAIN=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin
[ -x "$TOOLCHAIN/clang" ] || die "NDK $NDK_VERSION at $NDK has no linux-x86_64 clang; this script needs a Linux x86_64 build host."
CMAKE_DIR=$SDK/cmake/3.22.1/bin
[ -x "$CMAKE_DIR/cmake" ] && [ -x "$CMAKE_DIR/ninja" ] || die "CMake 3.22.1 not found at $CMAKE_DIR.
Install it with: $SDK/cmdline-tools/latest/bin/sdkmanager 'cmake;3.22.1'"

missing=""
for tool in curl sha256sum tar make perl pkg-config gcc g++ sed awk; do
  command -v "$tool" > /dev/null 2>&1 || missing="$missing $tool"
done
if [ -n "$missing" ]; then
  die "missing host tools:$missing
Install them yourself, for example:
  Arch:          pacman -S --needed curl coreutils tar make perl pkgconf gcc sed gawk
  Debian/Ubuntu: apt install curl coreutils tar make perl pkg-config gcc g++ sed gawk
This script never installs packages or runs sudo."
fi
# ncurses generates its fallback terminfo table with the build host's tic and
# infocmp, so they must exist (they come with the host's ncurses package).
for tool in tic infocmp; do
  command -v "$tool" > /dev/null 2>&1 || die "missing host tool '$tool', needed for the ncurses terminfo fallbacks.
Install it yourself: Arch: pacman -S ncurses   Debian/Ubuntu: apt install ncurses-bin"
done

OUT=$REPO_ROOT/build/mosh
WORK=${MOSH_WORK_DIR:-$REPO_ROOT/build/mosh-work}
CACHE=${MOSH_CACHE_DIR:-$REPO_ROOT/build/mosh-cache}

if [ "$CLEAN" = 1 ]; then
  step "Clean"
  rm -rf "$OUT" "$WORK"
  echo "  removed $OUT and $WORK (cache kept: $CACHE)"
fi
mkdir -p "$OUT" "$WORK" "$CACHE"

# Fixed build timestamp for tools that embed one (OpenSSL's buildinf.h, for
# instance): the mosh 1.4.0 release date, 2022-10-27T00:00:00Z.
export SOURCE_DATE_EPOCH=1666828800

echo "Shellherd mosh-client build"
echo "  NDK $NDK_VERSION at $NDK"
echo "  API $ANDROID_API, ABIs: $TARGET_ABIS, jobs: $JOBS"
echo "  mosh $MOSH_VERSION, OpenSSL $OPENSSL_VERSION, protobuf $PROTOBUF_VERSION, ncurses $NCURSES_VERSION"

# --- sources ------------------------------------------------------------------
#
# Verify BEFORE extracting, and re-verify a cached file on every run: a cache
# trusted because it exists would serve a swapped tarball forever.

fetch() {
  local name=$1 url=$2 want=$3
  local f="$CACHE/$name"
  local got
  if [ -f "$f" ]; then
    got=$(sha256sum "$f" | cut -d' ' -f1)
    if [ "$got" = "$want" ]; then echo "  cached  $name (sha256 ok)"; return 0; fi
    echo "  cached  $name has sha256 $got, expected $want; fetching again"
    rm -f "$f"
  fi
  echo "  fetch   $url"
  curl -fsSL --retry 3 -o "$f.part" "$url" || { rm -f "$f.part"; die "download failed: $url"; }
  got=$(sha256sum "$f.part" | cut -d' ' -f1)
  if [ "$got" != "$want" ]; then
    rm -f "$f.part"
    die "sha256 mismatch for $name
  expected $want
  got      $got
Either the download is corrupt or the tarball was substituted. Do not proceed."
  fi
  mv "$f.part" "$f"
  echo "  ok      $name (sha256 verified)"
}

step "Sources"
MOSH_TGZ="mosh-$MOSH_VERSION.tar.gz"
OPENSSL_TGZ="openssl-$OPENSSL_VERSION.tar.gz"
PROTOBUF_TGZ="protobuf-cpp-$PROTOBUF_VERSION.tar.gz"
NCURSES_TGZ="ncurses-$NCURSES_VERSION.tar.gz"
fetch "$MOSH_TGZ" "$MOSH_URL" "$MOSH_SHA256"
fetch "$OPENSSL_TGZ" "$OPENSSL_URL" "$OPENSSL_SHA256"
fetch "$PROTOBUF_TGZ" "$PROTOBUF_URL" "$PROTOBUF_SHA256"
fetch "$NCURSES_TGZ" "$NCURSES_URL" "$NCURSES_SHA256"

# Extract a tarball that was verified above into an empty directory.
extract() {
  local tgz=$1 dest=$2
  echo "$3  $CACHE/$tgz" | sha256sum -c --status - ||
    die "$tgz changed in the cache after verification"
  rm -rf "$dest"
  mkdir -p "$dest"
  tar -xzf "$CACHE/$tgz" -C "$dest" --strip-components=1 || die "could not extract $tgz"
}

# --- host protoc --------------------------------------------------------------
#
# mosh compiles its .proto files at build time, which needs a protoc that runs
# on this machine and comes from the same protobuf release as the target
# library. It is built from the same verified tarball.

HOST_PROTOC_DIR=$WORK/host-protoc-$PROTOBUF_VERSION
HOST_PROTOC=$HOST_PROTOC_DIR/protoc
HOST_PROTOC_LOG=$OUT/host-protoc.log
HOST_PROTOC_MODE=${HOST_PROTOC_MODE:-auto}

build_host_protoc_native() {
  local src=$WORK/host-protoc-src bld=$WORK/host-protoc-build
  extract "$PROTOBUF_TGZ" "$src" "$PROTOBUF_SHA256"
  rm -rf "$bld"; mkdir -p "$bld"
  echo "  building host protoc with $(g++ --version | head -n 1)"
  (
    cd "$bld" &&
    "$CMAKE_DIR/cmake" "$src" -G Ninja \
      -DCMAKE_MAKE_PROGRAM="$CMAKE_DIR/ninja" \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_C_COMPILER=gcc -DCMAKE_CXX_COMPILER=g++ \
      -Dprotobuf_BUILD_TESTS=OFF -Dprotobuf_BUILD_SHARED_LIBS=OFF &&
    "$CMAKE_DIR/ninja" -j"$JOBS" protoc
  ) >> "$HOST_PROTOC_LOG" 2>&1 || return 1
  [ -x "$bld/protoc" ] || return 1
  mkdir -p "$HOST_PROTOC_DIR"
  cp "$bld/protoc" "$HOST_PROTOC"
  echo "built with the host compiler: $(g++ --version | head -n 1)" > "$HOST_PROTOC_DIR/origin"
}

# Fallback for a host compiler too new for protobuf 3.21.12. Runs as root only
# inside a throwaway container, links libstdc++ and libgcc statically so the
# result runs on the host, and hands the files back to the invoking user.
build_host_protoc_docker() {
  command -v docker > /dev/null 2>&1 || { echo "  docker is not installed; no container fallback" >> "$HOST_PROTOC_LOG"; return 1; }
  local src=$WORK/host-protoc-src outd=$WORK/host-protoc-docker
  extract "$PROTOBUF_TGZ" "$src" "$PROTOBUF_SHA256"
  rm -rf "$outd"; mkdir -p "$outd"
  echo "  building host protoc in a debian:bookworm container"
  docker run --rm --network=bridge \
    -v "$src:/src:ro" -v "$outd:/out" \
    -e JOBS="$JOBS" -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
    debian:bookworm bash -euc '
      apt-get update -qq
      apt-get install -y -qq --no-install-recommends cmake make g++ > /dev/null
      mkdir -p /tmp/b && cd /tmp/b
      cmake /src -DCMAKE_BUILD_TYPE=Release \
        -Dprotobuf_BUILD_TESTS=OFF -Dprotobuf_BUILD_SHARED_LIBS=OFF \
        -DCMAKE_EXE_LINKER_FLAGS="-static-libstdc++ -static-libgcc"
      make -j"$JOBS" protoc
      cp protoc /out/protoc
      g++ --version | head -n 1 > /out/compiler
      chown -R "$HOST_UID:$HOST_GID" /out
    ' >> "$HOST_PROTOC_LOG" 2>&1 || return 1
  [ -x "$outd/protoc" ] || return 1
  mkdir -p "$HOST_PROTOC_DIR"
  cp "$outd/protoc" "$HOST_PROTOC"
  echo "built in debian:bookworm with $(cat "$outd/compiler")" > "$HOST_PROTOC_DIR/origin"
}

step "Host protoc $PROTOBUF_VERSION"
if [ -x "$HOST_PROTOC" ]; then
  echo "  reusing $HOST_PROTOC ($(cat "$HOST_PROTOC_DIR/origin" 2>/dev/null || echo "origin unknown"))"
else
  : > "$HOST_PROTOC_LOG"
  case $HOST_PROTOC_MODE in
    host) build_host_protoc_native || { tail -n 30 "$HOST_PROTOC_LOG" >&2; die "host protoc build failed (log: $HOST_PROTOC_LOG)"; } ;;
    docker) build_host_protoc_docker || { tail -n 30 "$HOST_PROTOC_LOG" >&2; die "container protoc build failed (log: $HOST_PROTOC_LOG)"; } ;;
    auto)
      if ! build_host_protoc_native; then
        echo "  the host compiler could not build protoc $PROTOBUF_VERSION; last lines of the log:"
        tail -n 10 "$HOST_PROTOC_LOG" | sed 's/^/    /'
        build_host_protoc_docker || { tail -n 30 "$HOST_PROTOC_LOG" >&2; die "host protoc failed natively and in the container (log: $HOST_PROTOC_LOG)"; }
      fi ;;
    *) die "HOST_PROTOC_MODE must be auto, host or docker, got '$HOST_PROTOC_MODE'" ;;
  esac
  echo "  $(cat "$HOST_PROTOC_DIR/origin")"
fi
# Run it and check the version: an existing file is not proof of the right one.
HOST_PROTOC_VERSION=$("$HOST_PROTOC" --version 2>/dev/null) || die "host protoc at $HOST_PROTOC does not run"
case "$HOST_PROTOC_VERSION" in
  "libprotoc ${PROTOBUF_VERSION#3.}"|"libprotoc $PROTOBUF_VERSION") ;;
  *) die "host protoc reports '$HOST_PROTOC_VERSION', expected protobuf $PROTOBUF_VERSION. Run with --clean." ;;
esac
echo "  ok      $HOST_PROTOC_VERSION"

# --- per ABI ------------------------------------------------------------------

openssl_target_for() {
  case $1 in
    arm64-v8a) echo android-arm64 ;;
    x86_64) echo android-x86_64 ;;
    *) return 1 ;;
  esac
}
# Both the compiler prefix and the autotools host triple.
triple_for() {
  case $1 in
    arm64-v8a) echo aarch64-linux-android ;;
    x86_64) echo x86_64-linux-android ;;
    *) return 1 ;;
  esac
}

# Runs in a subshell per ABI (hazard 2), so nothing it exports survives it.
build_abi() {
  local abi=$1
  local triple osslt
  triple=$(triple_for "$abi") || die "unknown ABI $abi"
  osslt=$(openssl_target_for "$abi") || die "unknown ABI $abi"
  local w=$WORK/$abi prefix=$WORK/$abi/sysroot out=$OUT/$abi
  local log=$out/build.log

  # Hazard 1: pristine sources and an empty prefix every time.
  rm -rf "$w" "$out"
  mkdir -p "$w" "$prefix/lib" "$prefix/include" "$out"
  : > "$log"

  unset CPPFLAGS CFLAGS CXXFLAGS LDFLAGS LIBS PKG_CONFIG_PATH PKG_CONFIG_LIBDIR PKG_CONFIG_SYSROOT_DIR \
    CC CXX AR RANLIB STRIP LD AS NM OBJCOPY OBJDUMP PROTOC CROSS_COMPILE
  export PATH="$TOOLCHAIN:$CMAKE_DIR:$PATH"
  export CC="$TOOLCHAIN/${triple}${ANDROID_API}-clang"
  export CXX="$TOOLCHAIN/${triple}${ANDROID_API}-clang++"
  export AR="$TOOLCHAIN/llvm-ar" RANLIB="$TOOLCHAIN/llvm-ranlib" STRIP="$TOOLCHAIN/llvm-strip"
  export NM="$TOOLCHAIN/llvm-nm"
  [ -x "$CC" ] && [ -x "$CXX" ] || die "$abi: no compiler at $CC"

  # Keep the checkout path out of the objects (only __FILE__ strings survive
  # stripping), so the output does not depend on where the repository lives.
  local mapflags="-ffile-prefix-map=$w=/mosh-build/$abi -ffile-prefix-map=$NDK=/ndk"

  run() {
    local what=$1; shift
    echo "  $what" | tee -a "$log"
    echo "### $what: $*" >> "$log"
    if ! "$@" >> "$log" 2>&1; then
      echo "--- last lines of $log ---" >&2
      tail -n 40 "$log" >&2
      die "$abi: $what failed (full log: $log)"
    fi
  }

  step "$abi"
  local t0 t1
  t0=$(date +%s)

  # OpenSSL: static libraries only, no tests or docs.
  #
  # libcrypto compiles its install directories into the binary (OPENSSLDIR,
  # ENGINESDIR, MODULESDIR). Configured with the real prefix, that put this
  # checkout's absolute path (a home directory) into mosh-client seven times and
  # made the output depend on where the repository lives. So OpenSSL gets a
  # fixed prefix that exists on no device, is installed into a staging
  # directory through DESTDIR, and is copied into the per-ABI prefix from there.
  local ossl_prefix=/shellherd-mosh/openssl
  extract "$OPENSSL_TGZ" "$w/openssl" "$OPENSSL_SHA256"
  run "openssl $OPENSSL_VERSION configure" \
    env -C "$w/openssl" ANDROID_NDK_ROOT="$NDK" \
    ./Configure "$osslt" -D__ANDROID_API__="$ANDROID_API" no-shared no-tests no-docs no-apps \
    --prefix="$ossl_prefix" --openssldir="$ossl_prefix/ssl" --libdir=lib $mapflags
  run "openssl $OPENSSL_VERSION build" make -C "$w/openssl" -j"$JOBS" build_libs
  run "openssl $OPENSSL_VERSION install" make -C "$w/openssl" install_dev DESTDIR="$w/openssl-stage"
  cp -R "$w/openssl-stage$ossl_prefix/include/." "$prefix/include/" || die "$abi: could not copy the OpenSSL headers"
  cp -R "$w/openssl-stage$ossl_prefix/lib/." "$prefix/lib/" || die "$abi: could not copy the OpenSSL libraries"
  [ -f "$prefix/lib/libcrypto.a" ] && [ -f "$prefix/lib/libssl.a" ] || die "$abi: OpenSSL produced no libcrypto.a/libssl.a"

  # protobuf: static libraries for the target, no target protoc (the host one
  # above generates mosh's code).
  extract "$PROTOBUF_TGZ" "$w/protobuf" "$PROTOBUF_SHA256"
  mkdir -p "$w/protobuf-build"
  run "protobuf $PROTOBUF_VERSION configure" \
    "$CMAKE_DIR/cmake" -S "$w/protobuf" -B "$w/protobuf-build" -G Ninja \
    -DCMAKE_MAKE_PROGRAM="$CMAKE_DIR/ninja" \
    -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
    -DANDROID_ABI="$abi" -DANDROID_PLATFORM="android-$ANDROID_API" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS="$mapflags" -DCMAKE_CXX_FLAGS="$mapflags" \
    -Dprotobuf_BUILD_TESTS=OFF -Dprotobuf_BUILD_SHARED_LIBS=OFF \
    -Dprotobuf_BUILD_PROTOC_BINARIES=OFF -Dprotobuf_WITH_ZLIB=OFF \
    -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_LIBDIR=lib
  run "protobuf $PROTOBUF_VERSION build" "$CMAKE_DIR/ninja" -C "$w/protobuf-build" -j"$JOBS"
  run "protobuf $PROTOBUF_VERSION install" "$CMAKE_DIR/cmake" --install "$w/protobuf-build"
  [ -f "$prefix/lib/libprotobuf.a" ] || die "$abi: protobuf produced no libprotobuf.a"

  # ncurses: static, wide, with the terminfo entries compiled in and no
  # on-disk database (Android has none, and a database path would bake a build
  # directory into the binary). The build-host compiler builds the helper
  # programs; the build host's tic/infocmp generate the fallback table.
  extract "$NCURSES_TGZ" "$w/ncurses" "$NCURSES_SHA256"
  run "ncurses $NCURSES_VERSION configure" \
    env -C "$w/ncurses" CFLAGS="-O2 $mapflags" \
    ./configure --host="$triple" --prefix="$prefix" \
    --with-build-cc=gcc --with-build-cflags=-O2 \
    --without-shared --with-normal --without-debug --without-profile \
    --without-ada --without-cxx --without-cxx-binding \
    --without-manpages --without-progs --without-tests \
    --enable-widec --disable-stripping --enable-pc-files \
    --with-pkg-config-libdir="$prefix/lib/pkgconfig" \
    --disable-database --with-fallbacks="$NCURSES_FALLBACKS"
  run "ncurses $NCURSES_VERSION build" make -C "$w/ncurses" -j"$JOBS"
  run "ncurses $NCURSES_VERSION install" make -C "$w/ncurses" install
  [ -f "$prefix/lib/libncursesw.a" ] || die "$abi: ncurses produced no libncursesw.a"

  # mosh-client.
  #   -llog               ncurses on Android calls __android_log_write
  #   -static-libstdc++   the NDK C++ runtime goes into the binary; an exec'd
  #                       binary's loader does not search its own directory,
  #                       so a NEEDED libc++_shared.so would not be found
  #   max-page-size       16 KB LOAD alignment (Play requirement); r28 does
  #                       this by default and it is kept explicit on purpose
  # No -static-pie (see the header).
  extract "$MOSH_TGZ" "$w/mosh" "$MOSH_SHA256"
  local pc
  for pc in "$prefix"/lib/pkgconfig/*.pc; do
    [ -f "$pc" ] && sed -i "s|^prefix=.*|prefix=$prefix|" "$pc"
  done
  run "mosh $MOSH_VERSION configure" \
    env -C "$w/mosh" \
    PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig" PKG_CONFIG_PATH="$prefix/lib/pkgconfig" \
    PROTOC="$HOST_PROTOC" \
    CPPFLAGS="-I$prefix/include -I$prefix/include/ncursesw" \
    CXXFLAGS="-O2 -std=gnu++17 -ffunction-sections -fdata-sections $mapflags" \
    CFLAGS="-O2 -ffunction-sections -fdata-sections $mapflags" \
    LDFLAGS="-L$prefix/lib -static-libstdc++ -Wl,--gc-sections -Wl,-z,max-page-size=16384" \
    LIBS="-lprotobuf -lssl -lcrypto -lncursesw -lz -llog" \
    ./configure --host="$triple" --prefix="$prefix" --disable-server --enable-client \
    --disable-completion --disable-examples
  run "mosh $MOSH_VERSION build" make -C "$w/mosh" -j"$JOBS"

  # Hazard 3: fail on a missing file.
  local built=$w/mosh/src/frontend/mosh-client
  [ -f "$built" ] || die "$abi: mosh reported success but produced no src/frontend/mosh-client"
  "$STRIP" --strip-all -o "$out/libmoshclient.so" "$built" || die "$abi: strip failed"
  # The output must not depend on where the checkout lives (see the OpenSSL
  # step): no build or checkout path may survive into it.
  local leaked
  for leaked in "$WORK" "$REPO_ROOT"; do
    if grep -a -q -F "$leaked" "$out/libmoshclient.so"; then
      die "$abi: libmoshclient.so contains the build path '$leaked' (run: strings -a $out/libmoshclient.so | grep -F '$leaked')"
    fi
  done
  (cd "$out" && sha256sum libmoshclient.so > libmoshclient.so.sha256)

  t1=$(date +%s)
  echo "  built   $out/libmoshclient.so, $(stat -c%s "$out/libmoshclient.so") bytes, $((t1 - t0)) s" | tee -a "$log"
  echo "  sha256  $(cut -d' ' -f1 "$out/libmoshclient.so.sha256")"
}

BUILT=""
for abi in $TARGET_ABIS; do
  # A plain subshell, not `( ... ) || exit`: that form would switch off set -e
  # inside it. Under set -e a failing subshell still ends the script.
  ( build_abi "$abi" )
  BUILT="$BUILT $OUT/$abi/libmoshclient.so"
done

step "Verify"
# shellcheck disable=SC2086
bash "$SCRIPT_DIR/verify.sh" $BUILT || die "the build finished but verification failed"

step "Done"
echo "Outputs under $OUT (gitignored). Nothing here is packaged into the app."
