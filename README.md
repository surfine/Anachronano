<h1 align="center">Anachronano</h1>

<p align="center"><b>Run original iPod nano 7G and 6G firmware on iOS and macOS</b></p>

<p align="center">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-555"></a>
  <a href="LICENSE"><img alt="QEMU parts: GPL-2.0-or-later" src="https://img.shields.io/badge/qemu-GPL--2.0--or--later-555"></a>
</p>

<p align="center"><b>English</b> | <a href="README.zh-CN.md">简体中文</a></p>

<p align="center">
  <img src="docs/hero.jpg" width="820" alt="Three devices on black leather: a real iPod nano 7G, a white iPhone SE running the nano home screen, and a black iPod touch 4 playing music in the nano music player">
  <br>
  <sub>Left: a real iPod nano 7G. Center and right: an iPhone SE and an iPod touch 4 running the nano's own firmware.</sub>
</p>

Anachronano runs Apple's original iPod nano 7G firmware (Pixo OS 1.1.2) and iPod nano 6G firmware (Pixo OS 1.2) on macOS and iOS.

For a music player on iPhone or Apple Watch, get [ClioPod on the App Store](https://apps.apple.com/us/app/cliopod/id6849781247). It requires no firmware.

## Quick start

You need a Mac, your own physical iPod nano 6G or 7G (used once in DFU mode to decrypt Apple's official firmware; your iPod's data is never modified), and [wInd3x](https://github.com/freemyipod/wInd3x).

1. Install build tools on your Mac:
   ```sh
   brew install pkg-config meson ninja glib pixman arm-none-eabi-gcc
   ```
2. Run the guided setup wizard. It downloads Apple's official firmware, tells you which buttons to hold for DFU mode, detects DFU over USB, decrypts the firmware, and builds your boot folder:
   ```sh
   ./anachronano setup
   ```
3. Build and launch on macOS (or build for iPhone):
   ```sh
   ./anachronano build macos
   ./anachronano run --model nano6    # or --model nano7
   ```

To run on iPhone, build an iOS package (`./anachronano build ios-27` for iOS 27, or `./anachronano build ios-se` for the iOS 15–27 SE package), install it via **LiveContainer**, **TrollStore**, **SideStore**, **AltStore**, or **Sideloadly**, and copy the folder created by `setup` into the app's Files folder. iOS 27 uses `NanoQEMU` and `NanoQEMU6`. The SE and iPod touch 4 apps use `nano` and `nano6`.

Full DFU button steps and troubleshooting are in [What you need](docs/what-you-need.md).

## Platforms and performance

| Platform | How to install | Models | Performance |
| --- | --- | --- | --- |
| macOS (Apple Silicon / Intel) | `./anachronano run` or `build/macos/Anachronano.app` | nano 6G, nano 7G | Not retested on the unified source tree |
| iPod touch 4 (iOS 5.1) | Jailbreak + SSH (`./anachronano build touch4`) | nano 6G, nano 7G | Not retested on the unified source tree |
| iPhone SE 1st gen (iOS 15.8.8) | TrollStore (`NanoOnSE.tipa`) | nano 7G, nano 6G | Not retested on the unified source tree |
| iPhone 18 Pro (iOS 27) | LiveContainer / SideStore / AltStore (`Anachronano-iOS27.ipa`) or TrollStore (`.tipa`) | nano 7G, nano 6G | Not retested on the unified source tree |

## Features

- Share iOS data with Pixo OS: music, playlists, videos, photos, voice memos, Nike + iPod workouts, contacts, calendar, reminders, notes, clock, and selected settings. Optional write-back syncs changes made inside Pixo OS back to iOS.
- Manage virtual iPod files from Files, a separate entry from Sync. iOS 27: More › Files. iPhone SE and iPod touch 4: Controls › Files. Browse, import, export, delete, toggle `.nanoapp` and `.autoboot`, and apply changes to the virtual disk.
- Sync stays the place for music, photos, videos, contacts, calendars, reminders, notes, recordings, and the timer.
- Install community packages through built-in plugin slots or custom `plugins/*.json` descriptors: [NanoApps](https://github.com/nfzerox/NanoApps), [napps.store](https://napps.store/#featured), [Themer](https://github.com/ZanuZoss/Themer), [iOSOniPodNano](https://github.com/nfzerox/iOSOniPodNano), [watchOS-but-on-iPod-nano](https://github.com/surfine/watchOS-but-on-iPod-nano), and [OSoniPodNano](https://github.com/Shimku/OSoniPodNano).

## Known limitations

- FM radio opens, but receives no signal.
- Video playback can drop frames.
- Contacts, Calendar, Reminders, and Notes show Chinese text as pinyin and omit accents and emoji. Contacts must be deleted in iOS.
- Real AirPods and USB sync with iTunes or Finder are untested.
- No App Store build exists.
- No Apple firmware, disk images, or third-party homebrew binaries are included.

## Documentation

| Page | Topic |
| --- | --- |
| [What you need & DFU guide](docs/what-you-need.md) | How to enter DFU mode, guided setup, and output file paths |
| [Build](docs/build.md) | Building for macOS, iPhone SE, iOS 27, and iPod touch 4 |
| [Ecosystem](docs/ecosystem.md) | Managing virtual iPod files and adding community plugins |
| [How it works](docs/how-it-works.md) | Architecture, QEMU machines, and iOS integration |
| [Licenses](licenses/README.md) | MIT, GPL-2.0-or-later, and third-party notices |

## Credits

- [tenspav](https://github.com/tenspav): [NanoEmu](https://github.com/tenspav/NanoEmu) (GPL-2.0-or-later base for the nano 7G machine)
- [QEMU](https://www.qemu.org)
- [freemyipod](https://github.com/freemyipod): [wInd3x](https://github.com/freemyipod/wInd3x) (with gsch's S5Late exploit)
- [nfzerox](https://github.com/nfzerox): [NanoApps](https://github.com/nfzerox/NanoApps), [iOSOniPodNano](https://github.com/nfzerox/iOSOniPodNano)
- [napps.store](https://napps.store/#featured), [Themer](https://github.com/ZanuZoss/Themer), [watchOS-but-on-iPod-nano](https://github.com/surfine/watchOS-but-on-iPod-nano), [OSoniPodNano](https://github.com/Shimku/OSoniPodNano)
- Danilo Fragoso ([n7airpods](https://github.com/danfragoso/n7airpods), MIT), Alex Buldiei (ipodsync, MIT), Kate Temkin (UTM TCTI, MIT), hashab (public domain), [minimp3](https://github.com/lieff/minimp3) (CC0 1.0)

iPod, iPod nano, iPhone, and iOS are trademarks of Apple Inc. This project is not affiliated with Apple.

## License

Original code is [MIT](LICENSE). QEMU machine models and patches are [GPL-2.0-or-later](licenses/README.md).
