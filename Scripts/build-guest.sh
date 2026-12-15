#!/bin/bash
set -euo pipefail

if [[ $# != 3 ]]; then
    echo "Usage: $0 OPENMINIS_CHECKOUT ISH_CHECKOUT BASELINE_DEPS" >&2
    echo "Use local pinned checkouts and the baseline deps directory with its cached Alpine archive." >&2
    exit 2
fi

repo=$(cd "$(dirname "$0")/.." && pwd)
minis=$(cd "$1" && pwd)
ish=$(cd "$2" && pwd)
baseline=$(cd "$3" && pwd)
minis_pin=$(git -C "$minis" rev-parse '1a71df0^{commit}')
ish_pin=0fd17a135e78b7a0cf08a4f5831217bbb76ed22f

[[ $(git -C "$minis" rev-parse "$minis_pin:deps/ish") == "$ish_pin" ]]
[[ $(git -C "$ish" rev-parse HEAD) == "$ish_pin" ]]

llvm=$(brew --prefix llvm)
lld=$(brew --prefix lld)
archive=$(brew --prefix libarchive)
export PATH="$llvm/bin:$lld/bin:$PATH"
export PKG_CONFIG_PATH="$archive/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"

xcodebuild -version
for sdk in iphoneos iphonesimulator; do xcrun --sdk "$sdk" --show-sdk-path; done
clang --version
ld.lld --version
meson --version
ninja --version
pkg-config --version
pkg-config --modversion libarchive
pkg-config --variable=prefix libarchive

tarball="$baseline/.cache/alpine-minirootfs-3.21.0-aarch64.tar.gz"
[[ -s "$tarball" ]] || { echo "Missing local Alpine archive: $tarball" >&2; exit 1; }
tarball_sha=f31202c4070c4ef7de9e157e1bd01cb4da3a2150035d74ea5372c5e86f1efac1
printf '%s  %s\n' "$tarball_sha" "$tarball" | shasum -a 256 -c -

mkdir -p "$repo/build"
dest=$(mktemp -d "$repo/build/guest.XXXXXXXX")
mkdir -p "$dest/deps/.cache"
git -C "$minis" archive "$minis_pin" LICENSE THIRD_PARTY_LICENSES.md deps/build_ish.sh \
    deps/build_aot.sh deps/prepare_alpine_rootfs.sh deps/aot | tar -x -C "$dest"
git clone --shared --no-checkout "$ish" "$dest/deps/ish"
git -C "$dest/deps/ish" checkout --detach "$ish_pin"
for submodule in libapps libarchive; do
    pin=$(git -C "$ish" rev-parse "$ish_pin:deps/$submodule")
    git clone --shared --no-checkout "$ish/deps/$submodule" "$dest/deps/ish/deps/$submodule"
    git -C "$dest/deps/ish/deps/$submodule" checkout --detach "$pin"
done
cp "$tarball" "$dest/deps/.cache/"
patch -d "$dest/deps/ish" -p1 < "$repo/Guest/Patches/ish-task-construction.patch"
patch -d "$dest/deps/ish" -p1 < "$repo/Guest/Patches/ish-guest-pipes.patch"
(
    cd "$dest"
    deps/build_ish.sh release --all
    deps/prepare_alpine_rootfs.sh
)
for platform in "" /iphonesimulator; do
    for library in ish ish_emu fakefs ish_aot; do
        test -s "$dest/deps/libs$platform/lib$library.a"
    done
done
test -s "$dest/deps/include/ish/cpu-offsets.h"
test -s "$dest/deps/resources/alpine-rootfs.zip"
test -s "$dest/deps/resources/libvdso.so.elf"
printf '%s\n' "$dest"
