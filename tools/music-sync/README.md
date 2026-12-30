# Drag-and-drop music for the iPod nano 7G

Copy music files into `Music/` on the nano from any computer, eject, and the iPod rebuilds
its own library, covers included, before the Music app loads it. No iTunes.

This folder is the source of the library builder. Installing it is one command; see
[Part 3 of the main guide](../README.md#part-3-drag-and-drop-music).

## What it does

After a USB session ends, the slot-B loader runs the builder (`/Apps/Data/NanoSync/core.hbapp`)
just before the firmware reloads its music library. The builder:

- lists `Music/`, `Audiobooks/` and `iPod_Control/Music/` (songs iTunes put on the nano
  earlier stay in the library);
- reads tags: ID3v2 and Xing/LAME headers from MP3, MP4 atoms from M4A/M4B/AAC, plain
  headers from WAV and AIFF. A file with no tags is filed by its folder and file name;
- takes one cover per album from the picture embedded in its files (JPEG or PNG; the first
  file of the album that has one is used for all of them) and writes the nano's four
  thumbnail sizes. A separate `cover.jpg` in the folder is not used;
- reads playlists from `.m3u` / `.m3u8` files in `Playlists/`. One song path per line,
  relative to the playlist or from the nano's root. `#PLAYLIST:<name>` sets the name, and
  `#EXTINF:<seconds>,<artist> - <title>` helps find a song whose file name the firmware
  garbled. The matching rules are at the top of `csrc/ns_playlist.c`;
- writes the five SQLite files of the nano's library in the schema this firmware expects
  (`schema/` came from a database iTunes wrote for firmware 1.1.2) and signs
  `Locations.itdb` with the nano's FireWire GUID (`hashab/`);
- carries play counts over from the previous library.

Files in `Audiobooks/` are filed as audiobooks: one book per album tag, resume position
remembered. Deleting a file from the nano removes it from the library at the next sync.

The second and later syncs are incremental: an unchanged nano is detected from one
directory listing, and a new song costs a tag read plus, for a new album, one cover.
Measured on the test nano: a full rebuild of 108 songs in 10 albums took 10 seconds, of
which 8 were covers.

## Files on the nano

| Path | |
|---|---|
| `/Apps/Data/NanoSync/core.hbapp` | The builder. |
| `/Apps/Data/NanoSync/guid.txt` | The nano's FireWire GUID, 16 hex digits (its USB serial). The signature is keyed to it; with a wrong or missing GUID the iPod rejects the library ("No music") and leaves the files alone. |
| `/Apps/Data/NanoSync/auto.txt` | Log of the last sync. Ends with `END`. |
| `/Apps/Data/NanoSync/autosync.running` | Exists only while a sync runs. If one is ever left behind by an interrupted sync, auto-sync stays off until you delete it. |
| `/Apps/Data/NanoSync/cache.bin`, `manifest.bin` | The incremental cache. Safe to delete: the next sync is a full rebuild. |
| `/Apps/Data/NanoSync/import_stats.tsv` | Optional: play counts to import from an old library (format at `import_stats` in `csrc/ns_lib.c`). |

## Limits

- The iPod plays MP3, AAC, Apple Lossless, WAV and AIFF. It does not play FLAC or Ogg.
- The firmware's own folder listing drops bytes from long file names that contain accents,
  CJK or emoji. Such files still play; a playlist line may need `#EXTINF` to find them.
- Composer shows as "Unknown Composer" unless the file has a composer tag.
- In the Audiobooks list the iPod labels the files of a multi-file book "CD 1 Track 3"
  rather than by their titles. That text is the firmware's own.
- It has not been tried on a nano that is also synced with iTunes. Pick one.

## Layout

| | |
|---|---|
| `csrc/` | The portable C core: tags, covers (a low-memory JPEG decoder and a streaming PNG decoder), the library writer, artwork database, incremental cache. |
| `app/nanosync-core/` | The headless build the loader runs. |
| `hashab/` | The HashAB signature, from [dstaley/hashab](https://github.com/dstaley/hashab). |
| `schema/` | The library schema and its fixed rows; `tools/gen_schema.py` embeds them in `csrc/ns_schema.c`. |
| `third_party/` | SQLite 3.46.1, miniz, stb_image. |
| `tests/` | Decoder and tag tests, fuzz harnesses. See `tests/README.md`. |

The loader side is `nanoapps/system/silver_resident/probe.c`: it watches the firmware's
library-path requests, and on the first one after a USB session it loads the builder, runs
it on its own stack, and lets the firmware carry on with the new library.

## Building

The release file is in `untether/artifacts/device/Data/NanoSync/` and the installer uses
that; you only need to build to change something.

```sh
scripts/build-music-sync.sh        # from the repository root
```

It needs `arm-none-eabi-gcc` with newlib (Debian/Ubuntu: `gcc-arm-none-eabi` and
`libnewlib-arm-none-eabi`). With GCC 13.2 it reproduces the released file byte for byte.

To test changes without an iPod, `make -C csrc -f Makefile.host` builds `nanosync` (the core
as a normal program: `build-host/nanosync /path/to/a/folder/laid/out/like/the/nano`) and
`nanosim`, the same core against a model of the nano's heap under AddressSanitizer.
