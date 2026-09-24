#!/usr/bin/env bash
#
# Check that mosh-client executables have the shape Android needs to exec them.
#
#   native/mosh/verify.sh build/mosh/x86_64/libmoshclient.so [more files...]
#   native/mosh/verify.sh --abi arm64-v8a some/other/path/libmoshclient.so
#   native/mosh/verify.sh --selftest
#
# The expected ABI is the name of the file's parent directory (build/mosh/<abi>/)
# unless --abi is given; --abi applies to every file after it.
#
# Each check covers a failure that a successful build does not show:
#
#   machine    the ELF machine must match the ABI (a tree reused across ABIs
#              ships the wrong architecture under the right name)
#   PIE+INTERP ELF type DYN with an INTERP segment naming bionic's linker. A
#              non-PIE static binary is rejected by bionic, and -static-pie is
#              also DYN but has no INTERP; it segfaults on device while passing
#              every build check, so it is rejected here
#   alignment  every LOAD segment aligned to exactly 0x4000 (16 KB pages; Play
#              requires 16 KB compatibility)
#   NEEDED     only bionic system libraries: libm.so, libz.so, liblog.so,
#              libdl.so, libc.so. An exec'd binary's loader searches system
#              paths, not its own directory, so anything else (libc++_shared.so
#              above all) is "CANNOT LINK EXECUTABLE" at run time
#
# Exit status: 0 when every file passes, 1 when any check fails, 2 on a usage or
# tool error. A missing or empty file is a failure, never a skip.
#
# --selftest builds small known-bad executables with the pinned NDK and checks
# that each assertion rejects its bad input, because a check nobody has watched
# fail may not be a check.

set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
# shellcheck disable=SC1091
source "$SCRIPT_DIR/versions.env"

ALLOWED_NEEDED="libm.so libz.so liblog.so libdl.so libc.so"
REQUIRED_ALIGN=0x4000

usage_error() { echo "verify.sh: $*" >&2; exit 2; }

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
TOOLCHAIN=$SDK/ndk/$NDK_VERSION/toolchains/llvm/prebuilt/linux-x86_64/bin

# llvm-readelf only. GNU readelf splits LOAD lines in two, and a parser written
# for one layout reads the file size as the alignment under the other; a single
# known format is safer than a second parser.
if [ -x "$TOOLCHAIN/llvm-readelf" ]; then
  READELF=$TOOLCHAIN/llvm-readelf
elif command -v llvm-readelf > /dev/null 2>&1; then
  READELF=$(command -v llvm-readelf)
else
  usage_error "llvm-readelf not found (looked in NDK $NDK_VERSION at $TOOLCHAIN and on PATH).
Install the NDK with: $SDK/cmdline-tools/latest/bin/sdkmanager 'ndk;$NDK_VERSION'"
fi

machine_for() {
  case $1 in
    arm64-v8a) echo "AArch64" ;;
    x86_64) echo "Advanced Micro Devices X86-64" ;;
    *) return 1 ;;
  esac
}
linker_for() {
  case $1 in
    arm64-v8a|x86_64) echo "/system/bin/linker64" ;;
    *) return 1 ;;
  esac
}

FAILURES=0
QUIET=${QUIET:-0}
fail() { echo "  FAIL  $*"; FAILURES=$((FAILURES + 1)); return 1; }
pass() { [ "$QUIET" = 1 ] || echo "  ok    $*"; return 0; }

check_present() {
  local f=$1
  [ -e "$f" ] || { fail "$f: missing"; return 1; }
  [ -f "$f" ] || { fail "$f: not a regular file"; return 1; }
  [ -s "$f" ] || { fail "$f: empty"; return 1; }
  pass "present, $(stat -c%s "$f") bytes, sha256 $(sha256sum "$f" | cut -d' ' -f1)"
}

check_machine() {
  local f=$1 abi=$2 want got
  want=$(machine_for "$abi") || { fail "unknown ABI '$abi'"; return 1; }
  got=$("$READELF" -h "$f" 2>/dev/null | awk -F': *' '/^ *Machine:/ { print $2; exit }')
  [ -n "$got" ] || { fail "not an ELF file (no Machine field)"; return 1; }
  [ "$got" = "$want" ] || { fail "machine '$got', expected '$want' for $abi"; return 1; }
  pass "machine $got"
}

