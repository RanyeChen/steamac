#!/bin/sh
# The option parser and the value types it reads must stay free of AppKit, libkrun and the
# settings model. This compiles them on their own: if someone reaches back into the window, the
# app bundle or the disk layout, CI fails here instead of six months later.
#
# Seven files, no C dependencies: `swiftc -typecheck` alone is enough, no headers or stubs.
set -eu

cd "$(dirname "$0")/.."
src=host/launcher/Sources/steamac-vm

swiftc -typecheck -target arm64-apple-macos15.0 \
    "$src/Geometry.swift" \
    "$src/VMSizing.swift" \
    "$src/Log.swift" \
    "$src/LaunchTypes.swift" \
    "$src/CrashReports.swift" \
    "$src/Options.swift" \
    "$src/OptionsParsing.swift"

echo "model layer: Options and its value types compile on their own"
