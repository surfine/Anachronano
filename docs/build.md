[Back to Anachronano](../README.md)

English | [简体中文](build.zh-CN.md)

# Building Anachronano

To install a ready-made app instead, see [Install a release](../README.md#install-a-release) in the README. This page is for building the apps yourself.

Build outputs go into `build/`. On the first run, `./anachronano build` downloads upstream open-source archives (QEMU 8.2.7, libffi, PCRE2, GLib, and Pixman) into `build/cache/` and patches QEMU automatically.

## Prerequisites on macOS

Install Xcode (Command Line Tools alone are enough for macOS-only builds) and Homebrew dependencies:

```sh
brew install pkg-config meson ninja glib pixman arm-none-eabi-gcc xcodegen
./anachronano doctor
```

`arm-none-eabi-gcc` is only needed when building nano 6G firmware files. `xcodegen` is needed for the iOS 27 shell.

## Targets

| Command | `make` target | Output |
| --- | --- | --- |
| `./anachronano doctor` | `make doctor` | Checks tools, Xcode SDK, and free disk space |
| `./anachronano build macos` | `make macos` | `build/macos/bin/qemu-system-arm` and `build/macos/Anachronano.app` |
| `./anachronano build ios-se` | `make ios-se` | `build/se/NanoOnSE.tipa` (TrollStore) and `build/se/NanoOnSE.ipa` (LiveContainer / sideload, dual JIT + TCTI, iOS 15–27) |
| `./anachronano build ios-27` | `make ios-27` | `build/ios27/Anachronano-iOS27.ipa` and `.tipa` for iOS 27: 3D body, replica, firmware, Sync, and Files. Needs Xcode and `xcodegen`. Replica artwork is rebuilt when `firmware/nano7/iPod_1.1.2_39A10023.ipsw` or `firmware/nano6/iPod_1.2_36B10147.ipsw` is present, or when `NANO7_IPSW` / `NANO6_IPSW` points at those images. |
| `./anachronano build touch4` | `make touch4` | `build/NanoOnTouch4.app`, `qemu-system-arm-nrun`, `pixosync`, helpers |
| `./anachronano test` | `make test` | Host unit tests and Python syntax checks |

Pass `--clean` to `./anachronano build <target>` to rebuild from scratch.

## Installing on iOS

Builds produce the same packages as the Releases page. Choose the install method that matches your iPhone:

| Method | Package to install | Notes |
| --- | --- | --- |
| **LiveContainer** (recommended for non-jailbroken iOS 15–27) | `build/ios27/Anachronano-iOS27.ipa` on iOS 27.1 and later, or `build/se/NanoOnSE.ipa` on iOS 15–27 | Import the `.ipa` into LiveContainer. On iOS 27, copy firmware into `NanoQEMU` (7G) or `NanoQEMU6` (6G). The SE package uses `nano` and `nano6`. |
| **TrollStore** (iOS 14–17.0 or TrollStore-compatible iOS) | `build/se/NanoOnSE.tipa` (auto-JIT) or `build/ios27/Anachronano-iOS27.tipa` (TCTI) | Permanent install with automatic JIT when using `NanoOnSE.tipa` |
| **SideStore / AltStore / Sideloadly / Feather** | `build/ios27/Anachronano-iOS27.ipa` (or `build/se/NanoOnSE.ipa`) | Sign with any Apple ID; `NanoOnSE.ipa` falls back to TCTI automatically if JIT is not active |
| **Xcode / `devicectl`** | `./anachronano build ios-27 --udid <device-UDID>` → `build/ios27/AnachronanoPhone.app` | Optional direct developer signing |

After installing the iOS 27 app, copy the prepared firmware into Files › On My iPhone › Anachronano › `NanoQEMU` (7G) or `NanoQEMU6` (6G). The SE app (named Nano) uses Files › On My iPhone › Nano › `nano` and `nano6`. The build also writes a `.deb` for jailbroken devices.

### iPod touch 4 (armv7, iOS 5.1)

There is no prebuilt package for this device: it needs a jailbreak with OpenSSH, a cross-compilation SDK, and tables generated from your own decrypted RetailOS.

Place an armv7 iPhoneOS SDK (such as Theos's `iPhoneOS9.3.sdk`) at `build/touch4-cross/sdk` (or set `SDK=/path/to/sdk`), along with static armv7 builds of pcre2, libffi, glib, and pixman in `build/touch4-cross/`.

1. Generate native-run site tables from your own decrypted RetailOS image:
   - nano 7G: run `tools/native-run/mksites.py`, `mkfuncs.py`, and `mkiram.py` → `tools/native-run/data/nrun-sites.txt` and `nrun-hints.bin`.
   - nano 6G: run `tools/native-run/mknano6sites.py` → `tools/native-run/data/n6-sites.txt` and `n6-hints.bin`.
2. Run `./anachronano build touch4` to produce `build/NanoOnTouch4.app`.
3. Copy the firmware into the app's data folder: the contents of `build/firmware/nano7/out/` into `Documents/nano`, and the contents of `build/firmware/nano6/out/` into `Documents/nano6`. The app tells you which files are missing.
4. Install over SSH:
   ```sh
   ./tools/install-device.sh 2222          # default port 2222; forward the device's port 22 first (iproxy 2222 22)
   ./tools/native-run/install-app.sh native
   ```
   `install-device.sh` uploads the app to `/Applications/NanoOnTouch4.app` and signs `NanoOnTouch4` **on the device** with its own `/usr/bin/ldid`, because iOS 5.1 only loads the old SHA-1 code directory: a binary signed on a modern Mac with `codesign` (or a recent `ldid`) stops at launch. `install-app.sh` uploads the native-run engine and helpers to `/var/mobile/nanoontouch4/pixo-native`; it reads `build/touch4-cross/device.sh`, a small wrapper you provide that runs one command on the device over SSH.
5. On the device, the app is started with `/var/mobile/nanoontouch4/sblaunch me.aaron.nanoontouch4`.

If you replace the app binary by hand, use the same signature:

```sh
/usr/bin/ldid -S/path/to/NanoOnTouch4.entitlements /Applications/NanoOnTouch4.app/NanoOnTouch4
chmod 755 /Applications/NanoOnTouch4.app/NanoOnTouch4
```
