/*
 * Tiny Code Threaded Interpreter (TCTI) for QEMU 8.2
 *
 * Copyright (c) 2021 Kate Temkin (original TCTI, UTM's QEMU fork,
 * tcg/aarch64-tcti at utm-edition-v8.0.0)
 * Ported to the QEMU 8.2 backend interface for NanoOnWatch.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in
 * all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL
 * THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
 * THE SOFTWARE.
 */

/*
 * The translation buffer holds 64-bit words: the address of a gadget (a
 * short run of host code, see gen-gadgets.py) followed by that gadget's
 * immediates.  Each gadget ends by loading the next word and branching to
 * it, so a TB runs as a chain of indirect branches with no central
 * dispatch loop and no executable memory of its own.
 *
 * Host register use while a TB runs:
 *   x0..x13  TCG R0..R13          x19  env (TCG R14)
 *   x20      TCG frame (R15)      x21  return point in tcg_qemu_tb_exec
 *   x25      &tcti_call_return_address
 *   x28      bytecode pointer     x23, x24, x26, x27  gadget scratch
 */

#include "tcti-gadgets.h"

/* Every frame/call-stack access is register-relative, so any offset works. */
#define MIN_TLB_MASK_TABLE_OFS  INT_MIN

static TCGConstraintSetIndex tcg_target_op_def(TCGOpcode op)
{
    switch (op) {
    case INDEX_op_goto_ptr:
        return C_O0_I1(r);

    case INDEX_op_ld8u_i32:
    case INDEX_op_ld8s_i32:
    case INDEX_op_ld16u_i32:
    case INDEX_op_ld16s_i32:
    case INDEX_op_ld_i32:
    case INDEX_op_ld8u_i64:
    case INDEX_op_ld8s_i64:
    case INDEX_op_ld16u_i64:
    case INDEX_op_ld16s_i64:
    case INDEX_op_ld32u_i64:
    case INDEX_op_ld32s_i64:
    case INDEX_op_ld_i64:
    case INDEX_op_not_i32:
    case INDEX_op_not_i64:
    case INDEX_op_neg_i32:
    case INDEX_op_neg_i64:
    case INDEX_op_ext8s_i32:
    case INDEX_op_ext8s_i64:
    case INDEX_op_ext16s_i32:
    case INDEX_op_ext16s_i64:
    case INDEX_op_ext8u_i32:
    case INDEX_op_ext8u_i64:
    case INDEX_op_ext16u_i32:
    case INDEX_op_ext16u_i64:
    case INDEX_op_ext32s_i64:
    case INDEX_op_ext32u_i64:
    case INDEX_op_ext_i32_i64:
    case INDEX_op_extu_i32_i64:
    case INDEX_op_bswap16_i32:
    case INDEX_op_bswap16_i64:
    case INDEX_op_bswap32_i32:
    case INDEX_op_bswap32_i64:
    case INDEX_op_bswap64_i64:
    case INDEX_op_qemu_ld_a32_i32:
    case INDEX_op_qemu_ld_a64_i32:
    case INDEX_op_qemu_ld_a32_i64:
    case INDEX_op_qemu_ld_a64_i64:
        return C_O1_I1(r, r);

    case INDEX_op_st8_i32:
    case INDEX_op_st16_i32:
    case INDEX_op_st_i32:
    case INDEX_op_st8_i64:
    case INDEX_op_st16_i64:
    case INDEX_op_st32_i64:
    case INDEX_op_st_i64:
    case INDEX_op_qemu_st_a32_i32:
    case INDEX_op_qemu_st_a64_i32:
    case INDEX_op_qemu_st_a32_i64:
    case INDEX_op_qemu_st_a64_i64:
        return C_O0_I2(r, r);
    case INDEX_op_brcond_i32:
    case INDEX_op_brcond_i64:
        return C_O0_I2(r, ri);

    case INDEX_op_div_i32:
    case INDEX_op_div_i64:
    case INDEX_op_divu_i32:
    case INDEX_op_divu_i64:
    case INDEX_op_mul_i32:
    case INDEX_op_mul_i64:
    case INDEX_op_andc_i32:
    case INDEX_op_andc_i64:
    case INDEX_op_eqv_i32:
    case INDEX_op_eqv_i64:
    case INDEX_op_orc_i32:
    case INDEX_op_orc_i64:
    case INDEX_op_rotl_i32:
    case INDEX_op_rotl_i64:
    case INDEX_op_clz_i32:
    case INDEX_op_clz_i64:
        return C_O1_I2(r, r, r);
    case INDEX_op_add_i32:
    case INDEX_op_add_i64:
    case INDEX_op_sub_i32:
    case INDEX_op_sub_i64:
    case INDEX_op_and_i32:
    case INDEX_op_and_i64:
    case INDEX_op_or_i32:
    case INDEX_op_or_i64:
    case INDEX_op_xor_i32:
    case INDEX_op_xor_i64:
    case INDEX_op_shl_i32:
    case INDEX_op_shl_i64:
    case INDEX_op_shr_i32:
    case INDEX_op_shr_i64:
    case INDEX_op_sar_i32:
    case INDEX_op_sar_i64:
    case INDEX_op_rotr_i32:
    case INDEX_op_rotr_i64:
    case INDEX_op_setcond_i32:
    case INDEX_op_setcond_i64:
        return C_O1_I2(r, r, ri);

    case INDEX_op_movcond_i32:
    case INDEX_op_movcond_i64:
        return C_O1_I4(r, r, ri, r, r);

    default:
        g_assert_not_reached();
    }
}

