# Embedded Alpine guest

The native runner starts a fresh guest Bash for each command. The Go bridge supplies the working directory and the complete exported variable list as base64. A null list selects the initial guest environment. An empty list starts Bash with an empty input environment. Bash still initializes its own variables.

The runner collects stdout, stderr, and a state snapshot through three pipes. The snapshot contains the physical working directory and exported Bash variables. The runner accepts the snapshot when it receives the final record and all three parts of the state pass validation. A missing snapshot leaves both state fields absent. The runner retains up to 256 KiB per output stream and up to 128 KiB for the snapshot.

## Build and link

Run `Scripts/build-guest.sh OPENMINIS_CHECKOUT ISH_CHECKOUT BASELINE_DEPS` from the repository. Use the local OpenMinis checkout, the pinned iSH checkout with its two build submodules, and the scratch baseline's `deps` directory. The script prints the generated directory after it builds both SDKs and prepares the Alpine archive.

- Use headers from `deps/include`. Add `deps/include/ish` to the C header search path and define `GUEST_ARM64`.
- Link `libish.a`, `libish_emu.a`, and `libfakefs.a`. Force-load `libish_aot.a`. Select `deps/libs` for iPhone and `deps/libs/iphonesimulator` for the arm64 simulator.
- Link Foundation, `libsqlite3`, `libresolv`, and `libz`. Enable Clang modules for the generated `Mobile.objc.h`.
- Bundle `deps/resources/alpine-rootfs.zip` and `deps/resources/libvdso.so.elf`.
- Call `GuestInstallRootfs` with the bundled archive and the writable guest directory. Call `bootWithRootPath:` on `GuestMobileRunner` with that directory. Then call `prepareAllowingInstallation:completion:` and pass the returned initial state JSON to the Go session. Use the same runner for that session. The runner calls setup and command completions on background queues.

## Verify

Run `GuestTests/run.sh GENERATED_GUEST_DIR` on an Apple silicon Mac. The test builds the patched iSH kernel for macOS and boots a fresh writable copy of the bundled Alpine archive. The stock archive has BusyBox and reports a missing Bash during setup. Supply a local Alpine directory or ZIP containing Bash as the second argument to run the Bash state tests. The script creates a writable copy before boot.

Set `GUEST_TEST_APK_REPO` to the absolute path of a local APK repository and omit the Bash fixture to test installation. Put the signed `APKINDEX.tar.gz` and the Bash package and its dependencies in the repository's `aarch64` directory. The test uses two local repository paths to check a failed installation and a successful retry.

## Source inventory

| Local files | Source |
| --- | --- |
| `GuestKernel.c`, `GuestSignals.c` | Boot, pipe and fault handling adapted from OpenMinis `src/ios/iSH/ISHKernel.m` and `ISHShellExecutor.m` at `1a71df0`. |
| `GuestRootfs.m` | ZIP extraction and fakefs layout adapted from OpenMinis `src/ios/iSH/RootfsManager.swift` at `1a71df0`. |
| `Patches/ish-task-construction.patch` | Changes to `kernel/init.c`, `kernel/exit.c`, `kernel/task.c`, and `kernel/task.h` in iSH at `0fd17a135e78b7a0cf08a4f5831217bbb76ed22f`. |
| `Patches/ish-guest-pipes.patch` | Changes to `fs/pipe.c` in the pinned iSH source. |
| Generated build scripts and resources | OpenMinis `deps/build_ish.sh`, `deps/build_aot.sh`, `deps/prepare_alpine_rootfs.sh`, and `deps/aot/` at `1a71df0`. |
| `Notices/` | OpenMinis and iSH license files, the licenses for the build submodules, and the package versions and license identifiers from the Alpine archive's APK database. |
