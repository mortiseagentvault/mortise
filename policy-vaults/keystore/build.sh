#!/bin/sh
# Builds the guests and checks them against elf/, which the host and its tests load. The same sources give the same
# ELFs, byte for byte, wherever this folder is: the build runs on a copy of the sources at one fixed place, since
# Cargo's crate hashes depend on where path dependencies are, and every path the compiler writes into an ELF (the
# sources, Cargo's home, the toolchain) is remapped to a fixed name. The deployed program was built with Rust 1.97.0.
#   build.sh                   everything
#   build.sh policy            only that one
#   UPDATE=1 build.sh policy   writes a build that differs into elf/, after a change to its sources
set -e
[ -z "${RUSTFLAGS:-}${CARGO_ENCODED_RUSTFLAGS:-}" ] || { echo "unset RUSTFLAGS and CARGO_ENCODED_RUSTFLAGS: they replace the guests' flags"; exit 1; }
cd "$(dirname "$0")"
. ../env.sh
HERE="$PWD"
BUILD=/tmp/policy-vaults
SYSROOT="$(rustc --print sysroot)"
CARGO_DIR="$(cd "${CARGO_HOME:-$HOME/.cargo}" && pwd)"
REMAP="\"--remap-path-prefix=$BUILD=/policy-vaults\", \"--remap-path-prefix=$CARGO_DIR=/cargo\", \"--remap-path-prefix=$SYSROOT=/rustc\""
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$HERE/target}"
export POLICY_STORE_ADDRESS="$(cat store-address)"
rm -rf "$BUILD" && mkdir -p "$BUILD/keystore"
(cd .. && tar -cf - --exclude=.git --exclude=target leanvm env.sh) | tar -xf - -C "$BUILD"
tar -cf - --exclude=target keystore program policy long-policy | tar -xf - -C "$BUILD/keystore"
log="${TMPDIR:-/tmp}/policy-vaults-build.log"
sha() { if command -v sha256sum > /dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d" " -f1; }
for p in ${1:-policy long-policy program}; do
  case $p in
    policy | long-policy) target=riscv64im-unknown-none-elf ;;
    program) target=riscv64im-leanvm-zkvm ;;
  esac
  (cd "$BUILD/keystore/$p" && cargo build --release --config "target.$target.rustflags = [$REMAP]" > "$log" 2>&1) ||
    { grep -E "^error" -A9 "$log"; exit 1; }
  built="$CARGO_TARGET_DIR/$target/release/$p"
  if cmp -s "$built" elf/$p.elf; then
    echo "$p: $(sha "$built"), the same as elf/$p.elf"
  elif [ "${UPDATE:-}" = 1 ]; then
    cp "$built" elf/$p.elf && echo "$p: $(sha "$built"), written to elf/$p.elf"
  else
    echo "$p: $(sha "$built"), not elf/$p.elf ($(sha elf/$p.elf)); elf/ is left as it is"
    differ=1
  fi
done
rm -rf "$BUILD"
[ -z "${differ:-}" ]