static const int tcg_target_reg_alloc_order[] = {
    TCG_REG_R8, TCG_REG_R9, TCG_REG_R10, TCG_REG_R11,
    TCG_REG_R12, TCG_REG_R13,
    TCG_REG_R0, TCG_REG_R1, TCG_REG_R2, TCG_REG_R3,
    TCG_REG_R4, TCG_REG_R5, TCG_REG_R6, TCG_REG_R7,
};

/* AAPCS64: the first eight integer arguments go in x0..x7. */
static const int tcg_target_call_iarg_regs[] = {
    TCG_REG_R0, TCG_REG_R1, TCG_REG_R2, TCG_REG_R3,
    TCG_REG_R4, TCG_REG_R5, TCG_REG_R6, TCG_REG_R7,
};

static TCGReg tcg_target_call_oarg_reg(TCGCallReturnKind kind, int slot)
{
    tcg_debug_assert(kind == TCG_CALL_RET_NORMAL);
    tcg_debug_assert(slot >= 0 && slot < 128 / TCG_TARGET_REG_BITS);
    return TCG_REG_R0 + slot;
}

#ifdef CONFIG_DEBUG_TCG
static const char *const tcg_target_reg_names[TCG_TARGET_NB_REGS] = {
    "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7",
    "x8", "x9", "x10", "x11", "x12", "x13", "env", "frame",
};
#endif

/* Branch targets are absolute 64-bit bytecode addresses. */
static bool patch_reloc(tcg_insn_unit *code_ptr, int type,
                        intptr_t value, intptr_t addend)
{
    tcg_debug_assert(type == 64 && addend == 0);
    *code_ptr = value;
    return true;
}

static inline void tcti_out(TCGContext *s, const void *gadget)
{
    tcg_out64(s, (uintptr_t)gadget);
}

static void tcti_out_label(TCGContext *s, TCGLabel *l)
{
    tcg_out_reloc(s, s->code_ptr, 64, l, 0);
    tcg_out64(s, 0);
}

/*
 * 32/64-bit host load or store.  Relative to env or the frame with a small
 * offset, use a gadget with the offset built in; otherwise the generic
 * gadget with the offset in the stream.
 */
enum { TCTI_LD32U, TCTI_ST32, TCTI_LD64, TCTI_ST64 };

