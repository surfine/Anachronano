#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Apply iPhone SE (arm64 iOS 15) app glue and TCTI patches to a QEMU 8.2.7 tree.

    apply-se.py <qemu-src>

Idempotent. Syncs the machine model from src/coldboot-machine-20261201/,
installs nano7_iosapp.c/.h, adds nano7_ui_save_now() and frame-push hook in
hw/arm/nano7_ui.c, disables MAP_JIT for interpreter builds in tcg/region.c,
and applies tools/se/tcti/apply.py.
"""
import pathlib
import shutil
import subprocess
import sys

src = pathlib.Path(sys.argv[1])
here = pathlib.Path(__file__).resolve().parent
repo = here.parent.parent

subprocess.run([sys.executable, str(here / "nano6-semi.py"), str(src)], check=True)
machine = repo / "src/coldboot-machine-20261201"
arm = src / "hw/arm"
# Some files (notably nano7_ui.c) already carry ordered cross-build
# patches before qemu-hooks.py. Use the same source boundary as native-run.
native = (repo / "tools/native-run/build.sh").read_text()
shared = native.split("for f in nano7_clock.c ", 1)[1].split("; do", 1)[0].split()
cross = repo / "build/touch4-cross/qemu-8.2.7/hw/arm"
for source in machine.glob("nano7*.[ch]"):
    dest = arm / source.name
    if source.name != "nano7_clock.c" and source.name not in shared and (cross / source.name).is_file():
        source = cross / source.name
    if source.is_file() and (not dest.exists() or source.read_bytes() != dest.read_bytes()):
        shutil.copyfile(source, dest)
for source in sorted(machine.glob("nano6*.[ch]")):
    dest = arm / source.name
    if source.is_file() and (not dest.exists() or source.read_bytes() != dest.read_bytes()):
        shutil.copyfile(source, dest)
shutil.copytree(machine / "hashab", arm / "hashab", dirs_exist_ok=True)
for name in ("nano7_nrun.c", "nano7_nrun.h", "nano7_sfb.c", "nano7_sfb.h",
             "nano7_lz.h", "nano7_fn.h"):
    shutil.copyfile(repo / "tools/native-run/src" / name, arm / name)

# Re-apply qemu-hooks.py (idempotent) so PMU standby/wake & state hooks stay intact.
subprocess.run([sys.executable, str(repo / "tools/native-run/qemu-hooks.py"), str(src)],
               check=True)

for f in ("nano7_iosapp.c", "nano7_iosapp.h"):
    shutil.copyfile(here / f, src / "hw/arm" / f)

kc = src / "hw/arm/Kconfig"
t = kc.read_text()
if "config NANO7\n" not in t:
    t = t.rstrip() + "\n\nconfig NANO6\n    bool\n\nconfig NANO7\n    bool\n"
    kc.write_text(t)
elif "config NANO6" not in t:
    kc.write_text(t.replace("config NANO7\n", "config NANO6\n    bool\n\nconfig NANO7\n", 1))

dm = src / "configs/devices/arm-softmmu/default.mak"
t = dm.read_text()
if "CONFIG_NANO7=y" not in t:
    t = t.rstrip() + "\nCONFIG_NANO6=y\nCONFIG_NANO7=y\n"
    dm.write_text(t)
elif "CONFIG_NANO6=y" not in t:
    dm.write_text(t.replace("CONFIG_NANO7=y", "CONFIG_NANO6=y\nCONFIG_NANO7=y", 1))

mb = src / "hw/arm/meson.build"
t = mb.read_text()
if "CONFIG_NANO6" not in t:
    assert "arm_ss.add(when: 'CONFIG_NANO7'" in t, "meson NANO7 anchor not found"
    t = t.replace(
        "arm_ss.add(when: 'CONFIG_NANO7'",
        "arm_ss.add(when: 'CONFIG_NANO6', if_true: files('nano6.c', 'nano6_i2c.c', 'nano6_fmss.c', 'nano6_chipid.c', 'nano6_lcd.c', 'nano6_touch.c', 'nano7_vic.c', 'nano7_pl080.c'))\narm_ss.add(when: 'CONFIG_NANO7'",
        1,
    )
    mb.write_text(t)
if "nano7_iosapp.c" not in t:
    if "'nano7_nrun.c', 'nano7_sfb.c'))" in t:
        t = t.replace("'nano7_nrun.c', 'nano7_sfb.c'))",
                      "'nano7_nrun.c', 'nano7_sfb.c', 'nano7_iosapp.c'))", 1)
    else:
        t = t.replace("'nano7_nrun.c'))",
                      "'nano7_nrun.c', 'nano7_iosapp.c'))", 1)
    assert "nano7_iosapp.c" in t, "meson anchor not found"
    mb.write_text(t)

rg = src / "tcg/region.c"
t = rg.read_text()
MARK = "/* NANO_SELF_IOS jit hook */"
if MARK not in t:
    anchor = """    /* Map the read-write portion via normal anon memory. */
    if (!alloc_code_gen_buffer_anon(size, PROT_READ | PROT_WRITE,"""
    hook = MARK + """
#ifdef NANO_SELF_IOS
    {
        extern void *(*nano_jit_rx_alloc)(size_t size);
        void *rx = nano_jit_rx_alloc ? nano_jit_rx_alloc(size) : NULL;

        if (rx) {
            mach_vm_address_t rw = 0;

            ret = mach_vm_remap(mach_task_self(), &rw, size, 0,
                                VM_FLAGS_ANYWHERE, mach_task_self(),
                                (mach_vm_address_t)rx, false,
                                &cur_prot, &max_prot, VM_INHERIT_NONE);
            if (ret != KERN_SUCCESS ||
                vm_protect(mach_task_self(), rw, size, false,
                           VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) {
                error_setg(errp, "remap of debugger JIT region failed");
                return -1;
            }
            region.start_aligned = (void *)rw;
            region.total_size = size;
            tcg_splitwx_diff = (mach_vm_address_t)rx - rw;
            return PROT_READ | PROT_WRITE;
        }
    }
#endif
"""
    assert anchor in t, "region.c anchor not found"
    t = t.replace(anchor, hook + anchor, 1)
    rg.write_text(t)

t = rg.read_text()
old = """#if defined(CONFIG_DARWIN) && !defined(__arm__)
    /* Applicable to both iOS and macOS (Apple Silicon). */"""
new = """#if defined(CONFIG_DARWIN) && !defined(__arm__) && !defined(CONFIG_TCG_INTERPRETER)
    /* Applicable to both iOS and macOS (Apple Silicon). */"""
if new not in t:
    assert old in t, "MAP_JIT anchor not found"
    rg.write_text(t.replace(old, new, 1))

# strchrnul is iOS 18.4+ only; guard at source so meson reconfigure never breaks iOS 15 builds.
cu_h = src / "include/qemu/cutils.h"
t = cu_h.read_text()
if "#if defined(HAVE_STRCHRNUL) && !defined(NANO_SELF_IOS)" not in t:
    assert "#ifdef HAVE_STRCHRNUL\nstatic inline const char *qemu_strchrnul" in t, "cutils.h anchor not found"
    cu_h.write_text(t.replace(
        "#ifdef HAVE_STRCHRNUL\nstatic inline const char *qemu_strchrnul",
        "#if defined(HAVE_STRCHRNUL) && !defined(NANO_SELF_IOS)\nstatic inline const char *qemu_strchrnul",
        1,
    ))
cu_c = src / "util/cutils.c"
t = cu_c.read_text()
if "#if !defined(HAVE_STRCHRNUL) || defined(NANO_SELF_IOS)" not in t:
    assert "#ifndef HAVE_STRCHRNUL\nconst char *qemu_strchrnul" in t, "cutils.c anchor not found"
    cu_c.write_text(t.replace(
        "#ifndef HAVE_STRCHRNUL\nconst char *qemu_strchrnul",
        "#if !defined(HAVE_STRCHRNUL) || defined(NANO_SELF_IOS)\nconst char *qemu_strchrnul",
        1,
    ))

ui = src / "hw/arm/nano7_ui.c"
t = ui.read_text()
if "nano_ios_guest_frame" not in t:
    old = """void nano7_ui_frame(const uint32_t *frame)
{
"""
    assert old in t, "nano7_ui_frame anchor not found"
    t = t.replace(old, old + """#ifdef NANO_SELF_IOS
    nano_ios_guest_frame(ui && ui->dark ? NULL : frame);
#endif
""", 1)
    old = """        ui->frame = on ? ui->lcd : NULL;
"""
    assert old in t, "nano7_ui_set_display anchor not found"
    t = t.replace(old, old + """#ifdef NANO_SELF_IOS
        nano_ios_guest_frame(on ? ui->lcd : NULL);
#endif
""", 1)
    old = '#include "nano7_ui.h"\n'
    assert old in t
    t = t.replace(old, old + '#ifdef NANO_SELF_IOS\n#include "nano7_iosapp.h"\n#endif\n', 1)
    ui.write_text(t)

t = ui.read_text()
if "nano7_ui_save_sync" not in t:
    if "nano7_ui_save_now" not in t:
        anchor = "void nano7_ui_standby(void)\n{\n    ui_request(UI_STANDBY);\n}\n"
        assert anchor in t, "nano7_ui_standby anchor not found"
        t = t.replace(anchor, anchor + """
void nano7_ui_save_now(void)
{
    if (ui && ui->pending == UI_NONE && runstate_is_running()) {
        ui_request(UI_SAVE);
    }
}
""", 1)
    anchor2 = "void nano7_ui_save_now(void)\n{\n    if (ui && ui->pending == UI_NONE && runstate_is_running()) {\n        ui_request(UI_SAVE);\n    }\n}\n"
    assert anchor2 in t, "nano7_ui_save_now anchor not found"
    t = t.replace(anchor2, anchor2 + """
bool nano7_ui_save_sync(bool pause_after)
{
    if (!ui) {
        return false;
    }
    bool ok = ui_save_state("slot0");
    if (pause_after && runstate_is_running()) {
        vm_stop(RUN_STATE_PAUSED);
    }
    return ok;
}
""", 1)
    ui.write_text(t)

# Install the boot controls in the same translation unit as the synchronous
# snapshot helpers. The touch 4 and standalone desktop builds stay unchanged.
modes = here / "nano7_modes.inc"
shutil.copyfile(modes, arm / modes.name)
t = ui.read_text()
if '#include "nano7_modes.inc"' not in t:
    ui.write_text(t + '\n#ifdef NANO_SELF_IOS\n#include "nano7_modes.inc"\n#endif\n')
    t = ui.read_text()

if "bool nano7_ui_checkpoint(" not in t:
    ui.write_text(t + """
bool nano7_ui_checkpoint(bool load);
bool nano7_ui_checkpoint(bool load)
{
    if (!ui || ui->pending != UI_NONE || !runstate_is_running()) {
        return false;
    }
    return load ? ui_load_state("manual") : ui_save_state("manual");
}
""")
subprocess.run([sys.executable, str(here / "tcti/apply.py"), str(src)], check=True)

# B2.2: TCG direct calls to native arm64 C hot functions (nano7_fn.h) on SE.
hh = src / "target/arm/helper.h"
t = hh.read_text()
if "DEF_HELPER_2(nano7_fn," not in t:
    anchor = "DEF_HELPER_2(nano7_media, void, env, i32)\n"
    assert anchor in t, "helper.h anchor not found"
    hh.write_text(t.replace(anchor, anchor +
        "#ifdef NANO_SELF_IOS\nDEF_HELPER_2(nano7_fn, void, env, i32)\n#endif\n", 1))

oh = src / "target/arm/tcg/op_helper.c"
t = oh.read_text()
if "HELPER(nano7_fn)" not in t:
    anchor = "void HELPER(wfi)(CPUARMState *env, uint32_t insn_len)\n"
    assert anchor in t, "op_helper.c anchor not found"
    fn_helper = """#ifdef NANO_SELF_IOS
bool nano7_se_fn_hook(uint32_t k, uint32_t *r, uint32_t *psr, bool mmu_on);
void HELPER(nano7_fn)(CPUARMState *env, uint32_t k)
{
    uint32_t psr = cpsr_read(env);
    bool mmu_on = (arm_sctlr(env, arm_current_el(env)) & SCTLR_M) != 0;
    if (nano7_se_fn_hook(k, env->regs, &psr, mmu_on)) {
        cpsr_write(env, psr, CPSR_NZCV, CPSRWriteRaw);
        env->thumb = env->regs[14] & 1;
        env->regs[15] = env->regs[14] & ~1u;
        env_cpu(env)->exception_index = -1;
        cpu_loop_exit(env_cpu(env));
    }
}
#endif

"""
    oh.write_text(t.replace(anchor, fn_helper + anchor, 1))

tr = src / "target/arm/tcg/translate.c"
t = tr.read_text()
if "gen_helper_nano7_fn" not in t:
    a_thumb = "    if (pc == 0x0840480e &&\n"
    assert a_thumb in t, "translate.c thumb anchor not found"
    thumb_hook = """#ifdef NANO_SELF_IOS
    if (pc == 0x0842d76c &&
        arm_ldl_code(env, &dc->base, pc, dc->sctlr_b) == 0xb5004613) {
        gen_helper_nano7_fn(tcg_env, tcg_constant_i32(0));
    } else if (pc == 0x08167ea4 &&
        arm_ldl_code(env, &dc->base, pc, dc->sctlr_b) == 0x5ffce92d) {
        gen_helper_nano7_fn(tcg_env, tcg_constant_i32(1));
    } else if (pc == 0x08167f7a &&
        arm_ldl_code(env, &dc->base, pc, dc->sctlr_b) == 0x5ffce92d) {
        gen_helper_nano7_fn(tcg_env, tcg_constant_i32(2));
    } else if (pc == 0x08586c00 &&
        arm_ldl_code(env, &dc->base, pc, dc->sctlr_b) == 0x4ff0e92d) {
        gen_helper_nano7_fn(tcg_env, tcg_constant_i32(3));
    }
#endif
"""
    t = t.replace(a_thumb, thumb_hook + a_thumb, 1)
    a_arm = "    dc->pc_curr = pc;\n    insn = arm_ldl_code(env, &dc->base, pc, dc->sctlr_b);\n"
    assert a_arm in t, "translate.c arm anchor not found"
    arm_hook = a_arm + """#ifdef NANO_SELF_IOS
    if (pc == 0x0842af54 && insn == 0xe92d4010) {
        gen_helper_nano7_fn(tcg_env, tcg_constant_i32(4));
    } else if (pc == 0x0842afc4 && insn == 0xe92d4010) {
        gen_helper_nano7_fn(tcg_env, tcg_constant_i32(5));
    } else if (pc == 0x0842dc10 && insn == 0xe92d4010) {
        gen_helper_nano7_fn(tcg_env, tcg_constant_i32(6));
    } else if (pc == 0x0842d6e0 && insn == 0xe3520003) {
        gen_helper_nano7_fn(tcg_env, tcg_constant_i32(7));
    }
#endif
"""
    t = t.replace(a_arm, arm_hook, 1)
    tr.write_text(t)

print("applied SE patches to", src)