check_dynamic() {
  local f=$1 abi=$2 type interp want
  type=$("$READELF" -h "$f" 2>/dev/null | awk -F': *' '/^ *Type:/ { print $2; exit }')
  case "$type" in
    DYN*) ;;
    "") fail "not an ELF file (no Type field)"; return 1 ;;
    *) fail "ELF type '$type', expected DYN (a position-independent executable)"; return 1 ;;
  esac
  interp=$("$READELF" -l "$f" 2>/dev/null | sed -n 's/.*Requesting program interpreter: \(.*\)\]$/\1/p' | head -n 1)
  [ -n "$interp" ] || { fail "DYN with no INTERP segment: a -static-pie build or a shared library, not an executable for bionic's loader"; return 1; }
  want=$(linker_for "$abi") || { fail "unknown ABI '$abi'"; return 1; }
  [ "$interp" = "$want" ] || { fail "interpreter '$interp', expected '$want'"; return 1; }
  pass "PIE executable, interpreter $interp"
}

# llvm-readelf prints one line per LOAD segment with the alignment last:
#   LOAD 0x000000 0x0000000000000000 0x0000000000000000 0x0b4f18 0x0b4f18 R 0x4000
load_alignments() {
  "$READELF" -l -W "$1" 2>/dev/null | awk '$1 == "LOAD" { print $NF }'
}

check_alignment() {
  local f=$1 aligns bad="" a n=0
  aligns=$(load_alignments "$f")
  [ -n "$aligns" ] || { fail "no LOAD segments found"; return 1; }
  for a in $aligns; do
    n=$((n + 1))
    [ "$a" = "$REQUIRED_ALIGN" ] || bad="$bad $a"
  done
  [ -z "$bad" ] || { fail "LOAD alignment$bad, every LOAD segment must be $REQUIRED_ALIGN (16 KB)"; return 1; }
  pass "$n LOAD segments, all aligned $REQUIRED_ALIGN"
}

check_needed() {
  local f=$1 needed lib unexpected=""
  needed=$("$READELF" -d "$f" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p')
  [ -n "$needed" ] || { fail "no NEEDED entries; a dynamically linked executable must have libc.so at least"; return 1; }
  for lib in $needed; do
    case " $ALLOWED_NEEDED " in
      *" $lib "*) ;;
      *) unexpected="$unexpected $lib" ;;
    esac
  done
  [ -z "$unexpected" ] || { fail "NEEDED$unexpected, only $ALLOWED_NEEDED are allowed"; return 1; }
  pass "NEEDED $(echo "$needed" | xargs)"
}

check_file() {
  local f=$1 abi=$2
  echo "$f ($abi)"
  check_present "$f" || return 0
  check_machine "$f" "$abi"
  check_dynamic "$f" "$abi"
  check_alignment "$f"
  check_needed "$f"
  return 0
}

abi_from_path() {
  local dir
  dir=$(basename "$(dirname "$1")")
  machine_for "$dir" > /dev/null 2>&1 || return 1
  echo "$dir"
}

verify_files() {
  local abi="" f file_abi count=0
  while [ $# -gt 0 ]; do
    case $1 in
      --abi) [ $# -ge 2 ] || usage_error "--abi needs a value"; abi=$2
        machine_for "$abi" > /dev/null || usage_error "unsupported ABI '$abi'"; shift 2; continue ;;
      --abi=*) abi=${1#--abi=}; machine_for "$abi" > /dev/null || usage_error "unsupported ABI '$abi'"; shift; continue ;;
      -*) usage_error "unknown option $1" ;;
    esac
    f=$1; shift
    if [ -n "$abi" ]; then
      file_abi=$abi
    else
      file_abi=$(abi_from_path "$f") || usage_error "cannot tell the ABI of $f from its directory; pass --abi ABI before it"
    fi
    check_file "$f" "$file_abi"
    count=$((count + 1))
    echo
  done
  [ "$count" -gt 0 ] || usage_error "no files given (usage: verify.sh [--abi ABI] FILE...)"
  if [ "$FAILURES" -ne 0 ]; then
    echo "FAIL: $FAILURES check(s) failed in $count file(s)"
    return 1
  fi
  echo "PASS: $count file(s) verified"
}

