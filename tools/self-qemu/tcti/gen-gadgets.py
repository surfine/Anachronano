#!/usr/bin/env python3
"""Generate the TCTI gadget assembly for QEMU 8.2 on AArch64 hosts.

    gen-gadgets.py <out-dir>

Writes tcti-gadgets.S (the gadgets and their lookup tables) and
tcti-gadgets.h (extern declarations of the tables).

Based on tcg/aarch64-tcti/tcti-gadget-gen.py from UTM's QEMU fork
(https://github.com/utmapp/qemu, tag utm-edition-v8.0.0),
Copyright (c) 2021 Kate Temkin, MIT licence (see LICENSE.UTM-TCTI here).
Changes for this tree: emits assembly directly instead of C naked
functions; env and the frame base live in callee-saved x19/x20 so helper
calls need no register save/restore; exit_tb returns through x21;
comparison-based ops are split into a flag-setting cmp gadget and a
consumer gadget where a fused form would cost 4096 gadgets per condition;
guest memory gadgets follow the 8.2 helper ABI and take the TLB table
offset from the bytecode stream.

A gadget is a short run of host instructions that ends by loading the next
gadget address from the bytecode stream (x28) and branching to it.  TCG
register Rn lives in host register HOST[n].  Gadgets for every register
combination are reached through tables indexed by register number.
"""

import itertools
import pathlib
import sys

NREGS = 16
# TCG R0..R13 are x0..x13 (allocatable, call-clobbered); R14 = env (x19);
# R15 = TCG frame / call-stack base (x20).  Both are callee-saved, so the
# C helpers we call preserve them.
HOST = list(range(14)) + [19, 20]

EPILOGUE = ("ldr x27, [x28], #8", "br x27")
BR_NEXT = ("br x27",)

CONDS = ["eq", "ne", "lt", "ge", "le", "gt", "lo", "hs", "ls", "hi"]

out_dir = pathlib.Path(sys.argv[1])
asm = []
hdr = []
tables = []
label_no = 0
gadget_count = 0


def x(r):
    return f"x{HOST[r]}"


def w(r):
    return f"w{HOST[r]}"


def subst(line, regs):
    """Replace Xd/Wd/Xn/Wn/Xm/Wm placeholders with host registers."""
    for letter, r in regs.items():
        line = line.replace(f"X{letter}", x(r)).replace(f"W{letter}", w(r))
    return line


def emit(lines, tail=EPILOGUE):
    global label_no, gadget_count
    label_no += 1
    gadget_count += 1
    name = f"Lg{label_no}"
    asm.append(f"{name}:")
    for line in list(lines) + list(tail):
        asm.append(f"\t{line}")
    return name


def table(name, letters, lines, tail=EPILOGUE):
    """One gadget per register combination of `letters`, plus a lookup table."""
    dims = "".join(f"[{NREGS}]" for _ in letters)
    hdr.append(f"extern const void *const tcti_{name}{dims};")
    labels = []
    asm.append(f"tcti_g_{name}:")      # local symbol: profiles per gadget kind
    for combo in itertools.product(range(NREGS), repeat=len(letters)):
        regs = dict(zip(letters, combo))
        labels.append(emit([subst(l, regs) for l in lines],
                           [subst(l, regs) for l in tail]))
    tables.append((name, labels))


def ptable(name, letters, lines):
    """Pipelined gadget: prefetch next handler into x27 before running body."""
    table(name, letters, ["ldr x27, [x28], #8"] + list(lines), tail=BR_NEXT)


def itable(name, letters, lines):
    """Single-immediate gadget: pair immediate (x26) + next handler (x27) in one ldp."""
    table(name, letters, ["ldp x26, x27, [x28], #16"] + list(lines), tail=BR_NEXT)


def simple(name, lines, tail=EPILOGUE):
    hdr.append(f"extern const void *const tcti_{name}[1];")
    asm.append(f"tcti_g_{name}:")
    tables.append((name, [emit(lines, tail)]))


# ---------------------------------------------------------------- control

# Call a C helper: address follows in the stream.  Record the return
# address for GETPC() first.  x19..x28 are callee-saved, so nothing to save.
simple("call", ["ldr x27, [x28], #8", "str x28, [x25]", "blr x27"])
# Branch: target bytecode address follows.
simple("br", ["ldr x28, [x28]"])
# Leave the TB: return value follows; x21 holds the dispatcher's return point.
simple("exit_tb", ["ldr x0, [x28], #8"], tail=("br x21",))
# goto_ptr: Xn is a TB's bytecode or 0 (return to the main loop).
table("goto_ptr", "n", ["cbz Xn, 1f", "mov x28, Xn"],
      tail=EPILOGUE + ("1:", "mov x0, #0", "br x21"))
simple("mb", ["dmb ish"])

