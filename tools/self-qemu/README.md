# iOS 27 firmware libraries

`./anachronano build ios-27` builds these libraries and links them into the iOS 27 shell.

The scripts compile QEMU for the phone, apply the in-process glue, and build nanolib from `tools/music-sync`. They write static libraries under `shell/Vendor/NanoQEMU/`.
