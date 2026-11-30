/*
 * fpu_periph.h
 * FPU peripheral driver — register-mapped interface over AXI-Lite.
 * Refactored from mc68881_e2e_test.c for reuse by the M68K emulator.
 */

#ifndef FPU_PERIPH_H
#define FPU_PERIPH_H

#include "xil_io.h"
#include "xil_types.h"

/* ------------------------------------------------------------------ */
/* Base address                                                        */
/* ------------------------------------------------------------------ */
#ifndef MC68881_BASE
#define MC68881_BASE 0x80000000u
#endif

/* ------------------------------------------------------------------ */
/* CIR register map.  Must match the FPGA build's datasheet_cir_map_g: */
/*   0 = legacy CIR map (datasheet_cir_map_g = false)                  */
/*   1 = MC68881UM Table 9-1 map (datasheet_cir_map_g = true)          */
/* Peripheral mode (OPSEL/OPA/OPB/...) uses the same map in both.      */
/* Build with -DMC68881_DATASHEET_CIR_MAP=1 for a datasheet bitstream. */
/* ------------------------------------------------------------------ */
#ifndef MC68881_DATASHEET_CIR_MAP
#define MC68881_DATASHEET_CIR_MAP 0
#endif

/* ------------------------------------------------------------------ */
/* Register offsets (register index * 4)                               */
/* ------------------------------------------------------------------ */
#define OFF_OPSEL    (0  * 4)
#define OFF_OPA_L    (1  * 4)
#define OFF_OPA_H    (2  * 4)
#define OFF_OPA_E    (3  * 4)
#define OFF_OPB_L    (4  * 4)
#define OFF_OPB_H    (5  * 4)
#define OFF_OPB_E    (6  * 4)
#define OFF_RES_L    (7  * 4)
#define OFF_RES_H    (8  * 4)
#define OFF_RES_E    (9  * 4)
#define OFF_STATUS   (10 * 4)
#define OFF_FPCR     (11 * 4)
#define OFF_FPSR     (14 * 4)
#define OFF_MOVE_CFG (23 * 4)
#define OFF_FPIAR    (24 * 4)
#define OFF_CIR_MODE (13 * 4)   /* Mode register in peripheral mode: write 1 to enter CIR mode.
                                  * Use fpu_enter_cir_mode()/fpu_enter_periph_mode(), which also
                                  * work from CIR mode with either map. */

/* Status register bits */
#define STATUS_VALID  0x01u
#define STATUS_BUSY   0x02u

/* ------------------------------------------------------------------ */
/* OPSEL encoding: namespace[31:24] | opcode_id[7:0]                   */
/* CORE_V1 namespace = 0x01                                            */
/* ------------------------------------------------------------------ */
#define OPSEL(id)  (0x01000000u | (u32)(id))

/* MC68881 native opcode IDs (cpGEN command word bits[6:0]).
 * These match the Motorola ISA encoding directly — no translation needed
 * between the 68020 coprocessor interface and the FPGA register file. */
#define FPOP_MOVE     0x00
#define FPOP_INT      0x01
#define FPOP_SINH     0x02
#define FPOP_INTRZ    0x03
#define FPOP_SQRT     0x04
#define FPOP_LOGNP1   0x06
#define FPOP_ETOXM1   0x08
#define FPOP_TANH     0x09
#define FPOP_ATAN     0x0A
#define FPOP_ASIN     0x0C
#define FPOP_ATANH    0x0D
#define FPOP_SIN      0x0E
#define FPOP_TAN      0x0F
#define FPOP_ETOX     0x10
#define FPOP_TWOTOX   0x11
#define FPOP_TENTOX   0x12
#define FPOP_LOGN     0x14
#define FPOP_LOG10    0x15
#define FPOP_LOG2     0x16
#define FPOP_ABS      0x18
#define FPOP_COSH     0x19
#define FPOP_NEG      0x1A
#define FPOP_ACOS     0x1C
#define FPOP_COS      0x1D
#define FPOP_GETEXP   0x1E
#define FPOP_GETMAN   0x1F
#define FPOP_DIV      0x20
#define FPOP_MOD      0x21
#define FPOP_ADD      0x22
#define FPOP_MUL      0x23
#define FPOP_SGLDIV   0x24
#define FPOP_REM      0x25
#define FPOP_SCALE    0x26
#define FPOP_SGLMUL   0x27
#define FPOP_SUB      0x28
#define FPOP_SINCOS   0x30  /* 0x30-0x37; cos register in bits[2:0] */
#define FPOP_CMP      0x38
#define FPOP_TST      0x3A
/* Non-cpGEN operations (peripheral OPSEL only, not in CIR bits[6:0]) */
#define FPOP_MOVEM    0x40
#define FPOP_NOP      0x41
#define FPOP_FSCC     0x42
#define FPOP_FBCC     0x43
#define FPOP_FDBCC    0x44
#define FPOP_FTRAPCC  0x45
#define FPOP_FSAVE    0x46
#define FPOP_FRESTORE 0x47

