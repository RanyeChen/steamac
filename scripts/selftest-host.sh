#!/usr/bin/env bash
# Build the launcher against stub Sentry/Sparkle modules and run its built-in self-tests
# (`--selftest-*`). The suites live in the launcher itself (SettingsSelfTest, ProvisionSelfTest,
# StreamSelfTest, PointerSelfTest, GameLayerSelfTest) and mutate nothing outside a temp dir, so this
# is the project's regression gate: no VM, no display server, no SteamOS images.
#
# Stubs: host/launcher/typecheck/stubs (same module names and call signatures as the real SDKs;
# see host/launcher/typecheck/README.md). The build is a throwaway copy under work/, the repository
# is never modified.
#
# Requires the host libraries: work/out/host/{include,lib} from `./build.sh host`, or at least
# host/libepoxy, host/virglrenderer and host/libkrun (libkrun links both at load time; MoltenVK is
# only opened when a VM starts, so the self-tests do not need it).
#
# Usage: scripts/selftest-host.sh [suite ...]     (default: settings provision stream pointer game-layers)
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LAUNCHER=$ROOT/host/launcher
HOSTOUT=${STEAMAC_HOST_OUT:-$ROOT/work/out/host}
WORK=$ROOT/work/selftest
PREP=$WORK/package
TIMEOUT=${STEAMAC_SELFTEST_TIMEOUT:-180}

SUITES=("$@")
if [[ ${#SUITES[@]} -eq 0 ]]; then
    SUITES=(settings provision stream pointer game-layers)
fi

if [[ ! -d $HOSTOUT/include ]]; then
    echo "selftest: $HOSTOUT/include is missing; run ./build.sh host first (or set STEAMAC_HOST_OUT)" >&2
    exit 2
fi
for lib in libkrun libepoxy libvirglrenderer; do
    if ! ls "$HOSTOUT"/lib/$lib*.dylib >/dev/null 2>&1; then
        echo "selftest: $HOSTOUT/lib/$lib*.dylib is missing; run ./build.sh host first" >&2
        exit 2
    fi
done

mkdir -p "$WORK"
# Keep .build so repeated runs are incremental; re-sync everything else.
mkdir -p "$PREP"
rsync -a --delete --exclude '.build' "$LAUNCHER/" "$PREP/"

mkdir -p "$PREP/Sources/Sentry" "$PREP/Sources/Sparkle"
cp "$LAUNCHER/typecheck/stubs/SentryStub.swift" "$PREP/Sources/Sentry/"
cp "$LAUNCHER/typecheck/stubs/SparkleStub.swift" "$PREP/Sources/Sparkle/"

# Replace the two binary package dependencies with the local stub targets (same module names, so
# every `import Sentry` / `import Sparkle` in the launcher resolves unchanged).
python3 - "$PREP/Package.swift" <<'PY'
import sys, pathlib

p = pathlib.Path(sys.argv[1])
s = p.read_text()

deps_start = s.index("    dependencies: [")
deps_end = s.index("    ],\n", deps_start) + len("    ],\n")
s = s[:deps_start] + "    dependencies: [],\n" + s[deps_end:]

anchor = '        .systemLibrary(name: "CKrun", path: "Sources/CKrun"),'
assert anchor in s, "Package.swift: CKrun target not found"
stub_targets = (anchor + "\n"
                "        // Local stand-ins for the binary dependencies (typecheck/stubs).\n"
                '        .target(name: "Sentry", path: "Sources/Sentry"),\n'
                '        .target(name: "Sparkle", path: "Sources/Sparkle"),')
s = s.replace(anchor, stub_targets, 1)

old = ('.product(name: "Sentry", package: "sentry-cocoa"),\n'
       '                           .product(name: "Sparkle", package: "Sparkle")')
assert old in s, "Package.swift: executable target dependencies not found"
s = s.replace(old, '"Sentry", "Sparkle"', 1)

p.write_text(s)
PY

echo "selftest: building launcher against stub modules"
swift build -c debug --package-path "$PREP" --scratch-path "$PREP/.build" \
    -Xcc "-I$HOSTOUT/include" \
    -Xlinker "-L$HOSTOUT/lib" \
    -Xlinker -rpath -Xlinker "$HOSTOUT/lib"

BIN=$PREP/.build/debug/steamac-vm
failed=0
for suite in "${SUITES[@]}"; do
    # Each suite writes its own files (rendered PNGs, settings presets) into its own directory,
    # which is kept so CI can publish them as build artifacts.
    dir=$WORK/$suite
    rm -rf "$dir"
    mkdir -p "$dir"
    log=$WORK/$suite.log
    # `timeout` is not in stock macOS; perl's alarm gives the same behaviour.
    if (cd "$dir" && perl -e 'alarm shift; exec @ARGV' "$TIMEOUT" "$BIN" --selftest-"$suite") >"$log" 2>&1; then
        echo "selftest: $suite PASS   $(tail -1 "$log")"
    else
        echo "selftest: $suite FAIL   $(tail -1 "$log")"
        failed=$((failed + 1))
    fi
done

if [[ $failed -ne 0 ]]; then
    echo "selftest: $failed suite(s) failed; logs in $WORK" >&2
    exit 1
fi
echo "selftest: all suites passed"
