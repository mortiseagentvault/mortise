#!/bin/sh
# Builds the proof program and checks it against elf/, which the host loads. The build runs on a copy of the sources at
# one fixed place, so the same sources give the same ELF wherever this folder is.
#   build.sh            check
#   UPDATE=1 build.sh   write a build that differs into elf/, after a change to its sources
set -e
[ -z "${RUSTFLAGS:-}${CARGO_ENCODED_RUSTFLAGS:-}" ] || { echo "unset RUSTFLAGS and CARGO_ENCODED_RUSTFLAGS"; exit 1; }
cd "$(dirname "$0")"
. ../policy-vaults/env.sh
HERE="$PWD"
BUILD=/tmp/private-credit
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$HERE/target}"
CARGO_DIR="$(cd "${CARGO_HOME:-$HOME/.cargo}" && pwd)"
SYSROOT="$(rustc --print sysroot)"
REMAP="\"--remap-path-prefix=$BUILD=/build\", \"--remap-path-prefix=$CARGO_DIR=/cargo\", \"--remap-path-prefix=$SYSROOT=/rustc\""
rm -rf "$BUILD" && mkdir -p "$BUILD/policy-vaults/leanvm" "$BUILD/private-credit"
(cd ../policy-vaults/leanvm && tar -cf - --exclude=.git --exclude=target .) | tar -xf - -C "$BUILD/policy-vaults/leanvm"
tar -cf - --exclude=target rules program | tar -xf - -C "$BUILD/private-credit"
target=riscv64im-unknown-none-elf
(cd "$BUILD/private-credit/program" && cargo build --release --locked --config "target.$target.rustflags = [$REMAP]")
rm -rf "$BUILD"
built="$CARGO_TARGET_DIR/$target/release/credit-program"
if cmp -s "$built" elf/program.elf; then
  echo "the same as elf/program.elf"
elif [ "${UPDATE:-}" = 1 ]; then
  cp "$built" elf/program.elf && echo "written to elf/program.elf"
else
  echo "not elf/program.elf, which is left as it is" && exit 1
fi
