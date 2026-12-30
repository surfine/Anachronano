[Back to Anachronano](../README.md)

English | [简体中文](build.zh-CN.md)

# Building Anachronano

Build outputs go into `build/`. On the first run, `./anachronano build` downloads upstream open-source archives (QEMU 8.2.7, libffi, PCRE2, GLib, and Pixman) into `build/cache/` and patches QEMU automatically.

## Prerequisites on macOS

Install Xcode (Command Line Tools alone are enough for macOS-only builds) and Homebrew dependencies:

```sh
brew install pkg-config meson ninja glib pixman arm-none-eabi-gcc
./anachronano doctor
```

`arm-none-eabi-gcc` is only needed when building nano 6G firmware files.

## Targets

| Command | `make` target | Output |
| --- | --- | --- |
| `./anachronano doctor` | `make doctor` | Checks tools, Xcode SDK, and free disk space |
| `./anachronano build macos` | `make macos` | `build/macos/bin/qemu-system-arm` and `build/macos/Anachronano.app` |
| `./anachronano build ios-se` | `make ios-se` | `build/se/NanoOnSE.tipa` (TrollStore) and `build/se/NanoOnSE.ipa` (LiveContainer / sideload, dual JIT + TCTI, iOS 15–27) |
| `./anachronano build ios-27` | `make ios-27` | `build/ios27/Anachronano-iOS27.ipa` (LiveContainer / SideStore / AltStore) and `.tipa` (TrollStore), pure TCTI, iOS 15–27; optional `--udid <UDID>` for Xcode dev signing |
| `./anachronano build touch4` | `make touch4` | `build/NanoOnTouch4.app`, `qemu-system-arm-nrun`, `pixosync`, helpers |
| `./anachronano test` | `make test` | Host unit tests and Python syntax checks |

Pass `--clean` to `./anachronano build <target>` to rebuild from scratch.

## Installing on iOS

### iPhone (iOS 15 through iOS 27)

Choose the install method that matches your iPhone:

| Method | Package to install | Notes |
| --- | --- | --- |
| **LiveContainer** (recommended for non-jailbroken iOS 15–27) | `build/ios27/Anachronano-iOS27.ipa` (or `build/se/NanoOnSE.ipa` if using StikDebug JIT) | Import the `.ipa` into LiveContainer; no 3-app sideload limit, no Xcode required. Copy firmware files into LiveContainer's container `Documents/nano/` (7G) or `Documents/nano6/` (6G) |
| **TrollStore** (iOS 14–17.0 or TrollStore-compatible iOS) | `build/se/NanoOnSE.tipa` (auto-JIT) or `build/ios27/Anachronano-iOS27.tipa` (TCTI) | Permanent install with automatic JIT when using `NanoOnSE.tipa` |
| **SideStore / AltStore / Sideloadly / Feather** | `build/ios27/Anachronano-iOS27.ipa` (or `build/se/NanoOnSE.ipa`) | Sign with any Apple ID; `NanoOnSE.ipa` falls back to TCTI automatically if JIT is not active |
| **Xcode / `devicectl`** | `./anachronano build ios-27 --udid <device-UDID>` → `build/ios27/NanoOnSE.app` | Optional direct developer signing |

After installing, copy your prepared firmware folder to Files › Nano › `nano` (7G) or Files › Nano › `nano6` (6G) (or inside LiveContainer's app data folder).

### iPod touch 4 (armv7, iOS 5.1)

Place an armv7 iPhoneOS SDK (such as Theos's `iPhoneOS9.3.sdk`) at `build/touch4-cross/sdk` (or set `SDK=/path/to/sdk`), along with static armv7 builds of pcre2, libffi, glib, and pixman in `build/touch4-cross/`.

1. Generate native-run site tables from your own decrypted RetailOS image:
   - nano 7G: run `tools/native-run/mksites.py`, `mkfuncs.py`, and `mkiram.py` → `tools/native-run/data/nrun-sites.txt` and `nrun-hints.bin`.
   - nano 6G: run `tools/native-run/mknano6sites.py` → `tools/native-run/data/n6-sites.txt` and `n6-hints.bin`.
2. Run `./anachronano build touch4`.
3. Install over SSH with `tools/install-device.sh` and `tools/native-run/install-app.sh`.
