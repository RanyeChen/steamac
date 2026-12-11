#!/usr/bin/env bash
# Type-check every Swift source of the launcher (host/launcher/Sources/steamac-vm) without
# touching SwiftPM's binary dependencies.
#
# Why: `swift build` needs sentry-cocoa's and Sparkle's prebuilt xcframeworks, which are large
# GitHub release assets and time out on slow links. Both are only *called* from a handful of
# files, so the whole launcher can still be type-checked against stub modules that mirror those
# call sites (host/launcher/typecheck/stubs). Everything else — libkrun, zstd, nanors, enet, the
# launcher logo — is compiled from source and is used as is.
#
# Requires the host libraries built by ./build.sh host (or the equivalent manual steps):
#   work/out/host/include + work/out/host/lib/{libkrun,libMoltenVK,...}.dylib
#
# Usage: scripts/typecheck-host.sh [-v]
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LAUNCHER=$ROOT/host/launcher
SRC=$LAUNCHER/Sources/steamac-vm
HOSTOUT=${STEAMAC_HOST_OUT:-$ROOT/work/out/host}
SCRATCH=$ROOT/work/typecheck
TARGET=${STEAMAC_TARGET:-arm64-apple-macos15.0}

if [[ ! -d $HOSTOUT/include ]]; then
    echo "typecheck: $HOSTOUT/include is missing; run ./build.sh host first (or set STEAMAC_HOST_OUT)" >&2
    exit 2
fi

mkdir -p "$SCRATCH/modules" "$SCRATCH/maps/CZstd" "$SCRATCH/maps/CLaunchLogo"

# Stub modules: compiled from host/launcher/typecheck/stubs, one .swiftmodule each.
for m in Sentry Sparkle; do
    swiftc -emit-module -parse-as-library -target "$TARGET" -module-name "$m" \
        -emit-module-path "$SCRATCH/modules/$m.swiftmodule" \
        "$LAUNCHER/typecheck/stubs/${m}Stub.swift"
done

# Module maps for the two C targets whose headers live in the package rather than in a
# systemLibrary directory (SwiftPM synthesises these; swiftc needs them spelled out).
cat > "$SCRATCH/maps/CZstd/module.modulemap" <<EOF
module CZstd {
    header "$LAUNCHER/Sources/CZstd/include/czstd.h"
    export *
}
EOF
cat > "$SCRATCH/maps/CLaunchLogo/module.modulemap" <<EOF
module CLaunchLogo {
    header "$LAUNCHER/Sources/CLaunchLogo/include/CLaunchLogo.h"
    export *
}
EOF

FILES=()
while IFS= read -r f; do FILES+=("$f"); done < <(find "$SRC" -name '*.swift' | sort)
echo "typecheck: ${#FILES[@]} files against $HOSTOUT"

set +e
swiftc -typecheck -module-name steamac-vm "${FILES[@]}" \
    -target "$TARGET" \
    -I "$SCRATCH/modules" \
    -I "$LAUNCHER/Sources/CKrun" \
    -Xcc -I"$HOSTOUT/include" \
    -Xcc -I"$SCRATCH/maps/CZstd" \
    -Xcc -I"$SCRATCH/maps/CLaunchLogo" \
    -Xcc -I"$LAUNCHER/Sources/CNanors/include" \
    -Xcc -I"$LAUNCHER/Sources/CEnet/include" \
    2>&1 | tee "$SCRATCH/typecheck.log"
status=${PIPESTATUS[0]}
set -e

errors=$(grep -c ': error:' "$SCRATCH/typecheck.log" || true)
warnings=$(grep -c ': warning:' "$SCRATCH/typecheck.log" || true)
echo "typecheck: $errors error(s), $warnings warning(s); log: $SCRATCH/typecheck.log"
exit "$status"