static void tcti_out_ldst(TCGContext *s, int kind, TCGReg val, TCGReg base,
                          intptr_t offset)
{
    static const void *const (*const imm[2][4])[TCTI_IMM_N] = {
        { tcti_ld32u_env, tcti_st32_env, tcti_ld64_env, tcti_st64_env },
        { tcti_ld32u_frame, tcti_st32_frame, tcti_ld64_frame,
          tcti_st64_frame },
    };
    static const void *const (*const gen[4])[TCG_TARGET_NB_REGS] = {
        tcti_ld32u, tcti_st32, tcti_ld64, tcti_st64,
    };

    if ((base == TCG_AREG0 || base == TCG_REG_CALL_STACK) &&
        offset >= TCTI_IMM_MIN && offset <= TCTI_IMM_MAX && !(offset & 3)) {
        const void *g = imm[base == TCG_REG_CALL_STACK][kind]
                           [val][(offset - TCTI_IMM_MIN) / 4];
        if (g) {
            tcti_out(s, g);
            return;
        }
    }
    tcti_out(s, gen[kind][val][base]);
    tcg_out64(s, offset);
}

static void tcg_out_ld(TCGContext *s, TCGType type, TCGReg val, TCGReg base,
                       intptr_t offset)
{
    tcti_out_ldst(s, type == TCG_TYPE_I32 ? TCTI_LD32U : TCTI_LD64,
                  val, base, offset);
}

static void tcg_out_st(TCGContext *s, TCGType type, TCGReg val, TCGReg base,
                       intptr_t offset)
{
    tcti_out_ldst(s, type == TCG_TYPE_I32 ? TCTI_ST32 : TCTI_ST64,
                  val, base, offset);
}

static inline bool tcg_out_sti(TCGContext *s, TCGType type, TCGArg val,
                               TCGReg base, intptr_t ofs)
{
    static const void *const *const sti[2][2] = {
        { tcti_sti32_env,   tcti_sti64_env },
        { tcti_sti32_frame, tcti_sti64_frame },
    };
    if ((base == TCG_AREG0 || base == TCG_REG_CALL_STACK) &&
        ofs >= TCTI_IMM_MIN && ofs <= TCTI_IMM_MAX && !(ofs & 3)) {
        const void *g = sti[base == TCG_REG_CALL_STACK][type != TCG_TYPE_I32]
                           [(ofs - TCTI_IMM_MIN) / 4];
        if (g) {
            tcti_out(s, g);
            tcg_out64(s, val);
            return true;
        }
    }
    return false;
}

static bool tcg_out_mov(TCGContext *s, TCGType type, TCGReg ret, TCGReg arg)
{
    if (ret != arg) {
        tcti_out(s, tcti_mov[ret][arg]);
    }
    return true;
}

static void tcg_out_movi(TCGContext *s, TCGType type,
                         TCGReg ret, tcg_target_long arg)
{
    tcti_out(s, tcti_movi[ret]);
    tcg_out64(s, arg);
}

static void tcg_out_ext8s(TCGContext *s, TCGType type, TCGReg rd, TCGReg rs)
{
    tcti_out(s, tcti_ext8s[rd][rs]);
}

static void tcg_out_ext8u(TCGContext *s, TCGReg rd, TCGReg rs)
{
    tcti_out(s, tcti_ext8u[rd][rs]);
}

static void tcg_out_ext16s(TCGContext *s, TCGType type, TCGReg rd, TCGReg rs)
{
    tcti_out(s, tcti_ext16s[rd][rs]);
}

static void tcg_out_ext16u(TCGContext *s, TCGReg rd, TCGReg rs)
{
    tcti_out(s, tcti_ext16u[rd][rs]);
}

static void tcg_out_ext32s(TCGContext *s, TCGReg rd, TCGReg rs)
{
    tcti_out(s, tcti_ext32s[rd][rs]);
}

static void tcg_out_ext32u(TCGContext *s, TCGReg rd, TCGReg rs)
{
    tcti_out(s, tcti_ext32u[rd][rs]);
}

static void tcg_out_exts_i32_i64(TCGContext *s, TCGReg rd, TCGReg rs)
{
    tcg_out_ext32s(s, rd, rs);
}

static void tcg_out_extu_i32_i64(TCGContext *s, TCGReg rd, TCGReg rs)
{
    tcg_out_ext32u(s, rd, rs);
}

static void tcg_out_extrl_i64_i32(TCGContext *s, TCGReg rd, TCGReg rs)
{
    tcg_out_mov(s, TCG_TYPE_I32, rd, rs);
}

