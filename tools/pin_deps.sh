#!/usr/bin/env bash
# Fetch each dependency at an exact commit and refuse anything else.
set -euo pipefail
cd /root/mortise

pin() {
  local dir="lib/$1" url="$2" commit="$3"
  if [ ! -d "$dir/.git" ]; then
    git init -q "$dir"
    git -C "$dir" remote add origin "$url"
  fi
  git -C "$dir" fetch -q --depth 1 origin "$commit"
  git -C "$dir" -c advice.detachedHead=false checkout -q --detach FETCH_HEAD
  test "$(git -C "$dir" rev-parse HEAD)" = "$commit"
  echo "pinned $1 $commit"
}

pin forge-std https://github.com/foundry-rs/forge-std.git f3dae6e6ee381f25eb6a246f7da9b85c91a68219
pin solady https://github.com/Vectorized/solady.git ca783f241435e5c4662b0175a1fae58f8cf7e3c5
pin erc7579 https://github.com/erc7579/erc7579-implementation.git 16138d1afd4e9711f6c1425133538837bd7787b5
pin account-abstraction https://github.com/eth-infinitism/account-abstraction.git 7af70c8993a6f42973f520ae0752386a5032abe7
pin safe-smart-account https://github.com/safe-global/safe-smart-account.git bf943f80fec5ac647159d26161446ac5d716a294
pin morpho-blue https://github.com/morpho-org/morpho-blue.git 55d2d99304fb3fb930c688462ae2ccabb1d533ad
pin safe7579 https://github.com/rhinestonewtf/safe7579.git 40d92beeb423ec6a94d5667350086148df8b170c
