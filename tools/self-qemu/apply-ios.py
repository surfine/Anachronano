#!/usr/bin/env python3
"""Apply the self-use iPhone changes to a clone of the QEMU 8.2.7 tree.

    apply-ios.py <qemu-src>

Idempotent. Changes:
  * hw/arm: add nano7_iosapp.c/.h (app glue, compiled only with
    -DNANO_SELF_IOS) to the nano 7 machine's file list;
  * hw/arm/nano7_ui.c: hand each panel frame to the app (nano_ios_guest_frame)
    and add nano7_ui_save_now()/nano7_ui_save_sync() for saving slot0;
  * tcg/tci.c: TLB fast path for guest memory and direct helper calls;
  * tcg/aarch64-tcti: the threaded interpreter (tcti/apply.py);
  * tcg/region.c: no MAP_JIT for the interpreter build; on Darwin, if the app supplies nano_jit_rx_alloc, take the
    executable half of the split W^X JIT buffer from it and alias a writable
    view onto the same pages (iOS with TXM: only a debugger can make RX).
"""
import pathlib
import shutil
import sys

src = pathlib.Path(sys.argv[1])
here = pathlib.Path(__file__).resolve().parent

for f in ("nano7_iosapp.c", "nano7_iosapp.h"):
    shutil.copyfile(here / f, src / "hw/arm" / f)

mb = src / "hw/arm/meson.build"
t = mb.read_text()
if "nano7_iosapp.c" not in t:
    if "'nano7_nrun.c', 'nano7_sfb.c'))" in t:
        t = t.replace("'nano7_nrun.c', 'nano7_sfb.c'))",
                      "'nano7_nrun.c', 'nano7_sfb.c', 'nano7_iosapp.c'))", 1)
    else:
        t = t.replace("'nano7_nrun.c'))", "'nano7_nrun.c', 'nano7_iosapp.c'))", 1)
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
# The interpreter never executes the buffer: do not ask for MAP_JIT, which an
# iOS app without the JIT entitlement cannot get (mmap fails, QEMU exits).
t = rg.read_text()
old = """#if defined(CONFIG_DARWIN) && !defined(__arm__)
    /* Applicable to both iOS and macOS (Apple Silicon). */"""
new = """#if defined(CONFIG_DARWIN) && !defined(__arm__) && !defined(CONFIG_TCG_INTERPRETER)
    /* Applicable to both iOS and macOS (Apple Silicon). */"""
if new not in t:
    assert old in t, "MAP_JIT anchor not found"
    rg.write_text(t.replace(old, new, 1))

# Every frame the guest's panel shows goes to the app as it is shown
# (nano_ios_guest_frame), instead of the app polling the console.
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

# Save slot0 on demand (backgrounding / scene transitions). Mirrors
# tools/se/apply-se.py; the app calls these from nano7_iosapp.c.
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

# TCI (the build without JIT), two changes that do what the JIT backend does:
#  * guest loads and stores first try the TLB (tci_fast_ld/st, set by
#    nano7_iosapp.c, which knows the target's page size); a hit is a direct
#    host access, anything else (flags, unaligned, MMIO, byte swap) takes the
#    original slow path;
#  * helpers whose arguments and result are all integers or pointers are
#    called directly instead of through libffi.
tci = src / "tcg/tci.c"
t = tci.read_text()
if "tci_fast_ld" not in t:
    old = """static uint64_t tci_qemu_ld(CPUArchState *env, uint64_t taddr,
                            MemOpIdx oi, const void *tb_ptr)
{
    MemOp mop = get_memop(oi);
    uintptr_t ra = (uintptr_t)tb_ptr;
"""
    assert old in t, "tci_qemu_ld anchor"
    t = t.replace(old, """bool (*tci_fast_ld)(CPUArchState *env, uint64_t addr, MemOpIdx oi,
                    uint64_t *val);
bool (*tci_fast_st)(CPUArchState *env, uint64_t addr, uint64_t val,
                    MemOpIdx oi);

""" + old + """    uint64_t fast;

    if (tci_fast_ld && tci_fast_ld(env, taddr, oi, &fast)) {
        return fast;
    }
""", 1)
    old = """static void tci_qemu_st(CPUArchState *env, uint64_t taddr, uint64_t val,
                        MemOpIdx oi, const void *tb_ptr)
{
    MemOp mop = get_memop(oi);
    uintptr_t ra = (uintptr_t)tb_ptr;
"""
    assert old in t, "tci_qemu_st anchor"
    t = t.replace(old, old + """
    if (tci_fast_st && tci_fast_st(env, taddr, val, oi)) {
        return;
    }
""", 1)
    old = """                /* Helper functions may need to access the "return address" */
                tci_tb_ptr = (uintptr_t)tb_ptr;
                ffi_call(cif, func, stack, call_slots);
"""
    assert old in t, "ffi_call anchor"
    t = t.replace(old, """                /* Helper functions may need to access the "return address" */
                tci_tb_ptr = (uintptr_t)tb_ptr;
                if (tci_direct_call(cif, func, stack, len)) {
                    /* the result is in stack[0], as ffi_call leaves it */
                } else {
                    ffi_call(cif, func, stack, call_slots);
                }
""", 1)
    old = """#if TCG_TARGET_REG_BITS == 64
# define CASE_32_64(x)"""
    assert old in t, "CASE_32_64 anchor"
    t = t.replace(old, """/*
 * AArch64 hosts: a helper whose arguments (at most 8) and result are all
 * integers or pointers of up to 64 bits takes them in x0-x7 and returns in
 * x0, so call it directly. Each such argument sits in one 64-bit stack
 * slot; a 32-bit argument's upper half is ignored by the callee. Extra
 * registers beyond the helper's own arguments are ignored too.
 */
static bool tci_direct_call(ffi_cif *cif, void *func, uint64_t *stack,
                            unsigned len)
{
#if defined(__aarch64__)
    typedef uint64_t (*helper8)(uint64_t, uint64_t, uint64_t, uint64_t,
                                uint64_t, uint64_t, uint64_t, uint64_t);
    static int enabled = -1;  /* NANO_TCI_DIRECT=0: always libffi, to compare */
    uint64_t a[8] = { 0 };
    unsigned i;

    if (enabled < 0) {
        const char *e = getenv("NANO_TCI_DIRECT");
        enabled = !e || strcmp(e, "0");
    }
    if (!enabled || cif->nargs > 8 || len > 2) {
        return false;
    }
    for (i = 0; i < cif->nargs; i++) {
        ffi_type *t = cif->arg_types[i];
        if (t->type == FFI_TYPE_STRUCT || t->type == FFI_TYPE_FLOAT ||
            t->type == FFI_TYPE_DOUBLE || t->size > 8 || t->size < 4) {
            return false;
        }
        a[i] = stack[i];
    }
    stack[0] = ((helper8)func)(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7]);
    return true;
#else
    return false;
#endif
}

""" + old, 1)
    tci.write_text(t)

# The threaded interpreter backend (tcg/aarch64-tcti); used by "tcti" builds.
import subprocess
subprocess.run([sys.executable, str(here / "tcti/apply.py"), str(src)], check=True)

print("applied to", src)
