#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
scratch=${CLANKY_DESIGN_SCRATCH:-"$HOME/tmp/clnkr-ios-design.J74NuX"}
export GOPROXY=${GOPROXY:-off}

case "${1:-}" in
    "") destination='generic/platform=iOS'; output=release-phone ;;
    --simulator) destination='generic/platform=iOS Simulator'; output=release-simulator ;;
    --prepare-only) ;;
    *)
        echo "Usage: $0 [--simulator | --prepare-only]" >&2
        echo "Override local inputs with CLANKY_DESIGN_SCRATCH, GOMOBILE_TOOLS_DIR, OPENMINIS_SOURCE, or ISH_SOURCE." >&2
        exit 2
        ;;
esac

Scripts/build-mobile.sh
guest_log="$root/build/live-guest-build.log"
if ! Scripts/build-guest.sh "${OPENMINIS_SOURCE:-"$HOME/code/cosgroveb/minis"}" \
        "${ISH_SOURCE:-"$scratch/ish-source"}" "$scratch/build-baseline/deps" >"$guest_log" 2>&1; then
    cat "$guest_log" >&2
    exit 1
fi
guest=$(tail -1 "$guest_log")
ln -sfn "${guest##*/}/deps" build/guest-deps

if [[ ${1:-} != --prepare-only ]]; then
    xcodebuild build -project Clanky.xcodeproj -scheme Clanky \
        -configuration Release -destination "$destination" \
        -derivedDataPath "$root/build/$output" CODE_SIGNING_ALLOWED=NO
fi
