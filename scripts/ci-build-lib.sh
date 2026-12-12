#!/usr/bin/env bash
# Run one host/<lib>/build.sh under CI and make its failure diagnosable: the full log is captured
# to work/ci-logs (uploaded as an artifact), and the last interesting lines are echoed as a
# `::error::` workflow command, because GitHub shows job logs only to repository admins.
#
# Usage: scripts/ci-build-lib.sh <libepoxy|virglrenderer|libkrun>
set -euo pipefail

lib=${1:?usage: ci-build-lib.sh <lib>}
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
log=$root/work/ci-logs/$lib.log

mkdir -p "$(dirname "$log")"
set -o pipefail
status=0
"$root/host/$lib/build.sh" 2>&1 | tee "$log" || status=$?

if [[ $status -ne 0 ]]; then
    tail=$(grep -iE 'error|failed|no such file|not found|cannot|undefined' "$log" | tail -4 | tr '\n' '|' | cut -c1-900) || true
    [[ -n ${tail:-} ]] || tail=$(tail -4 "$log" | tr '\n' '|' | cut -c1-900)
    echo "::error title=Build $lib failed::${tail}"
    # meson writes the real reason (missing dependency, failed compiler probe) to its own log.
    mlog=$(ls -t "$root"/work/build/*/build/meson-logs/meson-log.txt 2>/dev/null | head -1) || true
    if [[ -n ${mlog:-} ]]; then
        m=$(grep -nE 'ERROR|error:|not found' "$mlog" | tail -5 | tr '\n' '|' | cut -c1-900) || true
        [[ -n ${m:-} ]] && echo "::error title=Build $lib (meson)::${m}"
    fi
fi
exit "$status"
