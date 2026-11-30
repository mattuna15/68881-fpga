/*
 * cir_periph.h
 * CIR (Coprocessor Interface Register) driver — AN-947 dialog protocol
 * over AXI-Lite.  Exercises the same state machine a real 68000 would use.
 */

#ifndef CIR_PERIPH_H
#define CIR_PERIPH_H

#include "fpu_periph.h"          /* MC68881_BASE, fpu_wr/rd, fp80_t */

/* ------------------------------------------------------------------ */
/* CIR register offsets (5-bit code * 4 = AXI byte offset)             */
/* MC68881_DATASHEET_CIR_MAP (fpu_periph.h) selects the map.           */
/* Enter CIR mode with fpu_enter_cir_mode(), never by writing          */
/* OFF_CIR_RESPONSE: with the datasheet map that offset is OPSEL in    */
/* peripheral mode.                                                    */
/* ------------------------------------------------------------------ */
#if MC68881_DATASHEET_CIR_MAP
/* MC68881UM Table 9-1 codes. */
#define OFF_CIR_RESPONSE    (0  * 4)   /* 0x00 — Response (R); write 0 leaves CIR mode */
#define OFF_CIR_CONTROL     (1  * 4)   /* 0x04 — Control (W) */
#define OFF_CIR_SAVE        (2  * 4)   /* 0x08 — Save (R): format word during cpSAVE */
#define OFF_CIR_RESTORE     (3  * 4)   /* 0x0C — Restore (W): format word for cpRESTORE */
#define OFF_CIR_OPWORD      (4  * 4)   /* 0x10 — Operation Word */
#define OFF_CIR_COMMAND     (5  * 4)   /* 0x14 — Command */
#define OFF_CIR_CONDITION   (7  * 4)   /* 0x1C — Condition */
#define OFF_CIR_OPERAND     (8  * 4)   /* 0x20 — Operand (32-bit) */
#define OFF_CIR_REGSELECT   (10 * 4)   /* 0x28 — Register Select (R) */
#define OFF_CIR_INSTADDR    (12 * 4)   /* 0x30 — Instruction Address (W) */
#define OFF_CIR_OPADDR      (14 * 4)   /* 0x38 — Operand Address */
#else
/* Legacy map. */
#define OFF_CIR_OPWORD      (4  * 4)   /* 0x10 — overlaps OPB_L */
#define OFF_CIR_COMMAND     (5  * 4)   /* 0x14 — overlaps OPB_H */
#define OFF_CIR_CONDITION   (7  * 4)   /* 0x1C — overlaps RES_L */
#define OFF_CIR_OPERAND     (8  * 4)   /* 0x20 — overlaps RES_H */
#define OFF_CIR_SAVE        (12 * 4)   /* 0x30 — read format word during cpSAVE */
#define OFF_CIR_INSTADDR    (12 * 4)   /* 0x30 — overlaps CIR_SAVE */
#define OFF_CIR_OPADDR      (14 * 4)   /* 0x38 — overlaps FPSR */
#define OFF_CIR_RESPONSE    (13 * 4)   /* 0x34 — CIR response (read) / mode control (write) */
#define OFF_CIR_RESTORE     (28 * 4)   /* 0x70 — write format word for cpRESTORE */
#endif

/* ------------------------------------------------------------------ */
/* CIR response primitives                                             */
/* ------------------------------------------------------------------ */
/* AN-947 response primitives (MC68881 native bus encoding).
 * Bit 15=CA (come again), Bit 13=DR (0=to-FPU, 1=from-FPU), Bits 7:0=length. */
#define CIR_BUSY             0x8900u  /* Null CA=1 (come again) */
#define CIR_NULL             0x0900u  /* Null CA=0 (release) */
#define CIR_XFER_TO_CP_4    0x9604u  /* EA+Xfer CPU→FPU, 4 bytes, CA=1 */
#define CIR_XFER_TO_CP_8    0x9608u
#define CIR_XFER_TO_CP_12   0x960Cu
#define CIR_XFER_FROM_CP_4  0xB204u  /* EA+Xfer FPU→CPU, 4 bytes, CA=1 */
#define CIR_XFER_FROM_CP_8  0xB208u
#define CIR_XFER_FROM_CP_12 0xB20Cu

/* ------------------------------------------------------------------ */
/* Status register bits (supplement to fpu_periph.h)                   */
/* STATUS is a peripheral-mode register.  The legacy map also decodes  */
/* it in CIR mode; the datasheet map does not (code 10 is Register     */
/* Select there), so poll the Response CIR instead.                    */
/* ------------------------------------------------------------------ */
#define STATUS_CIR_PENDING   0x10u     /* bit 4: cir_response_pending */

/* ------------------------------------------------------------------ */
/* OpWord instruction types: bits [8:6]                                */
/* ------------------------------------------------------------------ */
#define CIR_OPWORD_CPGEN     0x0000u   /* type 000 */
#define CIR_OPWORD_CPSAVE    0x0100u   /* type 100: bits [8:6] = 100 */
#define CIR_OPWORD_CPRESTORE 0x0140u   /* type 101: bits [8:6] = 101 */

/* ------------------------------------------------------------------ */
/* Source format codes (for memory-source / memory-dest operations)     */
/* ------------------------------------------------------------------ */
#define CIR_FMT_LONG         0
#define CIR_FMT_SINGLE       1
#define CIR_FMT_EXTENDED     2
#define CIR_FMT_PACKED       3
#define CIR_FMT_WORD         4
#define CIR_FMT_DOUBLE       5
#define CIR_FMT_BYTE         6

/* ------------------------------------------------------------------ */
/* Command word builder macros                                         */
/* Opcode IDs are MC68881 native encoding (FPOP_* = bits[6:0]).        */
/* ------------------------------------------------------------------ */

