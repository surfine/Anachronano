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

Anachronano runs Apple's original iPod nano 7G firmware (Pixo OS 1.1.2) and iPod nano 6G firmware (Pixo OS 1.2) on macOS and iOS. It is an independent, non-commercial hobby project: free, with no accounts, ads or tracking.

For a music player on iPhone or Apple Watch, get [ClioPod on the App Store](https://apps.apple.com/us/app/cliopod/id6849781247). It requires no firmware.

## In pictures

<p>
  <img src="docs/tour/firmware-home.jpg" width="170" alt="The iPhone app running the original iPod nano 7G firmware, drawing the nano body with its home screen">
  <img src="docs/tour/files.jpg" width="170" alt="Files page with the folders of the virtual nano disk, Apply and Reload from iPod">
  <img src="docs/tour/sync.jpg" width="170" alt="Sync page with Music, Photos, Videos, switches for contacts, calendars, reminders and notes, recordings, timer and stopwatch">
  <img src="docs/tour/nano6-home.jpg" width="170" alt="The iPod nano 6G firmware home screen on the square display">
</p>

<sub>nano 7G in Firmware mode, Files, Sync, and nano 6G. All captured in the iPhone app; the step-by-step walkthrough is in [A tour in screenshots](docs/tour.md).</sub>

## Install a release

Ready-made apps for macOS, iPhone and iPhone SE are on the [Releases](https://github.com/surfine/Anachronano/releases/latest) page. The releases contain no Apple firmware. To get the ready-to-boot firmware folders for both models, follow [What you need & DFU guide](docs/what-you-need.md) and run `./anachronano setup` once with an iPod nano you own. The iPod touch 4 app is built from source only.

Install the package for your device and put the firmware where it reads it. The two firmware folders are `NanoQEMU` for iPod nano 7G and `NanoQEMU6` for iPod nano 6G.

### macOS (Apple Silicon, macOS 14 or later)

1. Download `Anachronano-macOS.zip`, unzip it, and drag `Anachronano.app` into Applications.
2. Put the firmware in `~/Library/Application Support/Anachronano/firmware/`. Copy the folders made by `./anachronano setup` there:
   ```sh
   mkdir -p ~/Library/Application\ Support/Anachronano/firmware
   cp -R build/firmware/nano7/out ~/Library/Application\ Support/Anachronano/firmware/NanoQEMU
   cp -R build/firmware/nano6/out ~/Library/Application\ Support/Anachronano/firmware/NanoQEMU6
   ```
   The app reads `NanoQEMU` and `NanoQEMU6` from that folder, as well as loose files placed there by `./anachronano setup`.
3. Open Anachronano.app and pick iPod nano 7G or 6G. The first launch needs right-click › Open, because the app is signed ad hoc and not notarized.

Saved states stay in `~/Library/Application Support/Anachronano/`.

### iPhone (iOS 27.1 or later)

Install `Anachronano-iOS27.tipa` with TrollStore, or `Anachronano-iOS27.ipa` with LiveContainer, SideStore, AltStore, or Sideloadly. Then, in Files, move the firmware folders made by `./anachronano setup` into the app:

- nano 7G: move `NanoQEMU` to Files › On My iPhone › Anachronano
- nano 6G: move `NanoQEMU6` to Files › On My iPhone › Anachronano

### iPhone SE (iOS 15 to 27)

Download `NanoOnSE.tipa` for TrollStore, `NanoOnSE.ipa` for LiveContainer, SideStore, AltStore, or Sideloadly, or `NanoOnSE.deb`. The app is named Nano. Copy the files from the firmware folders made by `./anachronano setup`:

- nano 7G: copy the files in `NanoQEMU` to Files › On My iPhone › Nano › `nano`
- nano 6G: copy the files in `NanoQEMU6` to Files › On My iPhone › Nano › `nano6`

### iPod touch 4 (iOS 5.1)

There is no prebuilt package. Build it from source: [Build](docs/build.md#ipod-touch-4-armv7-ios-51).

### Verify downloads

Each release includes `SHA256SUMS`. In the folder with the downloaded files, run:

```sh
shasum -a 256 -c SHA256SUMS
```

## Build from source

To use a ready-made app instead, see [Install a release](#install-a-release). To decrypt the firmware yourself, you need a Mac, your own physical iPod nano 6G or 7G (used once in DFU mode to decrypt Apple's official firmware; your iPod's data is never modified), and [wInd3x](https://github.com/freemyipod/wInd3x).

1. Install build tools on your Mac:
   ```sh
   brew install pkg-config meson ninja glib pixman arm-none-eabi-gcc xcodegen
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
4. Build iPhone packages: `./anachronano build ios-27` for iOS 27.1 and later, `./anachronano build ios-se` for iOS 15 to 27. Install them as described under Install a release, and copy the folder created by `setup` into the app's Files folder.

Full DFU button steps, troubleshooting, and the folder for each target are in [What you need](docs/what-you-need.md).

## Platforms and performance

| Platform | How to install | Models | Performance |
| --- | --- | --- | --- |
| macOS (Apple Silicon for the release app; Intel from source) | `Anachronano-macOS.zip`, `build/macos/Anachronano.app`, or `./anachronano run` | nano 6G, nano 7G | Both models boot to the home screen in the packaged app |
| iPhone SE 1st gen (iOS 15.8.8) | `NanoOnSE.tipa`, `.ipa`, or `.deb` | nano 7G, nano 6G | Boots from a saved state to the home screen in about 0.4 s with JIT |
| iPhone on iOS 27.1 and later (measured on iPhone 18 Pro, iOS 27.3) | `Anachronano-iOS27.tipa` or `.ipa` | nano 7G, nano 6G | Idle 21–25% of one core; boot 6.4–7.0 s; pages and lists 52–60 fps; music 38–42 fps; Settings opens with a brief pause |
| iPod touch 4 (iOS 5.1) | Build from source; jailbreak + SSH | nano 7G, nano 6G | 40–60 fps on pages, lists and music; the first moment of a stock app dips briefly |

On an iPhone the iOS 27 app runs on the TCTI threaded interpreter. A development-signed build can switch to JIT through StikDebug instead: boot drops to 3.8–3.9 s, idle to 18–19% of one core, and Settings opens in 0.6 s, while the Clock animates at 45 fps and leaving Music pauses for about 2.8 s. The iOS 27 Simulator uses JIT directly and starts in 4.5 s at 7–8% idle CPU.

## Features

- Share iOS data with Pixo OS: music, playlists, videos, photos, voice memos, Nike + iPod workouts, contacts, calendar, reminders, notes, clock, and selected settings. Optional write-back syncs changes made inside Pixo OS back to iOS.
- Manage the virtual iPod's files without a computer. Anachronano (iOS 27.1 and later): More › Files, plus More › Apps for nano 7G apps. Nano (iPhone SE and iPod touch 4): 控制 › 檔案, with `.nanoapp` and `.autoboot` switches.
- Sync stays the place for music, photos, videos, contacts, calendars, reminders, notes, recordings, and the timer.
- Install community packages: [NanoApps](https://github.com/nfzerox/NanoApps), [napps.store](https://napps.store/#featured), [Themer](https://github.com/ZanuZoss/Themer), [iOSOniPodNano](https://github.com/nfzerox/iOSOniPodNano), [watchOS-but-on-iPod-nano](https://github.com/surfine/watchOS-but-on-iPod-nano), and [OSoniPodNano](https://github.com/Shimku/OSoniPodNano). The sideloaded iOS 27 app installs projects from Files and opens napps.store from More › Apps; the App Store edition installs projects from Files only. The Nano app lists built-in slots and reads custom `plugins/*.json` files. See [Ecosystem](docs/ecosystem.md).

## Known limitations

- FM radio opens, but receives no signal.
- Video playback can drop frames.
- Contacts, Calendar, Reminders, and Notes show Chinese text as pinyin and omit accents and emoji. Contacts must be deleted in iOS.
- Real AirPods and USB sync with iTunes or Finder are untested.
- The App Store edition is in TestFlight; it runs firmware in the interpreter (no JIT), has no in-app app browser, and draws Replica with its own artwork: every Replica bitmap is redrawn from your own firmware's bitmaps by a tracing tool instead of shipping those bitmaps.
- The macOS download is for Apple Silicon and is not notarized; Intel Macs build from source.
- The repository and its releases hold no Apple firmware, disk images, or third-party homebrew binaries; `./anachronano setup` builds the firmware folders from an iPod you own.

## Firmware, Apple and the law

Anachronano ships no Apple firmware, boot ROM or disk image. `./anachronano setup` downloads Apple's public firmware from Apple's servers and decrypts it in DFU mode with an iPod you own, for use on your own devices only. Do not share or publish the decrypted files. What you may do with the software on hardware you own depends on the law where you live.

## Documentation

| Page | Topic |
| --- | --- |
| [A tour in screenshots](docs/tour.md) | The iPhone app screen by screen, with real captures |
| [What you need & DFU guide](docs/what-you-need.md) | How to enter DFU mode, guided setup, and where firmware files go |
| [Build](docs/build.md) | Building for macOS, iPhone SE, iOS 27, and iPod touch 4 |
| [Ecosystem](docs/ecosystem.md) | Managing virtual iPod files and adding community plugins |
| [How it works](docs/how-it-works.md) | Architecture, QEMU machines, and iOS integration |
| [Licenses](licenses/README.md) | MIT, GPL-2.0-or-later, and third-party notices |
| [Privacy Policy](docs/privacy.md) | What the app uses and stores on your device |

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
