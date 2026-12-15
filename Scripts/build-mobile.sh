#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

go_version=go1.27.5
mobile_version=v0.0.0-20261210021432-8278c22f72ca
scratch=${CLANKY_DESIGN_SCRATCH:-"$HOME/tmp/clnkr-ios-design.J74NuX"}
export GOMOBILE_TOOLS_DIR=${GOMOBILE_TOOLS_DIR:-"$scratch/tools/bin"}
export PATH="$GOMOBILE_TOOLS_DIR:$PATH"
export GOCACHE=${GOCACHE:-"$root/build/go-cache"}
export GOTOOLCHAIN=local

active_go=$(go version)
printf '%s\n' "$active_go"
if [[ "$active_go" != "go version $go_version darwin/arm64" ]]; then
    echo "Expected $go_version on darwin/arm64." >&2
    exit 1
fi
for tool in gomobile gobind; do
    binary=$(command -v "$tool") || { echo "Missing $tool in $GOMOBILE_TOOLS_DIR." >&2; exit 1; }
    if [[ "$binary" != "$GOMOBILE_TOOLS_DIR/$tool" ]]; then
        echo "Expected $tool in $GOMOBILE_TOOLS_DIR, found $binary." >&2
        exit 1
    fi
    metadata=$(go version -m "$binary")
    if ! awk -v go="$go_version" -v version="$mobile_version" -v tool="$tool" '
        NR == 1 { built = ($NF == go) }
        $1 == "path" { command = ($2 == "golang.org/x/mobile/cmd/" tool) }
        $1 == "mod" { mobile = ($2 == "golang.org/x/mobile" && $3 == version) }
        END { exit !(built && command && mobile) }
    ' <<< "$metadata"; then
        printf 'Unexpected %s build metadata:\n%s\n' "$tool" "$metadata" >&2
        exit 1
    fi
    printf '%s %s %s\n' "$binary" "$go_version" "$mobile_version"
done

case "${1:-}" in
    "" | --simulator | --test) ;;
    *) echo "Usage: $0 [--simulator | --test]" >&2; exit 2 ;;
esac

Scripts/prepare-clnkr.sh
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version
xcrun --sdk iphonesimulator --show-sdk-version

# Build fresh bindings and keep module resolution in the configured Go cache.
mkdir -p build/clang-cache
staging=$(mktemp -d "$root/build/mobile-binding.XXXXXXXX")
trap 'rm -rf "$staging"' EXIT

build_bindings() {
    local name=$1 tags=$2
    shift 2
    local work="$staging/$name" sdk sdk_path platform framework target_tags
    local frameworks=()
    mkdir -p "$work"
    gobind -lang=go,objc -tags="$tags" -outdir="$work" ./mobile
    cat > "$work/go.mod" <<MOD
module gobind

go ${go_version#go}

require (
    github.com/cosgroveb/clanky v0.0.0
    golang.org/x/mobile $mobile_version
)

replace github.com/cosgroveb/clanky => ../../..
replace github.com/clnkr-ai/clnkr => ../../deps/clnkr
MOD
    cp go.sum "$work/go.sum"
    for sdk in "$@"; do
        sdk_path=$(xcrun --sdk "$sdk" --show-sdk-path)
        target_tags="ios,$tags"
        platform=arm64-apple-ios18.0
        if [[ "$sdk" == iphonesimulator ]]; then
            platform+=-simulator
            target_tags=iossimulator,$target_tags
        fi
        framework="$work/$sdk/$name.framework"
        mkdir -p "$framework/Headers" "$framework/Modules"
        (
            cd "$work"
            export CC="\"$(xcrun --sdk "$sdk" --find clang)\""
            export CGO_ENABLED=1 GOOS=ios GOARCH=arm64
            export CGO_CFLAGS="-target $platform -isysroot \"$sdk_path\" \"-fmodules-cache-path=$root/build/clang-cache\""
            export CGO_LDFLAGS="-target $platform -isysroot \"$sdk_path\""
            go build -mod=mod -tags="$target_tags" -buildmode=c-archive -o "$framework/$name" ./src/gobind
        )
        cp "$work/src/gobind/"{Mobile.objc.h,Universe.objc.h,ref.h} "$framework/Headers/"
        cat > "$framework/Modules/module.modulemap" <<MAP
framework module $name {
    umbrella header "Mobile.objc.h"
    export *
    module * { export * }
}
MAP
        frameworks+=(-framework "$framework")
    done
    case "$name:$tags" in
        Mobile:clanky_simulator)
            mkdir -p build/simulator
            ditto "$framework" build/simulator/Mobile.framework
            ;;
        *)
            local destination=build
            if [[ "$name" == MobileTest ]]; then
                destination=build/test
            fi
            xcodebuild -create-xcframework "${frameworks[@]}" -output "$staging/$name.xcframework"
            mkdir -p "$destination"
            ditto "$staging/$name.xcframework" "$destination/$name.xcframework"
            ;;
    esac
}

case "${1:-}" in
    "") build_bindings Mobile "" iphoneos iphonesimulator ;;
    --simulator)
        build_bindings Mobile clanky_simulator iphonesimulator
        build_bindings MobileTest bridge_test iphonesimulator
        ;;
    --test) build_bindings MobileTest bridge_test iphonesimulator ;;
esac