static bool tcg_out_xchg(TCGContext *s, TCGType type, TCGReg r1, TCGReg r2)
{
    return false;
}

static void tcg_out_addi_ptr(TCGContext *s, TCGReg rd, TCGReg rs,
                             tcg_target_long imm)
{
    /* Only used to pass structs by reference, which no helper here does. */
    g_assert_not_reached();
}

static void tcg_out_call(TCGContext *s, const tcg_insn_unit *func,
                         const TCGHelperInfo *info)
{
    /*
     * Gadgets call helpers with the host stack pointer, not the TCG
     * call-stack register, so stack-passed arguments would be lost.
     */
    for (unsigned i = 0; i < info->nr_in; i++) {
        if (info->in[i].arg_slot >= ARRAY_SIZE(tcg_target_call_iarg_regs)) {
            fprintf(stderr, "tcti: helper %s passes arguments on the stack\n",
                    info->name);
            abort();
        }
    }
    tcti_out(s, tcti_call[0]);
    tcg_out64(s, (uintptr_t)func);
}

static void tcg_out_exit_tb(TCGContext *s, uintptr_t arg)
{
    tcti_out(s, tcti_exit_tb[0]);
    tcg_out64(s, arg);
}

static void tcg_out_goto_tb(TCGContext *s, int which)
{
    /*
     * A direct branch whose target word is patched when TBs are chained.
     * Unchained, it points at the next word, which is the TB's exit path.
     */
    tcti_out(s, tcti_br[0]);
    set_jmp_insn_offset(s, which);
    tcg_out64(s, (uintptr_t)tcg_splitwx_to_rx(s->code_ptr + 1));
    set_jmp_reset_offset(s, which);
}

void tb_target_set_jmp_target(const TranslationBlock *tb, int n,
                              uintptr_t jmp_rx, uintptr_t jmp_rw)
{
    qatomic_set((uint64_t *)jmp_rw, tb->jmp_target_addr[n]);
}

static int tcti_cond_index(TCGCond c)
{
    /* Order matches CONDS in gen-gadgets.py. */
    switch (c) {
    case TCG_COND_EQ:  return 0;
    case TCG_COND_NE:  return 1;
    case TCG_COND_LT:  return 2;
    case TCG_COND_GE:  return 3;
    case TCG_COND_LE:  return 4;
    case TCG_COND_GT:  return 5;
    case TCG_COND_LTU: return 6;
    case TCG_COND_GEU: return 7;
    case TCG_COND_LEU: return 8;
    case TCG_COND_GTU: return 9;
    default:
        g_assert_not_reached();
    }
}

#define CONDS_TABLE(pfx, sfx) { \
    pfx##eq##sfx, pfx##ne##sfx, pfx##lt##sfx, pfx##ge##sfx, pfx##le##sfx, \
    pfx##gt##sfx, pfx##lo##sfx, pfx##hs##sfx, pfx##ls##sfx, pfx##hi##sfx }

typedef const void *const tcti_nm_t[16][16];
typedef const void *const tcti_d_t[16];
typedef const void *const tcti_dnm_t[16][16][16];

static tcti_nm_t *const tcti_brcond_i32[10] = CONDS_TABLE(&tcti_brcond_i32_, );
static tcti_nm_t *const tcti_brcond_i64[10] = CONDS_TABLE(&tcti_brcond_i64_, );
static tcti_d_t *const tcti_brcondi_i32[10] = CONDS_TABLE(&tcti_brcondi_i32_, );
static tcti_d_t *const tcti_brcondi_i64[10] = CONDS_TABLE(&tcti_brcondi_i64_, );
static tcti_d_t *const tcti_cset[10] = CONDS_TABLE(&tcti_cset_, );
static tcti_dnm_t *const tcti_csel[10] = CONDS_TABLE(&tcti_csel_, );

static bool tcti_slow_mem;

/*
 * Guest memory access.  The word after the gadget carries the TLB table
 * offset (high half) and the MemOpIdx (low half).
 */
