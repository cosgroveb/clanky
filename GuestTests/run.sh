#!/bin/bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
    echo "Usage: $0 GENERATED_GUEST_DIR [BASH_FIXTURE]" >&2
    echo "Use the directory printed by Scripts/build-guest.sh and an optional local Alpine directory or ZIP with Bash." >&2
    exit 2
fi

repo=$(cd "$(dirname "$0")/.." && pwd)
deps=$(cd "$1/deps" && pwd)
fixture=${2:-}
export PATH="$(brew --prefix llvm)/bin:$(brew --prefix lld)/bin:$PATH"
export PKG_CONFIG_PATH="$(brew --prefix libarchive)/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
test_dir=$(mktemp -d "$repo/build/guest-test.XXXXXXXX")
lib="$test_dir/ish"
meson setup "$lib" "$deps/ish" -Dguest_arch=arm64 -Djit=true -Djit_emit=false \
    -Dc_args=-DCLANKY_GUEST_TESTING -Dbuildtype=release
ninja -C "$lib" libish.a libish_emu.a libfakefs.a

xcrun --sdk macosx clang -fobjc-arc -DCLANKY_GUEST_TESTING -DGUEST_ARM64 -I "$repo/Guest" \
    -I "$deps/include" -I "$deps/include/ish" -Wall -Wextra -Werror \
    "$repo"/Guest/{GuestKernel.c,GuestSignals.c,GuestSnapshot.m,GuestRunner.m,GuestRootfs.m} \
    "$repo/GuestTests/GuestSmoke.m" "$lib"/{libish.a,libish_emu.a,libfakefs.a} \
    -framework Foundation -lz -lsqlite3 -lresolv -o "$test_dir/guest-smoke"

if [[ -d "$fixture" ]]; then
    ditto "$fixture" "$test_dir/alpine-rootfs"
    GUEST_REQUIRE_BASH=1 "$test_dir/guest-smoke" "$test_dir/alpine-rootfs"
elif [[ -n "$fixture" ]]; then
    GUEST_REQUIRE_BASH=1 "$test_dir/guest-smoke" "$test_dir/alpine-rootfs" "$fixture"
else
    "$test_dir/guest-smoke" "$test_dir/alpine-rootfs" "$deps/resources/alpine-rootfs.zip"
fi
