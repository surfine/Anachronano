# Shared music library for the emulated nano 7

Step C1: songs copied from a folder. `make-library-nand.sh <music folder> <out.n7pg>`
builds a cold-boot NAND whose music volume holds those songs and a library the
nano's Music app opens (Artists, Albums, Songs, playback).

How it works:

1. NanoSync's library builder (the `music-sync` folder of `nano7-untether`) is built
   for the host in a scratch folder. It reads the tags of the songs in `Music/` and
   writes the five `iTunes Library.itlp` databases that firmware 1.1.2 expects.
2. The library is signed with the nano's FireWire GUID. The emulated nano reports
   the GUID in the SysInfoExtended of its RAM snapshot; the script reads it from
   there. With a different GUID the Music app reports no music.
3. `tools/coldboot/nandgen4.py` lays out the volume (the NanoApps disk plus the
   music) as sftl pages, as for any cold-boot NAND.

On the device: `nanolib_nand.c` (`nanolib.h`) does the same without Python or the
RAM snapshot. It reads an unbooted NAND (`nand.n7pg` as installed), recovers the
files of its music volume, adds a folder (the songs, plus the `iPod_Control/` that
NanoSync writes), and writes the volume and sftl pages as `nandgen4.py` would. The
GUID comes from the NAND's syscfg page (`FwId`). Host test build:
`cc -O2 -o nanolib nanolib_nand.c nanolib_main.c`. The checks are:

- an empty folder gives back the input NAND byte for byte;
- songs plus a library give the same bytes as `nandgen4.py` on the merged folder.

`nanolib_sync.c` adds `nanolib_make_library`, which is the whole step:

1. writes the GUID file;
2. runs NanoSync's builder on the stage folder;
3. writes the NAND.

`build-nanolib.sh sim|dev` compiles it together with NanoSync's C core into
`Vendor/NanoQEMU/<plat>/libnanolib.a`. The NanoSync source is read from its own
repository (`NANOSYNC_SRC`). Only the `nanolib_*` symbols stay global, so its
SQLite cannot clash with the app's. `build-nanolib.sh mac <out>` builds the same
code as a Mac test tool (`nanolib make <base> <stage> <out>`).

In the self-use app, 真韌體 › 曲庫 (music-note button) lists the DRM-free songs on
the iPhone. These are the music library and songs imported from Files. The chosen
songs are exported to `NanoQEMU/library/Music`, and `nanolib_make_library` writes
`nand.next.n7pg` from `nand.pristine.n7pg`. On the next launch,
`nand.next.n7pg` replaces `nand.n7pg`. The old NAND and device state are kept as
`*.previous`. When there is no `nand.pristine.n7pg`, the app keeps a clone of an
unbooted `nand.n7pg` under that name before it boots it.

Limits:

- Formats are those the nano plays: MP3, AAC, Apple Lossless, WAV, AIFF.
- Apple Music downloads are protected and cannot be copied this way.
- The NAND is built on a Mac. To use it in the app, copy it to
  `Documents/NanoQEMU/nand.n7pg`. The guest then starts from first boot.
