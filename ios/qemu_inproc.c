// SPDX-License-Identifier: GPL-2.0-or-later
/* In-process QEMU entry.  Built against the QEMU objects configured with
 * -DNANO_INPROC (system/main.c then exports nano_qemu_entry instead of main),
 * so the app can run the emulator on a background thread without spawning an
 * unsigned binary -- which the device's AMFI rejects. */
extern int nano_qemu_entry(int argc, char **argv);

int nano_qemu_run(int argc, char **argv)
{
    return nano_qemu_entry(argc, argv);
}