# Conditional branch: target follows in the stream.
for c in CONDS:
    table(f"brcond_i32_{c}", "nm",
          ["ldr x27, [x28], #8", "cmp Wn, Wm", f"csel x28, x27, x28, {c}"])
    table(f"brcond_i64_{c}", "nm",
          ["ldr x27, [x28], #8", "cmp Xn, Xm", f"csel x28, x27, x28, {c}"])

# The same against a constant that follows in the stream before the target.
for c in CONDS:
    table(f"brcondi_i32_{c}", "n",
          ["ldp x26, x27, [x28], #16", "cmp Wn, w26", f"csel x28, x27, x28, {c}"])
    table(f"brcondi_i64_{c}", "n",
          ["ldp x26, x27, [x28], #16", "cmp Xn, x26", f"csel x28, x27, x28, {c}"])

# Flag setters and consumers for setcond / movcond.  The dispatch between
# two gadgets (ldr + br) leaves NZCV alone.
ptable("cmp_i32", "nm", ["cmp Wn, Wm"])
ptable("cmp_i64", "nm", ["cmp Xn, Xm"])
itable("cmpi_i32", "n", ["cmp Wn, w26"])
itable("cmpi_i64", "n", ["cmp Xn, x26"])
for c in CONDS:
    ptable(f"cset_{c}", "d", [f"cset Xd, {c}"])
    ptable(f"csel_{c}", "dnm", [f"csel Xd, Xn, Xm, {c}"])

# ---------------------------------------------------------------- moves

ptable("mov", "dn", ["mov Xd, Xn"])
table("movi", "d", ["ldp Xd, x27, [x28], #16"], tail=BR_NEXT)

# Host loads/stores relative to a register; offset follows in the stream.
for name, insn in [("ld8u", "ldrb Wd"), ("ld8s", "ldrsb Xd"),
                   ("ld16u", "ldrh Wd"), ("ld16s", "ldrsh Xd"),
                   ("ld32u", "ldr Wd"), ("ld32s", "ldrsw Xd"),
                   ("ld64", "ldr Xd"),
                   ("st8", "strb Wd"), ("st16", "strh Wd"),
                   ("st32", "str Wd"), ("st64", "str Xd")]:
    itable(name, "dn", [f"{insn}, [Xn, x26]"])

# The same with the offset built into the gadget, for the two fixed bases:
# env (R14, guest CPU state) and the TCG frame (R15, spill slots).  These
# carry most register traffic; the offset is one stream word fewer.
IMM_MIN, IMM_MAX = -16, 1020
IMM_N = (IMM_MAX - IMM_MIN) // 4 + 1
hdr.append(f"#define TCTI_IMM_MIN {IMM_MIN}\n#define TCTI_IMM_MAX {IMM_MAX}\n"
           f"#define TCTI_IMM_N {IMM_N}")


def imm_table(name, base, op, unscaled, size):
    hdr.append(f"extern const void *const tcti_{name}[{NREGS}][{IMM_N}];")
    asm.append(f"tcti_g_{name}:")
    labels = []
    for r in range(NREGS):
        reg = x(r) if size == 8 else w(r)
        for k in range(IMM_N):
            off = IMM_MIN + 4 * k
            if off >= 0 and off % size == 0:
                labels.append(emit(["ldr x27, [x28], #8", f"{op} {reg}, [{base}, #{off}]"], tail=BR_NEXT))
            elif -256 <= off < 256:
                labels.append(emit(["ldr x27, [x28], #8", f"{unscaled} {reg}, [{base}, #{off}]"], tail=BR_NEXT))
            else:
                labels.append("0")      # not encodable: use the generic gadget
    tables.append((name, labels))


def sti_imm_table(name, base, op, unscaled, size):
    """Fused store-immediate to env/frame: replaces movi + st_env (2 gadgets -> 1)."""
    hdr.append(f"extern const void *const tcti_{name}[{IMM_N}];")
    asm.append(f"tcti_g_{name}:")
    reg = "x26" if size == 8 else "w26"
    labels = []
    for k in range(IMM_N):
        off = IMM_MIN + 4 * k
        if off >= 0 and off % size == 0:
            labels.append(emit(["ldp x26, x27, [x28], #16", f"{op} {reg}, [{base}, #{off}]"], tail=BR_NEXT))
        elif -256 <= off < 256:
            labels.append(emit(["ldp x26, x27, [x28], #16", f"{unscaled} {reg}, [{base}, #{off}]"], tail=BR_NEXT))
        else:
            labels.append("0")
    tables.append((name, labels))


