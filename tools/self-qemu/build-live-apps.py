#!/usr/bin/env python3
"""Build the iPhone app's QEMU library with live NanoApps loading.

  build-live-apps.py sim|dev tcg|tcti

Recompiles only the changed files from an existing build tree, in a folder of
its own, and leaves the shared tree and its libraries untouched.
"""
import os, shlex, subprocess, sys
from pathlib import Path

here = Path(__file__).resolve().parent
plat, var = sys.argv[1], sys.argv[2]
main = Path(os.environ.get("NANO_SHARED_ROOT", here.parent.parent)).resolve()
arm = main / "build/se/qemu-src/hw/arm"
tmp = Path(os.environ.get("TMPDIR", "/tmp")) / "selfq" / plat
if var == "tci":
    build = tmp / "qemu-tci"
elif plat == "sim":
    build = tmp / f"qemu-panel-{var}"
else:
    build = main / f"build/se/qemu-{var}"
out = tmp / f"live-{var}"
out.mkdir(parents=True, exist_ok=True)


def edit(text, pairs):
    for old, new in pairs:
        assert text.count(old) == 1, old
        text = text.replace(old, new)
    return text


inc = (here / "nano7_apps_live.inc").read_text()
apps = edit((arm / "nano7_apps.c").read_text(), [
    ("void nano7_apps_init(void)\n", inc + "\nvoid nano7_apps_init(void)\n"),
    ("    if (ap.has_resident || ap.has_apps) {\n        ap.fp = h ? h : 1;\n",
     "    if (ap.has_resident || ap.has_apps) {\n        ap.fp = h ? h : 1;\n"
     "        l_mount(ap.has_resident ? res_host : NULL);\n"),
    ("    g_autofree char *p = g_build_filename(slot_dir, \"apps.fp\", NULL);\n    g_autofree char *t",
     "    if (lv.file) {\n        return ap.fp;       /* the resident catches up */\n    }\n"
     "    g_autofree char *p = g_build_filename(slot_dir, \"apps.fp\", NULL);\n    g_autofree char *t"),
    ("        slot_clear(&ap.slot[i]);\n    }\n}\n", "        slot_clear(&ap.slot[i]);\n    }\n    l_reset();\n}\n"),
    ("    if (r[2]) {\n        AppFile *af", "    if (r[2] && l_launch_open(s, path)) {\n        return done(r, r[0]);\n    }\n    if (r[2]) {\n        AppFile *af"),
    ("        !((s[0] == 'L' || s[0] == 'l') && (s[1] == 'I' || s[1] == 'i'))) {",
     "        !((s[0] == 'L' || s[0] == 'l') && (s[1] == 'I' || s[1] == 'i')) &&\n"
     "        !((s[0] == 'D' || s[0] == 'd') && (s[1] == 'A' || s[1] == 'a'))) {"),
    ("        return low;\n    }\n    g_free(low);", "        return low;\n    }\n    if (l_data(low)) {\n        return low;\n    }\n    g_free(low);"),
    ("    if (r[2]) {\n        AppFile *af", "    if (!r[2] && g_str_has_prefix(path, \"data/\")) {\n        slot_clear(s);\n        return false;\n    }\n    if (r[2]) {\n        AppFile *af"),
    ("    af = g_hash_table_lookup(ap.files, path);", "    if (l_launch_path(k, r, path)) {\n        return true;\n    }\n    af = g_hash_table_lookup(ap.files, path);"),
    ("    if (!ap.fp) {\n        return false;\n    }\n    switch (k) {", "    if (!ap.fp) {\n        return false;\n    }\n    if (l_autoboot(k, r)) {\n        return true;\n    }\n    switch (k) {"),
    ("    s->names = g_hash_table_lookup(ap.dirs, path);", "    s->names = g_hash_table_lookup(ap.dirs, path);\n    if (!strcmp(path, \"apps\")) {\n        l_listed();\n    }"),
])
media = edit((arm / "nano7_media.c").read_text(), [
    ("static bool hook_idle(uint32_t *r)\n",
     "bool nano7_apps_live_wake(void);\nbool nano7_apps_live_hook(uint32_t *r);\n"
     "bool nano7_apps_live_busy(void);\n\nstatic bool hook_idle(uint32_t *r)\n"),
    ("    if (qatomic_read(&ui_wake)) {\n",
     "    if (nano7_apps_live_wake()) {\n        memcpy(m.inj.r, r, sizeof(m.inj.r));\n"
     "        if (nano7_osui_wake(r, m.inj.r, nano7_media_place[NANO7_MEDIA_IDLE])) {\n"
     "            m.inj.stage = 2;\n            return true;\n        }\n    }\n    if (qatomic_read(&ui_wake)) {\n"),
    ("    if (nano7_osui_running()) {\n        return nano7_osui_hook(r);",
     "    if (nano7_apps_live_busy()) {\n        return nano7_apps_live_hook(r);\n    }\n"
     "    if (nano7_osui_running()) {\n        return nano7_osui_hook(r);"),
    ("    if (stage <= SONG_ASKED && nano7_osui_hook(r)) {\n        return true;\n    }\n",
     "    if (stage <= SONG_ASKED && nano7_osui_hook(r)) {\n        return true;\n    }\n"
     "    if (stage <= SONG_ASKED && nano7_apps_live_hook(r)) {\n        return true;\n    }\n"),
])
ui = (arm / "nano7_ui.c").read_text() + """
/* Start the OS again on the disk and library it has now. */
bool nano7_ui_restart(void);
bool nano7_ui_restart(void)
{
    if (!ui || !ui_po_data || ui->pending != UI_NONE || ui_load_first ||
        n7_mode || !runstate_is_running()) {
        return false;
    }
    nano7_ui_set_display(true);
    vm_stop(RUN_STATE_RESTORE_VM);
    nano7_apps_reset();
    nano7_media_after_reboot();
    for (unsigned i = 0; i < ui->nram; ++i) {
        if (strcmp(ui->ram[i].name, "vrom")) {
            memset(memory_region_get_ram_ptr(ui->ram[i].mr), 0,
                   memory_region_size(ui->ram[i].mr));
        }
    }
    ui_poweron_load(false);
    nano7_boost(10000);
    return runstate_is_running();
}
"""
(out / "nano7_apps.c").write_text(apps)
(out / "nano7_media.c").write_text(media)
(out / "nano7_ui.c").write_text(ui)
# nano 6 draws opaque 16-bit layers (full-screen photos) with factor 0 = ONE.
subprocess.run(["patch", "-s", "-o", str(out / "nano7_mbx.c"), str(arm / "nano7_mbx.c"),
                str(here / "nano6-blend.patch")], check=True)
