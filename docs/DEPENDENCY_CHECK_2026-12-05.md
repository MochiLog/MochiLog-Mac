# Dependency verification for 1.0.4 beta

Both desktop apps use the stable PyPI release [pymobiledevice3 11.69.1](https://pypi.org/project/pymobiledevice3/11.69.1/) and Nuitka 4.4.1. The collector remains self-contained. The download requires no system Python.

The upstream [11.59.0 to 11.69.1 comparison](https://github.com/doronz88/pymobiledevice3/compare/v11.59.0...v11.69.1) adds crash symbolication dependencies, adjusts reconnection waiting, and removes a redundant remote Lockdown initializer. MochiLog uses the crash list/pull, discovery and trust commands with their existing arguments. The direct provider compatibility check covers creation, error propagation and cleanup without a connected device.

Mac also uses ZIPFoundation 0.9.21 and Sparkle 2.10.1. The bundled ZIPFoundation notice matches the pinned upstream release. Local native transport, support archive and signed update-feed tests passed. The source Python bridge tests and the offline direct-provider contract passed with the new library.

[Signed CI run 47479057115](https://github.com/MochiLog/MochiLog-Mac/actions/runs/47479057115) passed the native protocol suite and packaging. The isolated collector check passed both before and after signing and verified the pinned version, seven compiled modules, the direct-provider contract, and discovery, trust and crash command argument shapes.

The app and DMG were both notarized. A local check of the downloaded CI artifact confirmed the checksum, strict app signature, both notarization tickets, Gatekeeper acceptance, version 1.0.4 (42), and a repeat of the compiled collector check. These are offline and package checks. No new physical-device collection or transfer is claimed.

[GitHub beta v1.0.4-beta.1](https://github.com/MochiLog/MochiLog-Mac/releases/tag/v1.0.4-beta.1) points to source commit 4e699b7093ba48a3946f6ce85838e84e4a3f67b6. The public DMG SHA-256 is c57b76e397bb320eabf1ba790149f23a63bb23094bff25d267d45b83793cc1c8. The stable Sparkle feed was not updated.
