[Back to Anachronano](../README.md)

English | [简体中文](how-it-works.zh-CN.md)

# How it works

Anachronano runs Apple's original iPod nano 7G (Pixo OS 1.1.2) and 6G (Pixo OS 1.2) firmware on QEMU hardware models.

## Boot sequence

1. Boot ROM: `vrom_skip2.bin` (nano 7G) initializes the chip and verifies the bootloader; `n6g_bootrom.bin` (nano 6G) loads `bootloader-fs.dec` over the modeled USB DFU controller.
2. Bootloader: `N31.bootloader.rb3` (nano 7G) loads RetailOS 1.1.2 from NAND; `bootloader-fs.dec` (nano 6G) streams `osos.dec` into memory and starts RetailOS 1.2.
3. RetailOS: brings up timer, display, touch, and audio drivers, then shows the language picker and Home screen.

Saved state lets the next launch resume immediately. The macOS app keeps it in `~/Library/Application Support/Anachronano/`: `state` for nano 6G and `state7` for nano 7G. `./anachronano run` from a source checkout keeps `state` and `state7` in `tools/nano6-desktop/`. On iOS, each model keeps state in its own folder: `Documents/nano/st` and `Documents/nano6/st` in the Nano app, `NanoQEMU/state` (nano 7G) and `NanoQEMU6/state-osos` (nano 6G) in the Anachronano app.

## Hardware models

`src/coldboot-machine-20261201/` contains two QEMU ARM machines (GPL-2.0-or-later, derived from [NanoEmu](https://github.com/tenspav/NanoEmu)). The nano 7G uses the S5L8740; upstream NanoEmu names it S5L8747, which is the chip in the [Lightning Video Adapter](https://mjtsai.com/blog/2019/08/01/lightning-video-adapters/).

| Component | nano 7G (`nano7`, S5L8740) | nano 6G (`nano6`, S5L8723) |
| --- | --- | --- |
| CPU | ARMv7-A (Cortex-A7 stand-in for Cortex-A5) | ARM1176JZF-S |
| Display | 240×432 LCD | 240×240 LCD, 4 orientations, backlight dimming |
| Touch & input | Single/multi-touch, buttons, accelerometer | 6×6 two-finger multitouch, Volume+/−, Sleep/Wake |
| Storage | FMC/PPN NAND with in-memory COW overlay | mmap FMSS NAND (`N6ND0001` / `N6NZ0001`) with `.idx` index and sparse COW |
| Crypto & media | AES/GID table, PKE, I2S audio, MBX GPU, video decoder | I2S audio, ADSP AAC/MP3, MBX 2D/3D GPU |

Both 64-bit iOS apps carry both machines in one binary: NanoOnSE for iOS 15–27 and Anachronano for iOS 26 and later. Each model has its own data folder: `Documents/nano/` and `Documents/nano6/` in the Nano app, `NanoQEMU/` and `NanoQEMU6/` in the Anachronano app. Switching models saves the running state and closes the app; open it again to start the other model.

## Execution backends

| Device | Execution mode | Why |
| --- | --- | --- |
| iPod touch 4 (ARMv7) | Native user-mode execution (`tools/native-run/`) + QEMU for traps and hardware | Same 32-bit ARMv7 ISA as RetailOS; helpers (`mbxgpu`, `mediadec`, `videodec`) offload GPU and audio/video decoding to iOS 5 |
| iPhone SE (iOS 15–27, arm64) | QEMU TCG JIT or TCTI interpreter (selected at launch) | iOS 15 and later drop 32-bit execution; JIT runs where split-W^X memory is allowed (TrollStore or jailbreak), TCTI runs otherwise |
| iPhone on iOS 26+ (arm64, measured on iPhone 18 Pro) | TCTI threaded interpreter; JIT through StikDebug on a development-signed build | Runs without a jailbreak or JIT entitlement |

## iOS Subsystem for Pixo OS

On iOS 15 and later, NanoOnSE and the Anachronano app connect Pixo OS to iOS through shared memory (`link.shm` / `link6.shm`, `audio.shm`) and public iOS frameworks (`MediaPlayer`, `PhotosUI`, `Contacts`, `EventKit`, `CoreMotion`, `UserNotifications`, `AVFoundation`):

| Integration | nano 7G (Pixo OS 1.1.2) | nano 6G (Pixo OS 1.2) |
| --- | --- | --- |
| Volume, brightness, screen wake | Two-way sync with iOS | Two-way sync via Dialog PMU keys and backlight DAC |
| Battery & charging | Mirrors iOS battery percentage and charging state | Mirrors iOS battery percentage and charger bit into PMU ADC |
| Clock & settings | Host RTC + two-way timezone, 24-hour clock, mono audio, captions, miles/km, timer, stopwatch | Host local RTC + timezone offset sync |
| Audio, Lock Screen & AirPods | Now Playing card (title, artist, artwork, position), remote controls, Apple Music proxy, handoff | Live audio output, Lock Screen Now Playing status |
| Music, photos & videos | Virtual FAT mount (`NANO7_MEDIA`) for music, playlists, artwork, photos, videos | Builds and hot-reloads signed `volume.fat` with music, artwork, and photos |
| Voice memos & Fitness | Live microphone input; exports `.m4a` memos and `.xml` workouts to Files; 50 Hz CoreMotion accelerometer | Exports `.m4a` memos and `.xml` workouts from `nand.n6ov` to Files |
| Contacts, Calendar, Reminders, Notes | Two-way sync via `CNContactStore`, `EKEventStore`, and the `Nano Notes` folder in Files (write-back opt-in) | Not present in nano 6G firmware |

On iPod touch 4 (iOS 5.1), `pixosync` opens copies of iOS's library databases read-only (never modifying live files) and writes Pixo OS databases, artwork, and thumbnails onto the virtual iPod disk. Changes made inside Pixo OS queue up and write back only when write-back is enabled.