/* ------------------------------------------------------------------ */
/* FP80: 80-bit extended precision {sign+exp[15:0], sig_hi, sig_lo}    */
/* ------------------------------------------------------------------ */
typedef struct {
    u32 e;   /* bits [15:0] = sign(15) + exponent(14:0) */
    u32 h;   /* significand bits [63:32] */
    u32 l;   /* significand bits [31:0]  */
} fp80_t;

#define FP80(e, h, l) ((fp80_t){(e), (h), (l)})
#define FP80_ZERO      FP80(0x0000, 0x00000000, 0x00000000)
#define FP80_SNAN      FP80(0x7FFF, 0xBFFFFFFF, 0xFFFFFFFF)  /* signaling NaN */

/* FMOVECR move_cfg helper: dst_idx in [11:9], fmovecr_enable in [26] */
#define MOVE_CFG_FMOVECR(dst) (0x04000000u | (((u32)(dst) & 7) << 9))

/* ------------------------------------------------------------------ */
/* Timeout (polls) — ~200ms at 200 MHz with ~500ns AXI read latency   */
/* ------------------------------------------------------------------ */
#define FPU_TIMEOUT_POLLS  200000

/* ------------------------------------------------------------------ */
/* Return codes                                                        */
/* ------------------------------------------------------------------ */
#define FPU_OK        0
#define FPU_TIMEOUT  -1
#define FPU_BUS_ERR  -2

/* ------------------------------------------------------------------ */
/* API                                                                 */
/* ------------------------------------------------------------------ */

/* Low-level register access */
static inline void fpu_wr(u32 off, u32 v) { Xil_Out32(MC68881_BASE + off, v); }
static inline u32  fpu_rd(u32 off)        { return Xil_In32(MC68881_BASE + off); }

/* CIR/peripheral mode switching.  The FPU resets into CIR mode.
 *
 * Enter CIR mode: write 1 to code 13.  From peripheral mode this is the
 * mode register in both maps.  From CIR mode it is the legacy Response CIR
 * (a write of 1 keeps CIR mode) or, with the datasheet map, the odd half of
 * Instruction Address, which a 32-bit port does not decode (ignored).
 *
 * Enter peripheral mode: the legacy map leaves CIR mode on a write of 0 to
 * code 13 from either mode.  The datasheet map leaves CIR mode on a write
 * of 0 to the Response CIR (code 0), but code 0 is OPSEL in peripheral
 * mode, so enter CIR mode first to make the second write unambiguous. */
static inline void fpu_enter_cir_mode(void) { fpu_wr(OFF_CIR_MODE, 1); }

static inline void fpu_enter_periph_mode(void)
{
#if MC68881_DATASHEET_CIR_MAP
    fpu_wr(OFF_CIR_MODE, 1);    /* now in CIR mode, whatever the start */
    fpu_wr(0 * 4, 0);           /* Response CIR write, D16 = 0: leave CIR */
#else
    fpu_wr(OFF_CIR_MODE, 0);
#endif
}

static inline void fpu_set_cir_mode(int on)
{
    if (on)
        fpu_enter_cir_mode();
    else
        fpu_enter_periph_mode();
}

/* Check bus connectivity (returns 0 if FPU responds) */
int  fpu_probe(void);

/* Load operands into OPA/OPB registers */
void fpu_load_opa(fp80_t v);
void fpu_load_opb(fp80_t v);

/* Read result from RES registers */
fp80_t fpu_read_res(void);

/* Wait for operation completion (returns FPU_OK or FPU_TIMEOUT) */
int  fpu_wait_done(void);

/* Execute a binary operation: result = op(a, b) */
int  fpu_exec(u8 opcode, fp80_t a, fp80_t b, fp80_t *result);

/* Execute a unary/monadic operation: result = op(a) */
int  fpu_exec_unary(u8 opcode, fp80_t a, fp80_t *result);

/* FMOVECR: load constant from ROM into result */
int  fpu_movecr(u8 rom_offset, fp80_t *result);

/* Control/status register access */
u32  fpu_read_fpsr(void);
u32  fpu_read_fpcr(void);
void fpu_write_fpcr(u32 val);
u32  fpu_read_fpiar(void);
void fpu_write_fpiar(u32 val);

/* FP80 comparison with tolerance (from e2e_test.c) */
int  fp80_close(fp80_t got, fp80_t exp, u32 tol_hi, u32 tol_lo);

#endif /* FPU_PERIPH_H */