for bname, base in (("env", "x19"), ("frame", "x20")):
    imm_table(f"ld32u_{bname}", base, "ldr", "ldur", 4)
    imm_table(f"st32_{bname}", base, "str", "stur", 4)
    imm_table(f"ld64_{bname}", base, "ldr", "ldur", 8)
    imm_table(f"st64_{bname}", base, "str", "stur", 8)
    sti_imm_table(f"sti32_{bname}", base, "str", "stur", 4)
    sti_imm_table(f"sti64_{bname}", base, "str", "stur", 8)

# ---------------------------------------------------------------- ALU

# i32 values may carry garbage in bits 63..32, so ops whose low 32 result
# bits do not depend on the high input bits share one X-register gadget.
for name, op in [("add", "add"), ("sub", "sub"), ("mul", "mul"),
                 ("and", "and"), ("andc", "bic"), ("or", "orr"),
                 ("orc", "orn"), ("xor", "eor"), ("eqv", "eon")]:
    ptable(name, "dnm", [f"{op} Xd, Xn, Xm"])

for name, op in [("shl", "lsl"), ("shr", "lsr"), ("sar", "asr"),
                 ("rotr", "ror"), ("div", "sdiv"), ("divu", "udiv")]:
    ptable(f"{name}_i32", "dnm", [f"{op} Wd, Wn, Wm"])
    ptable(f"{name}_i64", "dnm", [f"{op} Xd, Xn, Xm"])

# Second operand constant, from the stream: pair immediate + next gadget in 1 ldp.
for name, op in [("add", "add"), ("sub", "sub"), ("and", "and"),
                 ("or", "orr"), ("xor", "eor")]:
    itable(f"{name}i", "dn", [f"{op} Xd, Xn, x26"])
for name, op in [("shl", "lsl"), ("shr", "lsr"), ("sar", "asr"),
                 ("rotr", "ror")]:
    itable(f"{name}i_i32", "dn", [f"{op} Wd, Wn, w26"])
    itable(f"{name}i_i64", "dn", [f"{op} Xd, Xn, x26"])
ptable("rotl_i32", "dnm", ["neg w26, Wm", "ror Wd, Wn, w26"])
ptable("rotl_i64", "dnm", ["neg x26, Xm", "ror Xd, Xn, x26"])
# clz with the TCG default value for a zero input in Xm.
ptable("clz_i32", "dnm", ["clz w26, Wn", "cmp Wn, #0", "csel Wd, Wm, w26, eq"])
ptable("clz_i64", "dnm", ["clz x26, Xn", "cmp Xn, #0", "csel Xd, Xm, x26, eq"])

for name, lines in [("neg", ["neg Xd, Xn"]), ("not", ["mvn Xd, Xn"]),
                    ("ext8s", ["sxtb Xd, Wn"]), ("ext8u", ["and Xd, Xn, #0xff"]),
                    ("ext16s", ["sxth Xd, Wn"]), ("ext16u", ["and Xd, Xn, #0xffff"]),
                    ("ext32s", ["sxtw Xd, Wn"]), ("ext32u", ["mov Wd, Wn"]),
                    ("bswap16", ["rev16 Wd, Wn", "and Wd, Wd, #0xffff"]),
                    ("bswap32", ["rev Wd, Wn"]), ("bswap64", ["rev Xd, Xn"])]:
    ptable(name, "dn", lines)

# ---------------------------------------------------------------- guest memory
#
# Stream after the gadget: one word, (tlb_mask_table_ofs << 32) | oi.
# Guest addresses are 32 bits (qemu-system-arm), zero-extended into x24.
# Fast paths exist for 1 KiB and 4 KiB guest pages (ARM picks 1 KiB unless
# every CPU is v7 VMSA) and assume a 32-byte CPUTLBEntry (checked in C).
# x22 caches the prefetched next gadget across the TLB lookup (callee-saved,
# restored by _tcti_enter); on slow-path miss x28 is rewound by 8 for GETPC().

def tlb_lookup(is_store, s_mask, aligned, page_bits):
    lines = [
        "ldp x26, x22, [x28], #16",     # x26 = desc, x22 = next gadget (prefetched!)
        "mov w24, Wn",
        "asr x27, x26, #32",
        "add x27, x19, x27",
        "ldp x26, x27, [x27]",          # CPUTLBDescFast {mask, table}
        f"and x26, x26, x24, lsr #{page_bits - 5}",  # - CPU_TLB_ENTRY_BITS
        "add x27, x27, x26",
        f"ldr w26, [x27, #{8 if is_store else 0}]",  # addr_write / addr_read
        "ldr x27, [x27, #24]",          # addend
    ]
    page_mask = (0xffffffff << page_bits) & 0xffffffff
    if s_mask and not aligned:
        lines += [f"add w23, w24, #{s_mask}", f"and w23, w23, #{page_mask:#x}"]
    else:
        lines += [f"and w23, w24, #{page_mask | s_mask:#x}"]
    lines += ["cmp w26, w23", "b.ne 1f"]
    return lines