static void tcti_out_qemu_ldst(TCGContext *s, TCGReg data, TCGReg addr,
                               MemOpIdx oi, bool is_ld)
{
    /*
     * [size][sign] for loads, [size] for stores; then the variant:
     * unaligned / aligned fast path for 1 KiB pages, the same for 4 KiB
     * pages, and slow path only.
     */
    static tcti_nm_t *const ld[4][2][5] = {
        { { &tcti_qemu_ld_ub_fu, &tcti_qemu_ld_ub_fa,
            &tcti_qemu_ld_ub_fu12, &tcti_qemu_ld_ub_fa12, &tcti_qemu_ld_ub_slow },
          { &tcti_qemu_ld_sb_fu, &tcti_qemu_ld_sb_fa,
            &tcti_qemu_ld_sb_fu12, &tcti_qemu_ld_sb_fa12, &tcti_qemu_ld_sb_slow } },
        { { &tcti_qemu_ld_uw_fu, &tcti_qemu_ld_uw_fa,
            &tcti_qemu_ld_uw_fu12, &tcti_qemu_ld_uw_fa12, &tcti_qemu_ld_uw_slow },
          { &tcti_qemu_ld_sw_fu, &tcti_qemu_ld_sw_fa,
            &tcti_qemu_ld_sw_fu12, &tcti_qemu_ld_sw_fa12, &tcti_qemu_ld_sw_slow } },
        { { &tcti_qemu_ld_ul_fu, &tcti_qemu_ld_ul_fa,
            &tcti_qemu_ld_ul_fu12, &tcti_qemu_ld_ul_fa12, &tcti_qemu_ld_ul_slow },
          { &tcti_qemu_ld_sl_fu, &tcti_qemu_ld_sl_fa,
            &tcti_qemu_ld_sl_fu12, &tcti_qemu_ld_sl_fa12, &tcti_qemu_ld_sl_slow } },
        { { &tcti_qemu_ld_uq_fu, &tcti_qemu_ld_uq_fa,
            &tcti_qemu_ld_uq_fu12, &tcti_qemu_ld_uq_fa12, &tcti_qemu_ld_uq_slow },
          { NULL, NULL, NULL, NULL, NULL } },
    };
    static tcti_nm_t *const st[4][5] = {
        { &tcti_qemu_st_b_fu, &tcti_qemu_st_b_fa,
          &tcti_qemu_st_b_fu12, &tcti_qemu_st_b_fa12, &tcti_qemu_st_b_slow },
        { &tcti_qemu_st_w_fu, &tcti_qemu_st_w_fa,
          &tcti_qemu_st_w_fu12, &tcti_qemu_st_w_fa12, &tcti_qemu_st_w_slow },
        { &tcti_qemu_st_l_fu, &tcti_qemu_st_l_fa,
          &tcti_qemu_st_l_fu12, &tcti_qemu_st_l_fa12, &tcti_qemu_st_l_slow },
        { &tcti_qemu_st_q_fu, &tcti_qemu_st_q_fa,
          &tcti_qemu_st_q_fu12, &tcti_qemu_st_q_fa12, &tcti_qemu_st_q_slow },
    };
    MemOp opc = get_memop(oi);
    unsigned s_bits = opc & MO_SIZE;
    TCGAtomAlign aa = atom_and_align_for_opc(s, opc, MO_ATOM_IFALIGN, false);
    int ofs = tlb_mask_table_ofs(s, get_mmuidx(oi));
    int variant;

    tcg_debug_assert(s_bits <= MO_64);
    tcg_debug_assert(!(opc & MO_SIGN) || s_bits < MO_64);

    if (tcti_slow_mem || (s->page_bits != 10 && s->page_bits != 12) ||
        (opc & MO_BSWAP)) {
        variant = 4;
    } else if (aa.align == 0) {
        variant = 0;                    /* unaligned: check the last byte */
    } else if (aa.align == s_bits) {
        variant = 1;                    /* natural alignment required */
    } else {
        variant = 4;
    }
    if (variant < 4 && s->page_bits == 12) {
        variant += 2;
    }

    if (variant == 4 && getenv("NANO_TCTI_DEBUG")) {
        static int n;
        if (n++ < 20) {
            fprintf(stderr, "tcti slow: opc=%#x page_bits=%d align=%d s_bits=%u\n",
                    opc, s->page_bits, aa.align, s_bits);
        }
    }
    if (is_ld) {
        tcti_out(s, (*ld[s_bits][!!(opc & MO_SIGN)][variant])[data][addr]);
    } else {
        tcti_out(s, (*st[s_bits][variant])[data][addr]);
    }
    tcg_out64(s, ((uint64_t)(uint32_t)ofs << 32) | oi);
}

