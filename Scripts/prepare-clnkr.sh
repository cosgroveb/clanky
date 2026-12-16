#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
source=${CLNKR_SOURCE:-"$root/../clnkr"}
revision=effd27de6db10f2592986a0a63418f61bc165a80
destination="$root/build/deps/clnkr"
patches=(
    "$root/Patches/clnkr/mobile-responses.patch"
    "$root/Patches/clnkr/mobile-agent-env.patch"
    "$root/Patches/clnkr/mobile-clarification.patch"
)
patch_hash=$(shasum -a 256 "${patches[@]}" | awk '{print $1}' | shasum -a 256)
patch_hash=${patch_hash%% *}
stamp=$(printf '%s\n%s' "$revision" "$patch_hash")

if [[ -f "$destination/.revision" && $(cat "$destination/.revision") == "$stamp" ]]; then
    exit 0
fi

mkdir -p "$(dirname "$destination")"
lock="$destination.lock"
if ! mkdir "$lock"; then
    echo "Cannot prepare clnkr: another preparation holds $lock." >&2
    exit 1
fi
trap 'rmdir "$lock"' EXIT

if [[ -f "$destination/.revision" && $(cat "$destination/.revision") == "$stamp" ]]; then
    exit 0
fi
if [[ -e "$destination" ]] && { [[ ! -f "$destination/.revision" ]] || [[ $(head -n 1 "$destination/.revision") != "$revision" ]]; }; then
    echo "Cannot prepare clnkr: $destination already exists without the expected revision." >&2
    exit 1
fi

staging=$(mktemp -d "$root/build/deps/clnkr.XXXXXXXX")
trap 'if [[ -d "$staging/previous" && ! -e "$destination" ]]; then mv "$staging/previous" "$destination"; fi; rm -rf "$staging"; rmdir "$lock"' EXIT
mkdir "$staging/patched"
git -C "$source" archive "$revision" | tar -xf - -C "$staging/patched"
for patch_file in "${patches[@]}"; do
    patch -d "$staging/patched" -p1 < "$patch_file"
done
printf '%s\n' "$stamp" > "$staging/patched/.revision"
if [[ -e "$destination" ]]; then
    mv "$destination" "$staging/previous"
fi
mv "$staging/patched" "$destination"
