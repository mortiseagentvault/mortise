#!/bin/sh
# Builds the agent as a WebAssembly module and checks it against credit.wasm, which the SDK carries. The build runs on a
# copy of the sources at one fixed place, with leanvm-simd128.patch on top of leanVM, so the same sources give the same
# module wherever this folder is.
#   build-wasm.sh            check
#   UPDATE=1 build-wasm.sh   write a build that differs into credit.wasm, after a change to its sources
set -e
[ -z "${RUSTFLAGS:-}${CARGO_ENCODED_RUSTFLAGS:-}" ] || { echo "unset RUSTFLAGS and CARGO_ENCODED_RUSTFLAGS"; exit 1; }
cd "$(dirname "$0")"
. ../../policy-vaults/env.sh
../../policy-vaults/setup-leanvm.sh
HERE="$PWD"
BUILD=/tmp/private-credit-agent
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$HERE/target}"
CARGO_DIR="$(cd "${CARGO_HOME:-$HOME/.cargo}" && pwd)"
SYSROOT="$(rustc --print sysroot)"
REMAP="\"--remap-path-prefix=$BUILD=/build\", \"--remap-path-prefix=$CARGO_DIR=/cargo\", \"--remap-path-prefix=$SYSROOT=/rustc\""
rm -rf "$BUILD" && mkdir -p "$BUILD/policy-vaults/leanvm" "$BUILD/private-credit"
(cd ../../policy-vaults/leanvm && tar -cf - --exclude=.git --exclude=target .) | tar -xf - -C "$BUILD/policy-vaults/leanvm"
(cd .. && tar -cf - --exclude=target rules host elf agent) | tar -xf - -C "$BUILD/private-credit"
(cd "$BUILD/policy-vaults/leanvm" && git apply "$HERE/leanvm-simd128.patch")
target=wasm32-unknown-unknown
FLAGS="$REMAP, '--cfg=getrandom_backend=\"custom\"', \"-Ctarget-feature=+simd128,+bulk-memory\", \"-Cstrip=symbols\""
export CARGO_PROFILE_RELEASE_LTO=fat CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 CARGO_PROFILE_RELEASE_PANIC=abort
(cd "$BUILD/private-credit/agent" && cargo rustc --lib --crate-type cdylib --release --locked --target "$target" \
  -Zbuild-std=std,panic_abort --config "target.$target.rustflags = [$FLAGS]")
rm -rf "$BUILD"
built="$CARGO_TARGET_DIR/$target/release/credit_agent.wasm"
if cmp -s "$built" credit.wasm; then
  sha256sum -c credit.wasm.sha256
elif [ "${UPDATE:-}" = 1 ]; then
  cp "$built" credit.wasm && sha256sum credit.wasm > credit.wasm.sha256
  cargo metadata --format-version 1 --locked --filter-platform "$target" | python3 notices.py > NOTICES.txt
  echo "written to credit.wasm"
else
  echo "not credit.wasm, which is left as it is" && exit 1
fi
