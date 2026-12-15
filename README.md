# Clanky

Clanky is a personal assistant for iOS. It uses clnkr to coordinate tasks
and runs Bash commands in a Linux environment on your device.

## Licensing

Copyright 2026 Brian Cosgrove

You can use Clanky’s original code under the [Apache License, Version 2.0](LICENSE).
This includes Clanky’s original contributions to adapted files and patches.
Third-party code retains its own license.

Clanky links against [iSH](https://github.com/OpenMinis/ish-arm64/tree/0fd17a135e78b7a0cf08a4f5831217bbb76ed22f)
and includes code adapted from [OpenMinis](https://github.com/OpenMinis/OpenMinis/tree/1a71df0f381cefde80bf912b723de6f9831bc177).
The [GNU General Public License, version 3](Guest/Notices/OpenMinis-LICENSE)
covers both projects and governs distribution of the combined app.
See the [iSH license notice](Guest/Notices/LICENSE.md) and its
[App Store terms](Guest/Notices/LICENSE.IOS). The
[guest source inventory](Guest/README.md#source-inventory) identifies the
adapted files and patches.

The [clnkr agent loop](https://github.com/clnkr-ai/clnkr/tree/effd27de6db10f2592986a0a63418f61bc165a80) remains
under [Apache 2.0](Guest/Notices/clnkr-LICENSE). The Alpine packages in the
Linux guest retain their individual licenses. See the
[third-party notices and package lists](Guest/Notices/).
