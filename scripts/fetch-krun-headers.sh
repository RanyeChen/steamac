#!/usr/bin/env bash
# Fetch libkrun's headers at the commit host/libkrun/build.sh pins, with its patches applied, and
# put them in work/libkrun-headers/include. Nothing is compiled: `swiftc -typecheck` only needs the
# headers behind Sources/CKrun, which is why the Swift type check needs no host libraries at all.
#
# Usage: scripts/fetch-krun-headers.sh
#        STEAMAC_HOST_OUT="$PWD/work/libkrun-headers" ./scripts/typecheck-host.sh
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BUILD=$ROOT/host/libkrun/build.sh
WORK=$ROOT/work/libkrun-headers
SRC=$WORK/src

REPO=$(sed -n 's/^REPO=//p' "$BUILD" | head -1)
COMMIT=$(sed -n 's/^COMMIT=//p' "$BUILD" | head -1)
[[ -n $REPO && -n $COMMIT ]] || { echo "fetch-krun-headers: cannot read REPO/COMMIT from $BUILD" >&2; exit 2; }

rm -rf "$SRC"
git init -q "$SRC"
git -C "$SRC" remote add origin "$REPO"
git -C "$SRC" fetch -q --depth 1 origin "$COMMIT"
git -C "$SRC" checkout -q FETCH_HEAD
# The patches change include/libkrun.h (krun_add_input_device and the display calls), so the
# type check must see the patched headers, not upstream's.
for p in "$ROOT"/host/libkrun/patches/*.patch; do
    git -C "$SRC" apply --whitespace=nowarn "$p"
done
mkdir -p "$WORK/include"
cp "$SRC"/include/*.h "$WORK/include/"
echo "fetch-krun-headers: $COMMIT + patches -> $WORK/include"