/* MC68881 command word format (Motorola convention):
 * R/M=0: source is FP register (bits[12:10]=register number)
 * R/M=1: source is effective address/memory (bits[12:10]=data format)
 * dir(bit13): 0=to-register, 1=from-register (FMOVE reg-to-mem only) */

/* Register-to-register: R/M=0, src_reg [12:10], dst_reg [9:7] */
#define CIR_CMD_REG(src, dst, op) \
    ((u16)(((u16)(src) << 10) | ((u16)(dst) << 7) | (u16)(op)))

/* Memory-to-register: R/M=1, dir=0, fmt [12:10], dst_reg [9:7] */
#define CIR_CMD_MEM2REG(fmt, dst, op) \
    ((u16)(0x4000u | ((u16)(fmt) << 10) | ((u16)(dst) << 7) | (u16)(op)))

/* Register-to-memory: R/M=1, dir=1, fmt [12:10], src_reg [9:7] */
#define CIR_CMD_REG2MEM(fmt, src, op) \
    ((u16)(0x6000u | ((u16)(fmt) << 10) | ((u16)(src) << 7) | (u16)(op)))

/* ------------------------------------------------------------------ */
/* Low-level CIR register access (same base as peripheral)             */
/* ------------------------------------------------------------------ */
static inline void cir_wr(u32 off, u32 v) { Xil_Out32(MC68881_BASE + off, v); }
static inline u32  cir_rd(u32 off)        { return Xil_In32(MC68881_BASE + off); }

/* ------------------------------------------------------------------ */
/* Data placement on the 32-bit port                                    */
/* The datasheet map follows MC68881UM 10.1: 16-bit CIRs and word       */
/* items on D31-D16, byte items on D31-D24, extended-format word 0     */
/* with sign+exponent in bits 31-16.  The legacy map low-aligns them.  */
/* ------------------------------------------------------------------ */
#if MC68881_DATASHEET_CIR_MAP
#define CIR_W16_SHIFT   16
#define CIR_BYTE_SHIFT  24
#else
#define CIR_W16_SHIFT   0
#define CIR_BYTE_SHIFT  0
#endif

/* 16-bit CIRs: Response, Control, Save, Restore, Operation Word,
 * Command, Condition, Register Select. */
static inline void cir_wr16(u32 off, u16 v) { cir_wr(off, (u32)v << CIR_W16_SHIFT); }
static inline u16  cir_rd16(u32 off)        { return (u16)(cir_rd(off) >> CIR_W16_SHIFT); }

/* Operand-CIR item <-> driver layout.  The dialog API below keeps one
 * layout for both maps: byte/word values right-aligned, and extended
 * word 0 with sign+exponent in bits 15-0 (like fp80_t.e).  These convert
 * one 32-bit Operand transfer (word index i of a fmt transfer). */
static inline u32 cir_item_to_bus(u8 fmt, int i, u32 v)
{
    if (fmt == CIR_FMT_BYTE)
        return (v & 0xFFu) << CIR_BYTE_SHIFT;
    if (fmt == CIR_FMT_WORD || (fmt == CIR_FMT_EXTENDED && i == 0))
        return (v & 0xFFFFu) << CIR_W16_SHIFT;
    return v;
}

static inline u32 cir_item_from_bus(u8 fmt, int i, u32 v)
{
    if (fmt == CIR_FMT_BYTE)
        return (v >> CIR_BYTE_SHIFT) & 0xFFu;
    if (fmt == CIR_FMT_WORD || (fmt == CIR_FMT_EXTENDED && i == 0))
        return (v >> CIR_W16_SHIFT) & 0xFFFFu;
    return v;
}

/* Byte count in an evaluate-and-transfer primitive for fmt.  The
 * datasheet map reports 1/2 bytes for byte/word; the legacy map counts
 * 32-bit words. */
static inline u16 cir_xfer_len(u8 fmt, int word_count)
{
#if MC68881_DATASHEET_CIR_MAP
    if (fmt == CIR_FMT_BYTE) return 1;
    if (fmt == CIR_FMT_WORD) return 2;
#else
    (void)fmt;
#endif
    return (u16)(word_count * 4);
}

/* ------------------------------------------------------------------ */
/* Timeout (polls)                                                     */
/* ------------------------------------------------------------------ */
#define CIR_TIMEOUT_POLLS   200000

/* ------------------------------------------------------------------ */
/* Return codes (reuse FPU_OK / FPU_TIMEOUT from fpu_periph.h)         */
/* ------------------------------------------------------------------ */
#define CIR_OK       FPU_OK
#define CIR_TIMEOUT  FPU_TIMEOUT

/* ------------------------------------------------------------------ */
/* API                                                                 */
/* ------------------------------------------------------------------ */

/* Poll CIR_RESPONSE until non-BUSY.  Returns response word or 0 on timeout. */
u16 cir_poll_response(void);

/* Poll CIR_RESPONSE until NULL release.  Returns CIR_OK or CIR_TIMEOUT. */
int cir_wait_null(void);

/* Full reg-to-reg dialog: FADD FPsrc, FPdst etc. */
int cir_cpgen_reg_to_reg(u8 src_reg, u8 dst_reg, u8 opcode);

/* Full mem-to-reg dialog with operand transfer.  operand_words use the
 * driver layout (see cir_item_to_bus). */
int cir_cpgen_mem_to_reg(u8 fmt, u8 dst_reg, u8 opcode,
                         const u32 *operand_words, int word_count);

/* Full reg-to-mem readback (result_words in the driver layout). */
int cir_cpgen_reg_to_mem(u8 fmt, u8 src_reg,
                         u32 *result_words, int word_count);

#endif /* CIR_PERIPH_H */
