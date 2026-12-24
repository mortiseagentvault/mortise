#!/bin/sh
# Puts leanVM in ./leanvm at the commit the policy vaults are built on, with leanvm.patch applied.
set -e
cd "$(dirname "$0")"
COMMIT=1eae8a98e5d347c51e921e7f486bbf07c272c85c
if [ ! -e leanvm ]; then
  git init -q leanvm
  git -C leanvm remote add origin https://github.com/leanEthereum/leanVM.git
  git -C leanvm fetch -q --depth 1 origin "$COMMIT"
  git -C leanvm checkout -q FETCH_HEAD
fi
[ "$(git -C leanvm rev-parse -q --verify HEAD)" = "$COMMIT" ] ||
  { echo "leanvm/ is not leanVM $COMMIT: delete leanvm/ and run this again"; exit 1; }
if git -C leanvm apply --reverse --check ../leanvm.patch 2>/dev/null; then
  echo "leanvm/ is leanVM $COMMIT with leanvm.patch already"
else
  git -C leanvm apply ../leanvm.patch
  echo "leanvm/ is leanVM $COMMIT with leanvm.patch"
fi