glue = (here / "nano7_iosapp.c").read_text()
if plat in ("dev", "sim"):
    # Both the device and the simulator use the SE glue (nano7_nrun hooks included).
    a = glue.index("    case NANO_APPS:")
    glue = edit((here / "../se/nano7_iosapp.c").read_text(), [
        ("bool nano7_ui_poweron(void);\n", "bool nano7_ui_poweron(void);\nbool nano7_ui_restart(void);\nint nano7_apps_live(int what);\n"),
        ("    case NANO_N6_REBOOT:\n", glue[a:glue.index("    case NANO_N6_REBOOT:")] + "    case NANO_N6_REBOOT:\n"),
    ])
(out / "nano7_iosapp.c").write_text(glue)
(out / "nano7_iosapp.h").write_text((here / "nano7_iosapp.h").read_text())


def cmds(target):
    return subprocess.check_output(["ninja", "-t", "commands", target], cwd=build, text=True).splitlines()


swap = {}
for name in ["nano7_apps", "nano7_media", "nano7_ui", "nano7_mbx", "nano7_iosapp"]:
    obj = f"libqemu-arm-softmmu.fa.p/hw_arm_{name}.c.o"
    t = shlex.split(cmds(obj)[-1])
    new, i = [], 0
    while i < len(t):
        x = t[i]
        if x in ("-MQ", "-MF"):
            i += 2
            continue
        if x == "-MD":
            i += 1
            continue
        if x == obj:
            x = str(out / f"{name}.o")
        elif x.endswith(f"hw/arm/{name}.c"):
            new += ["-iquote", str(arm)]
            x = str(out / f"{name}.c")
        new.append(x)
        i += 1
    subprocess.run(new, cwd=build, check=True)
    swap[obj] = str(out / f"{name}.o")

link = [l for l in cmds("qemu-system-arm") if "-o qemu-system-arm-unsigned" in l or "-o qemu-system-arm " in l][-1]
objs = []
for tok in shlex.split(link):
    if "system_main.c.o" in tok:
        continue
    if tok.endswith(".o"):
        objs.append(swap.get(tok, tok))
    elif tok.endswith(".fa"):
        objs += ["-force_load", tok]
    elif tok.endswith(".a") or tok.startswith("-L"):
        objs.append(tok)
    elif tok.startswith("-l") and tok not in ("-lz", "-lresolv", "-liconv", "-lbz2", "-lm", "-lpthread", "-lutil", "-ldl", "-lobjc"):
        objs.append(tok)
assert all(v in objs for v in swap.values())
pre = "_nano_" if var == "tcg" else f"_nano{var}_"
lib = "libnanoqemu.a" if var == "tcg" else f"libnanoqemu_{var}.a"
exp = out / "nano.exp"
exp.write_text("\n".join(pre + s for s in [
    "qemu_main", "ios_set_frame_cb", "ios_set_surface_cb", "ios_touch", "ios_multitouch",
    "ios_button", "ios_control", "ios_quit", "ios_set_paused", "ios_save_state",
    "ios_save_and_pause", "jit_rx_alloc"]) + "\n")
pv = ["ios-simulator", "27.0", "27.0"] if plat == "sim" else ["ios", "15.0", "15.0"]
o = str(out / "nanoqemu.o")
subprocess.run(["xcrun", "ld", "-r", "-arch", "arm64", "-platform_version", *pv, "-o", o, *objs,
                "-exported_symbols_list", str(exp)], cwd=build, check=True)
vendor = Path(os.environ["NANO_VENDOR_DIR"]) if os.environ.get("NANO_VENDOR_DIR") else here / "../../watch/NanoOnWatch/Vendor/NanoQEMU"
dest = vendor / plat / lib
dest.parent.mkdir(parents=True, exist_ok=True)
(out / lib).unlink(missing_ok=True)
subprocess.run(["xcrun", "ar", "rcs", str(out / lib), o], check=True)
dest.unlink(missing_ok=True)
subprocess.run(["cp", "-c", str(out / lib), str(dest)], check=True)
print("->", dest.resolve())