# Build known-bad executables with the pinned NDK and require every check to
# reject them, plus one known-good executable every check must accept.
selftest() {
  local tmp cc api=$ANDROID_API
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' RETURN
  cc="$TOOLCHAIN/x86_64-linux-android${api}-clang"
  [ -x "$cc" ] || usage_error "selftest needs the NDK compiler at $cc"
  printf 'int main(void) { return 0; }\n' > "$tmp/main.c"
  printf '#include <android/log.h>\nint main(void) { __android_log_write(4, "t", "t"); return 0; }\n' > "$tmp/log.c"
  printf '#include <android/looper.h>\nint main(void) { return ALooper_forThread() != 0; }\n' > "$tmp/android.c"

  local ok16="-Wl,-z,max-page-size=16384"
  mkdir -p "$tmp/x86_64" "$tmp/arm64-v8a"
  "$cc" -O2 -fPIE -pie $ok16 -o "$tmp/x86_64/good" "$tmp/log.c" -llog || usage_error "selftest: could not build the good sample"
  "$cc" -O2 -fPIE -pie -Wl,-z,max-page-size=4096 -o "$tmp/x86_64/page4k" "$tmp/main.c" || usage_error "selftest: 4 KB sample"
  "$cc" -O2 -static-pie $ok16 -o "$tmp/x86_64/staticpie" "$tmp/main.c" || usage_error "selftest: static-pie sample"
  "$cc" -O2 -static $ok16 -o "$tmp/x86_64/static" "$tmp/main.c" || usage_error "selftest: static sample"
  "$cc" -O2 -fPIE -pie $ok16 -o "$tmp/x86_64/libandroid" "$tmp/android.c" -landroid || usage_error "selftest: libandroid sample"
  "$TOOLCHAIN/clang++" --target="x86_64-linux-android${api}" -O2 -fPIE -pie $ok16 \
    -o "$tmp/x86_64/cxxshared" -x c++ "$tmp/main.c" -lc++_shared ||
    usage_error "selftest: libc++_shared sample"
  "$cc" -O2 -fPIC -shared $ok16 -o "$tmp/x86_64/shared" "$tmp/main.c" || usage_error "selftest: shared library sample"
  : > "$tmp/x86_64/empty"
  printf 'not an elf\n' > "$tmp/x86_64/text"

  local expected=0 caught=0
  expect_reject() {
    local label=$1; shift
    expected=$((expected + 1))
    FAILURES=0; QUIET=1
    if "$@" > /dev/null 2>&1; then
      echo "  NOT CAUGHT  $label"
    else
      caught=$((caught + 1))
      echo "  caught      $label"
    fi
    QUIET=0
  }
  echo "Selftest: every check must reject its known-bad input."
  expect_reject "missing file" check_present "$tmp/x86_64/does-not-exist"
  expect_reject "empty file" check_present "$tmp/x86_64/empty"
  expect_reject "not an ELF" check_machine "$tmp/x86_64/text" x86_64
  expect_reject "x86_64 binary checked as arm64-v8a" check_machine "$tmp/x86_64/good" arm64-v8a
  expect_reject "-static-pie (DYN without INTERP)" check_dynamic "$tmp/x86_64/staticpie" x86_64
  expect_reject "-static (not DYN)" check_dynamic "$tmp/x86_64/static" x86_64
  expect_reject "shared library, not an executable" check_dynamic "$tmp/x86_64/shared" x86_64
  expect_reject "4 KB LOAD alignment" check_alignment "$tmp/x86_64/page4k"
  expect_reject "no LOAD segments" check_alignment "$tmp/x86_64/text"
  expect_reject "NEEDED libandroid.so" check_needed "$tmp/x86_64/libandroid"
  expect_reject "NEEDED libc++_shared.so" check_needed "$tmp/x86_64/cxxshared"
  expect_reject "no NEEDED (static)" check_needed "$tmp/x86_64/static"

  echo "Selftest: a good executable must pass every check."
  local good_ok=1
  FAILURES=0; QUIET=1
  check_present "$tmp/x86_64/good" > /dev/null || good_ok=0
  check_machine "$tmp/x86_64/good" x86_64 > /dev/null || good_ok=0
  check_dynamic "$tmp/x86_64/good" x86_64 > /dev/null || good_ok=0
  check_alignment "$tmp/x86_64/good" > /dev/null || good_ok=0
  check_needed "$tmp/x86_64/good" > /dev/null || good_ok=0
  QUIET=0
  if [ "$good_ok" = 1 ]; then echo "  accepted    PIE, 16 KB, NEEDED liblog.so libc.so"; else echo "  REJECTED    the good sample"; fi

  echo
  if [ "$caught" -eq "$expected" ] && [ "$good_ok" = 1 ]; then
    echo "PASS: $caught/$expected bad inputs rejected, good input accepted"
    return 0
  fi
  echo "FAIL: $caught/$expected bad inputs rejected, good input accepted: $good_ok"
  return 1
}

case "${1:-}" in
  --selftest) selftest ;;
  -h|--help) awk 'NR > 2 && /^# Exit status/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$0" ;;
  *) verify_files "$@" ;;
esac