#define CASE_32_64(x) \
        case glue(glue(INDEX_op_, x), _i64): \
        case glue(glue(INDEX_op_, x), _i32):

#define DNM(tab) tcti_out(s, tcti_##tab[args[0]][args[1]][args[2]])

/* Flag-setting compare of a register with a register or a constant. */
static void tcti_out_cmp(TCGContext *s, bool is64, TCGReg a, TCGArg b,
                         bool b_const)
{
    if (b_const) {
        tcti_out(s, (is64 ? tcti_cmpi_i64 : tcti_cmpi_i32)[a]);
        tcg_out64(s, b);
    } else {
        tcti_out(s, (is64 ? tcti_cmp_i64 : tcti_cmp_i32)[a][b]);
    }
}

/* Binary op whose second operand may be a constant (then in the stream). */
#define DNMI(tab, tabi)                                        \
    do {                                                       \
        if (const_args[2]) {                                   \
            tcti_out(s, tcti_##tabi[args[0]][args[1]]);        \
            tcg_out64(s, args[2]);                             \
        } else {                                               \
            DNM(tab);                                          \
        }                                                      \
    } while (0)

static void tcg_out_op(TCGContext *s, TCGOpcode opc,
                       const TCGArg args[TCG_MAX_OP_ARGS],
                       const int const_args[TCG_MAX_OP_ARGS])
{
    bool is64 = tcg_op_defs[opc].flags & TCG_OPF_64BIT;
    TCGReg a0 = args[0], a1 = args[1], a2 = args[2];

    switch (opc) {
    case INDEX_op_goto_ptr:
        tcti_out(s, tcti_goto_ptr[a0]);
        break;

    case INDEX_op_br:
        tcti_out(s, tcti_br[0]);
        tcti_out_label(s, arg_label(args[0]));
        break;

    CASE_32_64(brcond)
        if (const_args[1]) {
            tcti_out(s, (*(is64 ? tcti_brcondi_i64 : tcti_brcondi_i32)
                         [tcti_cond_index(args[2])])[a0]);
            tcg_out64(s, args[1]);
        } else {
            tcti_out(s, (*(is64 ? tcti_brcond_i64 : tcti_brcond_i32)
                         [tcti_cond_index(args[2])])[a0][a1]);
        }
        tcti_out_label(s, arg_label(args[3]));
        break;

    CASE_32_64(setcond)
        tcti_out_cmp(s, is64, a1, a2, const_args[2]);
        tcti_out(s, (*tcti_cset[tcti_cond_index(args[3])])[a0]);
        break;

    CASE_32_64(movcond)
        tcti_out_cmp(s, is64, a1, a2, const_args[2]);
        tcti_out(s, (*tcti_csel[tcti_cond_index(args[5])])
                    [a0][args[3]][args[4]]);
        break;

    CASE_32_64(ld8u)
        tcti_out(s, tcti_ld8u[a0][a1]);
        tcg_out64(s, args[2]);
        break;
    CASE_32_64(ld8s)
        tcti_out(s, tcti_ld8s[a0][a1]);
        tcg_out64(s, args[2]);
        break;
    CASE_32_64(ld16u)
        tcti_out(s, tcti_ld16u[a0][a1]);
        tcg_out64(s, args[2]);
        break;
    CASE_32_64(ld16s)
        tcti_out(s, tcti_ld16s[a0][a1]);
        tcg_out64(s, args[2]);
        break;
    case INDEX_op_ld_i32:
    case INDEX_op_ld32u_i64:
        tcti_out_ldst(s, TCTI_LD32U, a0, a1, args[2]);
        break;
    case INDEX_op_ld32s_i64:
        tcti_out(s, tcti_ld32s[a0][a1]);
        tcg_out64(s, args[2]);
        break;
    case INDEX_op_ld_i64:
        tcti_out_ldst(s, TCTI_LD64, a0, a1, args[2]);
        break;
    CASE_32_64(st8)
        tcti_out(s, tcti_st8[a0][a1]);
        tcg_out64(s, args[2]);
        break;
    CASE_32_64(st16)
        tcti_out(s, tcti_st16[a0][a1]);
        tcg_out64(s, args[2]);
        break;
    case INDEX_op_st_i32:
    case INDEX_op_st32_i64:
        tcti_out_ldst(s, TCTI_ST32, a0, a1, args[2]);
        break;
    case INDEX_op_st_i64:
        tcti_out_ldst(s, TCTI_ST64, a0, a1, args[2]);
        break;

    CASE_32_64(add)  DNMI(add, addi);  break;
    CASE_32_64(sub)  DNMI(sub, subi);  break;
    CASE_32_64(mul)  DNM(mul);  break;
    CASE_32_64(and)  DNMI(and, andi);  break;
    CASE_32_64(andc) DNM(andc); break;
    CASE_32_64(or)   DNMI(or, ori);   break;
    CASE_32_64(orc)  DNM(orc);  break;
    CASE_32_64(xor)  DNMI(xor, xori);  break;
    CASE_32_64(eqv)  DNM(eqv);  break;

    case INDEX_op_shl_i32: DNMI(shl_i32, shli_i32); break;
    case INDEX_op_shl_i64: DNMI(shl_i64, shli_i64); break;
    case INDEX_op_shr_i32: DNMI(shr_i32, shri_i32); break;
    case INDEX_op_shr_i64: DNMI(shr_i64, shri_i64); break;
    case INDEX_op_sar_i32: DNMI(sar_i32, sari_i32); break;
    case INDEX_op_sar_i64: DNMI(sar_i64, sari_i64); break;
    case INDEX_op_rotr_i32: DNMI(rotr_i32, rotri_i32); break;
    case INDEX_op_rotr_i64: DNMI(rotr_i64, rotri_i64); break;
    case INDEX_op_rotl_i32: DNM(rotl_i32); break;
    case INDEX_op_rotl_i64: DNM(rotl_i64); break;
    case INDEX_op_div_i32:  DNM(div_i32);  break;
    case INDEX_op_div_i64:  DNM(div_i64);  break;
    case INDEX_op_divu_i32: DNM(divu_i32); break;
    case INDEX_op_divu_i64: DNM(divu_i64); break;
    case INDEX_op_clz_i32:  DNM(clz_i32);  break;
    case INDEX_op_clz_i64:  DNM(clz_i64);  break;

    CASE_32_64(neg)
        tcti_out(s, tcti_neg[a0][a1]);
        break;
    CASE_32_64(not)
        tcti_out(s, tcti_not[a0][a1]);
        break;

    CASE_32_64(bswap16)
        /* Gadget zero-extends; the input high bits are ignored. */
        tcti_out(s, tcti_bswap16[a0][a1]);
        if (args[2] & TCG_BSWAP_OS) {
            tcti_out(s, tcti_ext16s[a0][a0]);
        }
        break;
    case INDEX_op_bswap32_i32:
        tcti_out(s, tcti_bswap32[a0][a1]);
        break;
    case INDEX_op_bswap32_i64:
        tcti_out(s, tcti_bswap32[a0][a1]);
        if (args[2] & TCG_BSWAP_OS) {
            tcti_out(s, tcti_ext32s[a0][a0]);
        }
        break;
    case INDEX_op_bswap64_i64:
        tcti_out(s, tcti_bswap64[a0][a1]);
        break;

    case INDEX_op_qemu_ld_a32_i32:
    case INDEX_op_qemu_ld_a32_i64:
        tcti_out_qemu_ldst(s, a0, a1, args[2], true);
        break;
    case INDEX_op_qemu_st_a32_i32:
    case INDEX_op_qemu_st_a32_i64:
        tcti_out_qemu_ldst(s, a0, a1, args[2], false);
        break;

    case INDEX_op_mb:
        tcti_out(s, tcti_mb[0]);
        break;

    case INDEX_op_qemu_ld_a64_i32:  /* qemu-system-arm: 32-bit guest only */
    case INDEX_op_qemu_ld_a64_i64:
    case INDEX_op_qemu_st_a64_i32:
    case INDEX_op_qemu_st_a64_i64:
    case INDEX_op_mov_i32:  /* Always emitted via tcg_out_mov.  */
    case INDEX_op_mov_i64:
    case INDEX_op_call:     /* Always emitted via tcg_out_call.  */
    case INDEX_op_exit_tb:  /* Always emitted via tcg_out_exit_tb.  */
    case INDEX_op_goto_tb:  /* Always emitted via tcg_out_goto_tb.  */
    case INDEX_op_ext8s_i32:  /* Always emitted via tcg_reg_alloc_op.  */
    case INDEX_op_ext8s_i64:
    case INDEX_op_ext8u_i32:
    case INDEX_op_ext8u_i64:
    case INDEX_op_ext16s_i32:
    case INDEX_op_ext16s_i64:
    case INDEX_op_ext16u_i32:
    case INDEX_op_ext16u_i64:
    case INDEX_op_ext32s_i64:
    case INDEX_op_ext32u_i64:
    case INDEX_op_ext_i32_i64:
    case INDEX_op_extu_i32_i64:
    case INDEX_op_extrl_i64_i32:
    default:
        g_assert_not_reached();
    }
}

/* Test if a constant matches the constraint. */
static bool tcg_target_const_match(int64_t val, TCGType type, int ct, int vece)
{
    return ct & TCG_CT_CONST;
}

static void tcg_target_init(TCGContext *s)
{
    QEMU_BUILD_BUG_ON(offsetof(CPUTLBDescFast, mask) != 0);
    QEMU_BUILD_BUG_ON(offsetof(CPUTLBDescFast, table) != 8);
    QEMU_BUILD_BUG_ON(offsetof(CPUTLBEntry, addr_read) != 0);
    QEMU_BUILD_BUG_ON(offsetof(CPUTLBEntry, addr_write) != 8);
    QEMU_BUILD_BUG_ON(offsetof(CPUTLBEntry, addend) != 24);
    QEMU_BUILD_BUG_ON(CPU_TLB_ENTRY_BITS != 5);

    tcti_slow_mem = getenv("NANO_TCTI_SLOWMEM") &&
                    *getenv("NANO_TCTI_SLOWMEM") == '1';

    tcg_target_available_regs[TCG_TYPE_I32] = MAKE_64BIT_MASK(0, 16);
    tcg_target_available_regs[TCG_TYPE_I64] = MAKE_64BIT_MASK(0, 16);

    /* Helpers may clobber x0..x18; env and the frame base are callee-saved. */
    tcg_target_call_clobber_regs = MAKE_64BIT_MASK(0, 14);

    s->reserved_regs = 0;
    tcg_regset_set_reg(s->reserved_regs, TCG_REG_CALL_STACK);

    /* The call arguments come first, followed by the temp storage. */
    tcg_set_frame(s, TCG_REG_CALL_STACK, TCG_STATIC_CALL_ARGS_SIZE,
                  TCG_STATIC_FRAME_SIZE);
}

static inline void tcg_target_qemu_prologue(TCGContext *s)
{
}

static void tcg_out_tb_start(TCGContext *s)
{
}

bool tcg_target_has_memory_bswap(MemOp memop)
{
    return true;
}

/* GETPC() for helpers called from a TB: the bytecode address after the call. */
__thread uintptr_t tcti_call_return_address;

uintptr_t QEMU_DISABLE_CFI tcg_qemu_tb_exec(CPUArchState *env,
                                            const void *v_tb_ptr)
{
    uint64_t stack[(TCG_STATIC_CALL_ARGS_SIZE + TCG_STATIC_FRAME_SIZE) / 8]
        QEMU_ALIGNED(16);

    return tcti_enter(env, stack, &tcti_call_return_address, v_tb_ptr);
}
