#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
scratch=${CLANKY_DESIGN_SCRATCH:-"$HOME/tmp/clnkr-ios-design.J74NuX"}
export GOMOBILE_TOOLS_DIR=${GOMOBILE_TOOLS_DIR:-"$scratch/tools/bin"}
export GOCACHE="$root/build/go-cache" GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off
destination=${SIMULATOR_DESTINATION:-"platform=iOS Simulator,id=23F4CB2C-0AE8-4737-BC35-8B0250D49054"}
action=test
mode=full
live=false
derived_data="$root/build/simulator/DerivedData"

usage() {
    echo "Usage: $0 [--build-only] [--live | --bare-rootfs] [-- XCODEBUILD_ARGUMENTS]" >&2
    echo "Set BASH_ROOTFS_ZIP to override the prepared ARM64 Bash fixture." >&2
    echo "Set SIMULATOR_DESTINATION to an installed iOS simulator destination." >&2
    echo "Override local inputs with CLANKY_DESIGN_SCRATCH, GOMOBILE_TOOLS_DIR, OPENMINIS_SOURCE, or ISH_SOURCE." >&2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --build-only)
            action=build-for-testing
            destination="generic/platform=iOS Simulator"
            derived_data="$root/build/simulator/BuildOnly"
            ;;
        --bare-rootfs) mode=bare ;;
        --live) live=true ;;
        --) shift; break ;;
        *) usage; exit 2 ;;
    esac
    shift
done

suite=(
    -only-testing:BridgeTests
    -only-testing:DeviceTests/AppLaunchTests/testSimulatorRequiresExplicitLaunchArgument
)
if [[ "$live" == true && "$mode" == bare ]]; then
    usage
    exit 2
fi
if [[ "$live" == true ]]; then
    derived_data="$root/build/live-simulator/$action"
    suite=(-only-testing:BridgeTests -only-testing:DeviceTests/FirstTurnTests)
fi
if [[ "$mode" == bare ]]; then
    archive="$scratch/build-baseline/deps/resources/alpine-rootfs.zip"
    suite+=(-only-testing:DeviceTests/AppLaunchTests/testBareRootfsReportsMissingBash)
else
    archive=${BASH_ROOTFS_ZIP:-"$scratch/bash-fixture/bash-root.zip"}
    if [[ ! -f "$archive" ]]; then
        echo "Missing prepared Bash fixture: $archive" >&2
        usage
        exit 2
    fi
    if [[ -z "${BASH_ROOTFS_ZIP:-}" ]]; then
        printf '%s  %s\n' 522a58cd1394992f4df142d99bdd9234a7900608e32981248cdb4cca42a5a8b6 "$archive" |
            shasum -a 256 -c -
    fi
    if [[ "$live" == false ]]; then
        suite+=(
            -only-testing:DeviceTests/AppLaunchTests/testUnsupportedPromptShowsOfflineLimit
            -only-testing:DeviceTests/AppLaunchTests/testGuestStateOutputAndModelAnimation
            -only-testing:DeviceTests/AppLaunchTests/testCancelStopsGuestParentAndChildAndNextTurnRuns
            -only-testing:DeviceTests/AppLaunchTests/testCancelDuringModelWaitStopsAnimation
        )
    fi
fi

archive="$(cd "$(dirname "$archive")" && pwd)/${archive##*/}"
unzip -tq "$archive"
entries=$'\n'$(unzip -Z1 "$archive")$'\n'
required=(alpine-rootfs/meta.db alpine-rootfs/data/bin/busybox)
if [[ "$mode" == full ]]; then
    required+=(alpine-rootfs/data/bin/bash)
fi
for entry in "${required[@]}"; do
    if [[ "$entries" != *$'\n'"$entry"$'\n'* ]]; then
        echo "Missing $entry in $archive." >&2
        exit 2
    fi
done

settings=(CODE_SIGNING_ALLOWED=NO)
if [[ "$live" == false || "$action" == build-for-testing ]]; then
    settings+=(CODE_SIGNING_ALLOWED=NO)
fi
if [[ "$live" == true ]]; then
    settings=(CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Automatic)
    if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then
        settings+=("DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM")
    fi
    Scripts/build-live.sh --prepare-only
    Scripts/build-mobile.sh --test
    go test -race ./mobile
    settings+=(
        CLANKY_SWIFT_CONDITIONS=CLANKY_LIVE_UI_TEST
        "CLANKY_ROOTFS_ARCHIVE=$archive"
    )
else
    mkdir -p build/simulator
    Scripts/build-mobile.sh --simulator
    go test -race -tags=clanky_simulator ./mobile
    guest_log="$root/build/simulator/guest-build.log"
    if ! Scripts/build-guest.sh "${OPENMINIS_SOURCE:-"$HOME/code/cosgroveb/minis"}" \
            "${ISH_SOURCE:-"$scratch/ish-source"}" "$scratch/build-baseline/deps" >"$guest_log" 2>&1; then
        cat "$guest_log" >&2
        exit 1
    fi
    settings+=(
        "CLANKY_GUEST_DEPS=$(tail -1 "$guest_log")/deps"
        "CLANKY_MOBILE_SLICE=$root/build/simulator"
        CLANKY_SWIFT_CONDITIONS=CLANKY_SYNTHETIC
        "CLANKY_ROOTFS_ARCHIVE=$archive"
        CLANKY_ROOTFS_NAME=simulator-rootfs
    )
fi

xcodebuild "$action" -project Clanky.xcodeproj -scheme Clanky \
    -configuration Debug -destination "$destination" \
    -derivedDataPath "${SIMULATOR_DERIVED_DATA:-$derived_data}" -parallel-testing-enabled NO \
    "${settings[@]}" "${suite[@]}" "$@"