LOADS = [("ub", 0, "ldrb Wd", "helper_ldub_mmu"),
         ("sb", 0, "ldrsb Xd", "helper_ldsb_mmu"),
         ("uw", 1, "ldrh Wd", "helper_lduw_mmu"),
         ("sw", 1, "ldrsh Xd", "helper_ldsw_mmu"),
         ("ul", 3, "ldr Wd", "helper_ldul_mmu"),
         ("sl", 3, "ldrsw Xd", "helper_ldsl_mmu"),
         ("uq", 7, "ldr Xd", "helper_ldq_mmu")]
STORES = [("b", 0, "strb Wd", "helper_stb_mmu"),
          ("w", 1, "strh Wd", "helper_stw_mmu"),
          ("l", 3, "str Wd", "helper_stl_mmu"),
          ("q", 7, "str Xd", "helper_stq_mmu")]


def ld_slow(helper):
    return ["mov x0, x19", "mov x1, x24", "ldur w2, [x28, #-8]",
            "mov x3, x28", f"bl _{helper}", "mov Xd, x0"]


def st_slow(helper):
    return ["mov x2, Xd", "mov x0, x19", "mov x1, x24",
            "ldur w3, [x28, #-8]", "mov x4, x28", f"bl _{helper}"]


for kind, s_mask, insn, helper in LOADS:
    for variant, aligned, pb in (("fu", False, 10), ("fa", True, 10),
                                 ("fu12", False, 12), ("fa12", True, 12)):
        table(f"qemu_ld_{kind}_{variant}", "dn",
              tlb_lookup(False, s_mask, aligned, pb) + [f"{insn}, [x27, x24]"],
              tail=("br x22", "1:", "sub x28, x28, #8") + tuple(ld_slow(helper)) + EPILOGUE)
    table(f"qemu_ld_{kind}_slow", "dn",
          ["ldr x26, [x28], #8", "mov w24, Wn"] + ld_slow(helper))

for kind, s_mask, insn, helper in STORES:
    for variant, aligned, pb in (("fu", False, 10), ("fa", True, 10),
                                 ("fu12", False, 12), ("fa12", True, 12)):
        table(f"qemu_st_{kind}_{variant}", "dn",
              tlb_lookup(True, s_mask, aligned, pb) + [f"{insn}, [x27, x24]"],
              tail=("br x22", "1:", "sub x28, x28, #8") + tuple(st_slow(helper)) + EPILOGUE)
    table(f"qemu_st_{kind}_slow", "dn",
          ["ldr x26, [x28], #8", "mov w24, Wn"] + st_slow(helper))

# ---------------------------------------------------------------- output

head = "/* Generated by tools/self-qemu/tcti/gen-gadgets.py.  Do not edit. */\n"
with open(out_dir / "tcti-gadgets.S", "w") as f:
    f.write(head)
    f.write("\t.text\n\t.p2align 2\n")
    # uintptr_t tcti_enter(env, frame, &tcti_call_return_address, tb_ptr)
    f.write("""\t.globl _tcti_enter
\t.private_extern _tcti_enter
_tcti_enter:
\tstp x29, x30, [sp, #-96]!
\tmov x29, sp
\tstp x19, x20, [sp, #16]
\tstp x21, x22, [sp, #32]
\tstp x23, x24, [sp, #48]
\tstp x25, x26, [sp, #64]
\tstp x27, x28, [sp, #80]
\tmov x19, x0
\tmov x20, x1
\tmov x25, x2
\tmov x28, x3
\tadr x21, 1f
\tldr x27, [x28], #8
\tbr x27
1:
\tldp x19, x20, [sp, #16]
\tldp x21, x22, [sp, #32]
\tldp x23, x24, [sp, #48]
\tldp x25, x26, [sp, #64]
\tldp x27, x28, [sp, #80]
\tldp x29, x30, [sp], #96
\tret
""")
    f.write("\n".join(asm))
    f.write("\n\n\t.section __DATA,__const\n\t.p2align 3\n")
    for name, labels in tables:
        f.write(f"\t.globl _tcti_{name}\n\t.private_extern _tcti_{name}\n"
                f"_tcti_{name}:\n")
        for i in range(0, len(labels), 8):
            f.write("\t.quad " + ", ".join(labels[i:i + 8]) + "\n")
with open(out_dir / "tcti-gadgets.h", "w") as f:
    f.write(head + "#ifndef TCTI_GADGETS_H\n#define TCTI_GADGETS_H\n")
    f.write("uintptr_t tcti_enter(void *env, void *frame, uintptr_t *ra_slot,\n"
            "                     const void *tb_ptr);\n")
    f.write("\n".join(hdr))
    f.write("\n#endif\n")
print(f"tcti: {gadget_count} gadgets in {len(tables)} tables")
