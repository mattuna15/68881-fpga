# FPU Progress Checklist

Master checklist for implementation progress, protocol closure, and known defects.
This consolidates content previously tracked in:
- `docs/mc68881_plan_checklist.txt`
- `docs/defect_checklist.md`
- `docs/section7_coprocessor_interface_checklist.md`

## Implementation Plan

MC68881 VHDL-2008 Implementation Plan (Checklist)
=================================================

Scope: Full 80-bit extended-precision MC68881-compatible FPU for M68000 bus.
Target: Xilinx Artix-7 (100T/200T), DSP-pipelined datapath, cycle counts per datasheet.

Legend:
[ ] Not started
[~] In progress
[x] Done

A) Design Quality Improvements (from review)
--------------------------------------------
[x] A1. Replace magic numbers in mc68881_top with package constants for field widths.
    - Define widths in mc68881_pkg.vhd and use for result_lo/result_hi/result_ex.

[x] A2. Decompose the top-level state machine into focused processes.
    - Split bus handling, ALU control, and status management.
    - Keep cycle-count timing behavior intact.

[x] A3. Normalize signal naming conventions.
    - Choose a consistent convention for registered signals (e.g., _r or _reg).
    - Apply across top-level and ALU interface signals.

[x] A4. Expand opcode encoding space beyond 4-bit OPSEL.
    - Replace fixed 4-bit decode path with an extensible opcode namespace.
    - Keep backward compatibility for existing OPSEL values used by testbenches.

[x] A5. Introduce explicit operation classes for scalability.
    - Split execution/control paths for arithmetic, move, program-control, and system-control ops.
    - Avoid adding new opcode behavior through ad-hoc special-cases in top-level processes.

[x] A6. Centralize opcode metadata in a single descriptor table.
    - Define per-op decode ID, class, ALU latency, cycle model hook, and exception policy.
    - Remove duplicated per-op case logic across pkg/top/ALU/testbench mapping points.

[x] A7. Replace raw move_cfg bitfield usage with typed decode records.
    - Decode move mode/format/control selector/mask/order into named fields once.
    - Keep FMOVE/FMOVEM semantics unchanged while reducing bit-index coupling.

[x] A8. Refactor FPSR/FPCR exception handling to per-op policy.
    - Move exception classification from result heuristics to opcode-aware rules.
    - Prepare for full C4/C5 behavior (condition codes, accrued flags, restart/FPIAR interactions).

[x] A9. Remove dead `drop_bits` variable from case-on-precision rounding.
    - Removed from mc68881_fp80_mul_unit.vhd, mc68881_divrem_unit.vhd, mc68881_pkg.vhd.

[x] A10. Consolidate duplicated shift_right_with_sticky.
    - Exposed shift_right_with_sticky in mc68881_pkg package header.
    - Removed local copies from mc68881_divrem_unit.vhd and mc68881_fp80_addsub_unit.vhd.
    - GHDL synth verified: package-level function works from clocked processes.
    - apply_rounding not consolidated: divrem version has extra inexact_out parameter;
      addsub/mul have inline rounding logic tightly coupled to their state machines.

B) Functional Completeness (Core Missing Ops)
---------------------------------------------
[x] B1. Implement FSQRT (square root).
    - Target cycle count ~120 (per datasheet guidance).

[x] B2. Implement FMOVE/FMOVEM family per programming guide section 3.3.1.
    - Register transfer (FPR<->FPR).
    - Move to/from memory for single/double/extended precisions.
    - Move to/from control registers (FPCR/FPSR/FPIAR).
    - Done: FMOVE for integer B/W/L source formats.
    - Done: FMOVE packed-decimal (.P) with static/dynamic k-factor.
    - Done: FMOVECR constant ROM fetch (#ccc,FPn).
    - Done: FMOVEM Dn bitmask mode and -(An) bit-order rules.

[x] B3. Complete dyadic operations set (guide section 3.3.2).
    - Done: FADD, FSUB, FMUL, FDIV.
    - Done: FCMP, FMOD, FREM, FSCALE, FSGLDIV, FSGLMUL.

[x] B4. Implement monadic arithmetic/data ops (guide section 3.3.3).
    - FABS, FNEG, FINT, FINTRZ, FGETEXP, FGETMAN, FTST.
    - Keep IEEE-class behavior aligned for zero/inf/nan inputs.

[x] B5. Implement transcendental operations (guide section 3.3.3).
    - FACOS, FASIN, FATAN, FATANH, FCOS, FCOSH.
    - FETOX, FETOXM1, FLOGN, FLOGNP1, FLOG10, FLOG2.
    - FSIN, FSINCOS, FSINH, FTAN, FTANH, FTENTOX, FTWOTOX.
    - Done subset: FSIN, FCOS, FTAN, FSINCOS.
    - Done: FACOS, FASIN, FATAN, FATANH, FCOSH.
    - Done: FETOX, FETOXM1, FLOGN, FLOGNP1, FLOG10, FLOG2.
    - Done: FSINH, FTANH, FTENTOX, FTWOTOX.

[x] B6. Implement program-control instruction set (guide section 3.3.4).
    - FBcc, FDBcc, FScc, FNOP.
    - Ordered/unordered condition-code variants and NaN behavior.
    - FPU condition-code generation from FCMP/FTST results.
    - Done: decode/class metadata and conditional execution wiring are in place for
      FScc/FBcc/FDBcc.
      FScc evaluates FPSR CC flags and returns byte true/false in result low byte.
      FBcc now reports condition/branch outcome via `ADDR_CIR_RESPONSE`.
      FDBcc now applies DBcc-style decrement/branch decision and reports updated low-word counter
      plus condition/decrement/branch flags via `ADDR_CIR_RESPONSE`.
      Signaling-condition + unordered (`NAN`) path now reports null response and raises BSUN
      in EXC/AEXC with exception-time FPIAR capture.
      Conditional-response ordering and BSUN trap-gating status are now enforced in the
      register-mapped dialog model (`STATUS`/`CIR_RESPONSE`).

[x] B7. Implement system-control instruction set (guide section 3.3.5).
    - FSAVE, FRESTORE.
    - FTRAPcc (#<data>.W/.L and no-immediate forms).
    - Done: FSAVE/FRESTORE wired through cross-process request/completion handshake
      (sys_ctrl_save_req/restore_req → bus_frame_proc frame countdown → result_ready).
    - Done: FTRAPcc evaluates FPSR CC via shared conditional path (OP_CLASS_PROG_CTRL),
      requests trap when condition true, participates in BSUN/CIR response protocol.

[x] B8. Implement packed-decimal and decimal conversion path.
    - Packed-decimal encode/decode and edge cases.
    - Rounding and k-factor handling per FMOVE .P behavior.
    - Done: FMOVE .P transports a 96-bit packed payload through the existing
      register interface (`OPA_E`/`RES_E` upper 16 bits carry packed bits 95:80;
      lower 80 bits remain in `*_H/*_L/*_E[15:0]`).
    - Done: FMOVE reg->mem packed path emits explicit packed metadata fields
      (SM/SE/YY and exponent nibbles) plus decimal mantissa digits for all
      finite sources (integer and non-integer) with static/dynamic k-factor
      rounding using round-to-nearest-even.
    - Done: FMOVE mem->reg packed path decodes all 17 BCD mantissa digits via
      FP80 arithmetic accumulation with unbounded exponent scaling (+/-9999).
      Distinguishes infinity from NaN (producing canonical QNaN for NaN inputs;
      payload preservation resolved in C2 / DEF-DIVREM-002).
    - Done: OPERR exception raised for invalid BCD nibbles (A-F) in packed
      mem->reg decode via `packed96_has_invalid_bcd` checker and
      `exc_event_force_invalid_reg` signal.
    - Done: INEX1 detection on packed reg->mem (round-trip compare mirrors
      single/double pattern, sets `move_exc_force_inexact`).
    - Done: 17-digit precision-limit inexact detection — residual check
      after digit extraction catches FP80 values with >17 significant
      decimal digits (previously only k-factor truncation was detected).
    - Done: subnormal pre-normalization — leading mantissa zeros are
      counted to correct the exp10 estimate before digit extraction,
      preventing all-zero mantissa output for subnormal inputs.
    - Done: full packed conversion moved into dedicated
      `mc68881_packed_decimal_unit` (single in-flight request, sequential
      micro-state flow, integer/BCD decode accumulation via `fp80_from_u64`,
      and bounded variable-latency completion).
    - Done: top-level default restored to full packed behavior
      (`packed_decimal_full_g=true`) with fallback path retained only for
      debug (`packed_decimal_full_g=false`) synthesis bisect builds.
    - Done: packed testbenches now run against the default configuration
      (no testbench-only generic override required to force full packed mode).
    - Done: `result_ex_hi_reg` explicitly cleared on single/double/extended
      reg->mem paths to prevent stale packed metadata leakage.
    - Done: test coverage for zero, negative (-42), infinity round-trips,
      non-integer (1.25) encode/decode round-trip, invalid BCD OPERR, and
      round-to-nearest-even (banker's rounding for exact-halfway cases).

C) Exception Handling & Edge Cases
----------------------------------
[x] C1. Add denormal handling coverage.
    - MC68881 normalizes denormalized inputs before arithmetic (biased exp 0 → true exp 1 - lz).
    - Subnormal input normalization added to: add_sub_fp80, mul_fp80, div_fp80, fscale_fp80,
      mc68881_fp80_mul_unit (ST_UNPACK), mc68881_fp80_addsub_unit (ST_UNPACK),
      mc68881_divrem_unit (DIV and MOD/REM dispatch).
    - Subnormal (gradual underflow) output added to: add_sub_fp80, mul_fp80, div_fp80,
      mc68881_fp80_mul_unit (ST_NORM_ROUND), mc68881_fp80_addsub_unit (ST_NORM_ROUND).
    - Tests: FADD(subnormal,0)=identity, FMUL(subnormal,2)=doubled, FDIV(subnormal,1)=identity.

[x] C2. Improve NaN propagation details.
    - SNaN vs QNaN discrimination implemented (DEF-DIVREM-002, closed).
    - fp80_is_snan/fp80_is_qnan/fp80_quiet_nan/fp80_propagate_nan added to pkg.
    - INVALID fires only for SNaN inputs; QNaN propagates silently with payload preserved.
    - Two-NaN priority: SNaN over QNaN, destination over source for same type.
    - Divrem, sgl_ops, trig units all use payload-preserving NaN propagation.
    - Domain errors (0/0, inf/inf, sqrt(neg), trig(inf)) still produce canonical QNaN.
    - REVIEW FINDING (critical): NaN payloads destroyed. All units return canonical_qnan()
      with a fixed pattern instead of propagating the input NaN payload. Datasheet
      Section 4.5.4 requires input NaN payload preservation (with SNaN quieted by
      setting fraction MSB). Two-NaN priority (SNaN > QNaN, destination > source)
      is also missing.
    - FIXED: FPCP-generated NaN pattern corrected. canonical_qnan/canonical_nan
      now returns all-ones mantissa (0xFFFFFFFFFFFFFFFF) per datasheet.

[x] C3. Expand exception detection tests.
    - FPSR EXC byte remapped to MC68881 8-bit layout: INEX1(0), INEX2(1), DZ(2),
      UNFL(3), OVFL(4), OPERR(5), SNAN(6), BSUN(7).
    - FPCR enable byte mirrors EXC at bits 15-8.
    - INVALID split into SNAN (signaling NaN input) and OPERR (domain error).
      OPERR guarded against NaN propagation (not a_nan and not b_nan).
    - INEXACT mapped to INEX2 (arithmetic inexact). INEX1 reserved for packed decimal.
    - FPSR AEXC byte: 5-bit MC68881 layout with IOP = SNAN|OPERR,
      UNFL = UNFL AND (INEX2|INEX1), INEX = INEX2|INEX1|OVFL.
    - CIR post-instruction vector selection: SNAN > OPERR > OVFL > UNFL > DZ > INEX2 > INEX1.
      BSUN handled separately in CIR_COND_CHECK for conditional instructions.
    - Tests: SNAN vs OPERR discrimination (CIR T46A/T46B), SNAN > DZ priority (T46).
    - FATANH(+/-1) and FLOGNP1(-1) DZ already fixed in prior work.

[x] C4. Complete FPCR/FPSR architectural fields.
    - FPCR exception-enable byte implemented: enables checked in CIR_EXECUTE_DONE
      for 7 arithmetic exception types (SNAN, OPERR, OVFL, UNFL, DZ, INEX2, INEX1);
      BSUN enable checked separately in CIR_COND_CHECK.
    - FPSR EXC/AEXC byte positions at bits 15-8 and 7-0 per datasheet.
    - EXC status byte cleared then set per operation (Section 2.3.3).
    - AEXC combination logic per datasheet Table 2-2.
    - CIR post-instruction exception trapping with correct vector selection.
    - fpsr_cc_from_result sets N bit independently from sign per Table 2-1.

[x] C5. Track FPIAR behavior across exceptions and restart points.
    - fpiar_issue_snapshot_reg captures CIR instruction PC at issue time.
    - On exception (exc_flags /= x"00"), FPIAR restored from snapshot per capture_fpiar_on_exception policy.
    - FMOVEM read/write of FPIAR register fully functional.
    - CIR dialog testbench verifies FPIAR capture across exception flows.

D) Verification / Testbench Coverage
------------------------------------
[x] D1. Add self-checking testbenches for each newly implemented opcode.
    - All 48 opcodes have explicit self-checking tests across ALU, torture, CIR,
      fmove/fmovem, fmovecr, and op_class_dispatch testbenches.
    - 349 self-checking tests pass (GHDL).

[x] D2. Log key transactions in testbenches using report (severity note).
    - Include expected vs observed values.

[x] D3. FP80 value checks must compare encoding fields.
    - Deconstruct sign/exponent/mantissa or recomposition from bus words.
    - Do not compare raw integer literals to FP80 results.

[x] D4. Cycle-count verification for all newly implemented ops.
    - 18 arithmetic/monadic ops verified (258 assertions across base + memory source variants).
    - Move ops (FMOVE FPR↔FPR, mem extended, FMOVEM list) verified.
    - All 19 transcendental ops verified: SIN/COS FPM=120, TAN FPM=156, SINCOS FPM=124,
      15 general transcendentals FPM=132, plus memory source variant spot checks
      (ETOX, LOGN, ATAN across integer/single/double/extended/packed).

[x] D5. Add opcode matrix coverage from programming guide sections 3.3.1-3.3.5.
    - All categories covered: 48/48 ops tested.
    - 3.3.1 Data Movement: FMOVE (all formats), FMOVEM, FMOVECR (14 constants).
    - 3.3.2 Arithmetic: all 10 ops.
    - 3.3.3 Transcendental: all 19 ops.
    - 3.3.4 Program Control: FNOP, FScc, FBcc, FDBcc, FTRAPcc.
    - 3.3.5 System Control: FSAVE, FRESTORE.

[x] D6. Add format-specific FMOVE/FMOVEM tests.
    - Done: S/D/X source conversions with all 4 rounding modes, subnormal/overflow edge cases.
    - Done: Integer sources B/W/L tested via CIR and fmove testbenches.
    - Done: FMOVECR 14 constants verified. FMOVEM save/restore sequences.
    - Done: Packed decimal destination (encode path) tested via 14 `reg_to_mem_packed` cases
      in tb_mc68881_fmove_fmovem.
    - Done: FMOVEM dynamic register list (Dn bitmask, predecrement order) tested in
      tb_mc68881_fmove_fmovem.
    - Done: Integer store conversions FPn → B/W/L via CIR dialog (tests 66-71):
      long ±, word ±, byte negative, fractional truncation.
    - All D6 format-specific tests complete.

E) Bus Interface & Timing (Confirmations)
-----------------------------------------
[x] E1. DSACK behavior per Table 10.
    - Single-shot encoding tests cover 32-bit (A4=0 and A4=1), 16-bit, 8-bit, and wait-state responses.
    - Multi-beat sequencing tests verify DSACK state machine cycles IDLE→WAIT_ASSERT→ASSERTED→IDLE
      for 2-beat (16-bit) and 4-beat (8-bit) read/write transfers with data integrity readback.
[x] E2. Address decoding for all register spaces.
[x] E3. Access size handling for 8/16/32-bit.
    - Multi-beat write+readback tests confirm correct register capture across repeated narrow bus cycles.
[x] E4. Microsequencer for cycle-accurate timing.

F) Datasheet Conformance (MC68881UM Review Findings)
-----------------------------------------------------
[x] F1. Fix NaN-to-extended conversion destroying NaN (becomes infinity).
    - FIXED: fp80_from_single and fp80_from_double now copy source fraction bits
      into extended mantissa, left-justified, preserving NaN payloads.

[x] F2. Fix format conversion rounding (fp80_to_single / fp80_to_double).
    - FIXED: `fp80_to_single` and `fp80_to_double` now apply guard/round/sticky
      rounding using the active FPCR rounding mode (RN/RZ/RM/RP).
    - FIXED: tie-to-even behavior is implemented for round-to-nearest mode.
    - Regression coverage: `tb/tb_mc68881_fmove_fmovem.vhd` now checks single
      and double halfway cases across rounding modes.

[x] F3. Add exception handling to FMOVE operations.
    - FIXED: FPU_OP_MOVE now routes conversion-complete events through the same
      exception-classification path used by ALU-valid completions.
    - FMOVE conversion paths now drive EXC/AEXC/CC/FPIAR side effects via
      op-policy metadata (`EXC_POLICY_ARITH`) instead of bypassing classification.
    - Regression coverage: `tb/tb_mc68881_fmove_fmovem.vhd` now includes a
      FMOVE single-qNaN mem->reg case that asserts FPSR invalid/AEXC invalid
      and exception-time FPIAR capture.

[x] F4. Fix format conversion overflow/underflow behavior.
    - FIXED: overflow handling in `fp80_to_single/double` now follows rounding
      mode semantics (RN -> infinity; RZ/RM/RP -> directed finite/infinity result).
    - FIXED: underflow conversion path now emits gradual-underflow subnormals
      instead of unconditional zero flush.
    - FIXED: FMOVE reg->mem exception classification preserves destination-format
      range status so directed overflow-to-max-finite and non-zero subnormal
      results still assert FPSR EXC/AEXC overflow/underflow.
    - Regression coverage: `tb/tb_mc68881_fmove_fmovem.vhd` now checks single
      and double minimum-subnormal conversion, single overflow mode behavior,
      and EXC/AEXC overflow/underflow signaling for those conversions.

[x] F5. Fix FGETEXP(infinity) and FGETMAN(infinity).
    - FIXED: Both now return NaN (all-ones mantissa) for infinity input per datasheet.

[x] F6. Fix FSCALE NaN source operand handling.
    - FIXED: FSCALE now checks for NaN source/destination before scaling.
      Returns canonical NaN when either operand is NaN.

[x] F7. Fix FMOD/FREM signed zero preservation.
    - FIXED: Zero-dividend result now preserves sign from input operand.

Notes:
- Priorities from the review: FSQRT, FMOVE/FMOVEM, FCMP/FTST first; refactor top state machine next.
- Checklist expanded using docs/68881-programming.txt (instruction groups + format/control details).
- CIR coprocessor interface closure plan is tracked in
  this checklist under "CIR Coprocessor Interface Closure".
- Maintain VHDL-2008 compatibility and avoid vendor-specific primitives.
- Use scripts/run_tests.ps1 for local verification (set GHDL_EXE if needed).
- For LUT/area regression checks, use non-incremental synthesis only.
- Before comparing utilization between commits, disable run-level incremental reuse:
  AUTO_INCREMENTAL_CHECKPOINT=0 and INCREMENTAL_CHECKPOINT="" on run synth_1.
- Record LUT signoff numbers from report_utilization on a clean run, and use
  report_utilization -hierarchical for hotspot ranking.

## Defect Tracking

# Defect Checklist

Track known functional defects that are intentionally not enforced as hard regressions yet.
Keep this list short, actionable, and updated whenever a defect is fixed or newly discovered.

## Open Defects

### DEF-CIR-003: VHDL needs command-only FSM trigger for real 68000 bus
- Status: Closed (2026-03-24)
- Files: `src/mc68881_top.vhd`, `validation/hello_world/src/emu_memory.c`
- Description: SFP004/Mega STE software writes only the Command register (no
  OpWord). The auto-inject OpWord in emu_memory.c only worked for Musashi.
- Resolution: Added command-only trigger in CIR_IDLE: when cir_command_written
  is set alone and cir_instr_type = CIR_TYPE_CPGEN, FSM transitions to DECODE.
  Safe because cir_instr_type defaults to cpGEN at reset. Removed auto-inject
  from emu_memory.c. All 13 GHDL testbenches pass.

### DEF-CIR-002: FPU_HARD.PRG SFP004 peripheral protocol not supported
- Status: Closed (2026-03-24)
- Files: `src/mc68881_pkg.vhd`, `src/mc68881_top.vhd`, `validation/hello_world/src/emu_memory.c`,
  `validation/hello_world/src/cir_periph.h`, `validation/hello_world/src/cir_periph.c`
- Description: FPU_HARD.PRG (Quidnunc 1991, Atari SFP004) hung polling $FFFA40
  for $9608 after writing FSIN.D command. Two issues: (1) SFP004 writes Command
  without OpWord — CIR FSM needs both. (2) Response encoding used MC68020 CIR
  format ($7008/$6008) instead of MC68881 native AN-947 format ($9608/$B208).
- Resolution: Changed VHDL cir_response_gen to output AN-947 native primitives
  (CA=1, DR, length). Added auto-inject cpGEN OpWord in emu_memory.c when Command
  write arrives without a preceding OpWord. Updated CIR_PRIM_BUSY=$8900 (Null CA=1),
  CIR_PRIM_NULL=$0900 (Null CA=0). All 13 GHDL testbenches pass.

### DEF-BLT-001: Blitter icon corruption with NFSR + non-zero skew

**Severity:** Medium (cosmetic — floppy and desktop are functional)

**Symptom:** Desktop floppy icon (DISK A) draws correctly, but ghost/shifted
copies appear to the right. Labels show repeated "A A A A A". Affects icon
drawing only; menus and windows render correctly after NFSR zero-fill fix.

**Blitter parameters triggering the bug:**
- `hop=2 op=7 skew=$44` — source AND dest, NFSR=1, skew_amt=4
- `hop=2 op=4 skew=$44` — source AND NOT dest, NFSR=1, skew_amt=4

**Root cause:** The barrel shifter produces data that leaks past the endmask
boundary when NFSR is active with a non-zero skew amount. The interaction
between `src_prev` (used as last bus value for NFSR), the 4-bit skew shift,
and the endmask clipping is not correctly matching Hatari's behavior.

**Action:** Compare `blitter_emu.c` step-by-step against Hatari's
`Blitter_SourceShift()` and `Blitter_Step()` for the NFSR + skew path.
Key areas: NFSR evaluation timing (Hatari: at x_count==2), barrel shift
buffer update order, and the "weird" NFSR+FXSR combined case with two
extra SourceShift+SourceFetch(true) calls.

**File:** `validation/hello_world/src/blitter_emu.c`

### DEF-CIR-001: Pending dialog dropped when EXECUTE ends mid-command (68882)
- Status: Closed (2026-03-24)
- Files: `src/mc68881_top.vhd` (cir_write_proc pending seen flag clear)
- Description: Back-to-back 68882 instructions could lose the second instruction
  if its OpWord arrived near the end of the first operation. The
  `pending_opword_seen_reg`/`pending_cmd_seen_reg` flags were cleared on any
  exit from `CIR_EXECUTE`, but a partially received pending instruction (OpWord
  arrived, Command not yet) lost its OpWord flag when the FSM moved to
  `CIR_EXECUTE_DONE`.
- Resolution: Changed flag clear condition from `cir_state_reg /= CIR_EXECUTE`
  to `cir_state_reg = CIR_PENDING_DECODE or cir_state_reg = CIR_IDLE`. Flags
  are now only cleared when the pending instruction is consumed or the FSM
  returns to idle.
- Source: PR #59 codex review

### DEF-USB-001: HID interface number hardcoded to 0

**Severity:** Medium (affects composite USB devices)

**Symptom:** `SET_PROTOCOL` and `SET_REPORT` (LED update) use `wIndex=0`
regardless of the actual HID interface number detected during enumeration.
Composite keyboards/mice with HID on interface != 0 may fail to switch to
boot protocol or update LEDs.

**Root cause:** `validation/hello_world/src/usb_hid.c` — `find_hid_keyboard()`
and `find_hid_mouse()` detect and print the interface number but the setup
requests hardcode `wIndex=0`.

**Action:** Store detected interface number and use it in `SET_PROTOCOL` and
`SET_REPORT` class requests.

**Source:** PR #59 codex review

## Closed Defects

### DEF-TIMING-002: `packed_decimal_full_g=false` Build Fails Timing By >100 ns (GitHub #70)
- Status: Closed (2026-11-26)
- Files: `src/mc68881_top.vhd`, `src/mc68881_top.xdc`, `tb/tb_mc68881_packed_lite.vhd`,
  `scripts/run_tests.ps1`, `.githooks/pre-push`, `.github/workflows/ghdl.yml`
- Reproduction (before fix): non-incremental synth + impl with generics
  `fpu_lite_g=false packed_decimal_full_g=false` gave `WNS -131.986 ns`,
  `TNS -36533.031 ns`, 3765 failing endpoints.  Worst families:
  - `fp_reg_file_reg` / `move_cfg_decoded_reg[src_idx]` -> `result_ex_reg`,
    `result_ex_hi_reg` (-132 / -113 ns): FMOVE.P reg->mem evaluated
    `fp80_to_packed96_fast` (int truncate + divide-by-10 chain) in one cycle
    inside `alu_control_proc`.
  - `operand_hi16_reg` -> `fp_reg_file_reg`, `result_*`, `exc_event_*`
    (about -43 ns): FMOVE.P mem->reg evaluated `packed96_to_fp80_fast` +
    `packed96_has_invalid_bcd` in one cycle.
  - Synthesis also raised two CRITICAL WARNINGs: the packed-unit MCP in the XDC
    used `get_pins` without `-quiet`, and `packed_unit_inst` does not exist in
    this build.
- Resolution summary:
  - Both packed engines now use the deferred `packed_req_*` /
    `packed_result_valid_reg` handshake in `alu_control_proc` (no more inline
    fast conversion).
  - `packed_engine_bypass_g` contains `packed_fast_proc`, which captures the
    fast encoder/decoder outputs exactly `PACKED_FAST_CYCLES` (10) edges after
    the request registers load.
  - `mc68881_top.xdc`: 10-cycle setup / 9-cycle hold MCP from
    `packed_req_{fp,word,fallback,mode}_reg` to `packed_result_*_reg`
    (`-quiet`; inactive in the full-engine build); `-quiet` added to the
    full-engine packed-unit MCP.
  - New self-checking TB `tb_mc68881_packed_lite` (DUT built with
    `packed_decimal_full_g => false`): encode of 100, -7, 1234567, +inf and +0;
    decode of 1E+2, -3E+0 and 9E+5; invalid BCD sets EXC.OPERR.
- Closure evidence (2026-11-27, Vivado 2025.2, xc7a200t-1, 50 MHz, non-incremental,
  `packed_decimal_full_g=false`): `WNS 0.001 ns`, `TNS 0.000 ns`, `WHS 0.018 ns`,
  `THS 0.000 ns`, 0 failing of 27237 endpoints; 0 synthesis critical warnings.
  `report_exceptions -coverage`: the new 10/9 MCP covers 93 endpoints
  (178 from-pins, 94 to-pins).  Post-impl `Slice LUTs 62367 / 134600 (46.34%)`,
  `Slice Registers 13060`, `Block RAM 10.5`.  Remaining worst paths are not
  packed-related (`move_cfg_decoded_reg[src_idx]` -> `cir_operand_staging_reg`,
  trig `tmp_reg` -> `result_reg`).  The setup margin is small, so re-run this
  build after any change that touches those paths.
  `scripts/run_tests.ps1` passes, including the new `tb_mc68881_packed_lite`.

### DEF-LUT-002: Further LUT Reduction via FP Unit Sharing
- Status: Closed (2026-03-03)
- Files: `src/mc68881_alu.vhd`, `src/mc68881_divrem_unit.vhd`,
  `src/mc68881_modrem_post_unit.vhd`, `src/mc68881_packed_decimal_unit.vhd`,
  `src/mc68881_top.vhd`, `src/mc68881_trig_unit.vhd`, `src/mc68881_fp80_mul_unit.vhd`,
  `tb/tb_mc68881_alu.vhd`, `tb/tb_mc68881_known_defects.vhd`
- Description: Post-DEF-LUT-001 utilization was ~66K LUTs (49%) with 65 DSPs.
  The ALU, modrem post, and packed decimal units each had their own dedicated
  `mc68881_fp80_mul_unit` and `mc68881_fp80_addsub_unit` instances, but these
  consumers are mutually exclusive (ALU dispatches to exactly one at a time).
- Resolution summary:
  - Removed local FP mul/add instances from `mc68881_modrem_post_unit` and
    `mc68881_packed_decimal_unit`. Added shared FP operation ports instead.
  - Added passthrough FP ports to `mc68881_divrem_unit` for modrem post requests.
  - Added operand mux in `mc68881_alu` to route FP requests from ALU's own ops,
    modrem post, or packed decimal to the single shared mul/add instance pair.
  - Done/result signals broadcast to all consumers (only active consumer checks).
  - Converted `mc68881_fp80_mul_unit` from async to sync reset for DSP48E1
    pipeline register packing (A1/A2, B1/B2, P registers absorbed into DSP).
  - Updated trig unit's divrem instance and testbenches for new port signatures.
  - Result: 60,688 LUTs (45.09%), 33 DSPs (4.46%) — down from ~66K LUTs, 65 DSPs.
  - Savings: ~5,300 LUTs, 32 DSPs freed. All GHDL regression tests pass.

### DEF-LUT-001: Reduce LUT Usage via Sequential FP Unit Reuse
- Status: Closed (2026-03-03)
- Files: `src/mc68881_alu.vhd`, `src/mc68881_modrem_post_unit.vhd`,
  `src/mc68881_packed_decimal_unit.vhd`, `src/mc68881_top.xdc`
- Description: Post-synth utilization after DEF-TIMING-001 was 88,138 LUTs (65.48%).
  Three units besides trig still inlined combinational `mul_fp80` and `add_sub_fp80`,
  each creating massive LUT cones for unpack/multiply/add/normalize/round logic.
- Resolution summary:
  - Instantiated `mc68881_fp80_mul_unit` and `mc68881_fp80_addsub_unit` in ALU,
    modrem post, and packed decimal units, replacing combinational FP calls with
    start/busy/done handshake.
  - ALU: ADD/SUB/MUL now use sequential units; CMP/ABS/NEG/INT/INTRZ/GETEXP/GETMAN/TST
    remain lightweight combinational with reduced 2-cycle MCP (from 5-cycle).
  - Modrem post: ST_FP_ADD and ST_FP_MUL use sequential units; removed `mod_fp_wait_count_reg`
    and `DONT_TOUCH` attributes on result registers.
  - Packed decimal: AR_ST_WAIT mul/add commits use sequential units;
    `fp80_to_int_trunc` kept combinational with reduced 2-cycle MCP.
  - XDC: Removed old 5-cycle MCP constraints for ALU simple ops, packed mul/add,
    and modpost add/mul. Replaced with 2-cycle MCPs for remaining lightweight paths.
  - Result: ~66K LUTs (49%), 65 DSPs — down from 88,138 LUTs (65.48%).

### DEF-TIMING-001: Trig FP Engine Uses MCP-Guarded Combinational FP80 Datapaths
- Status: Closed (2026-03-02)
- Files: `src/mc68881_fp80_mul_unit.vhd` (new), `src/mc68881_fp80_addsub_unit.vhd` (new),
  `src/mc68881_trig_unit.vhd`, `src/mc68881_top.xdc`
- Resolution summary:
  - Created sequential `mc68881_fp80_mul_unit` (4-cycle: IDLE->UNPACK->MULTIPLY->NORM_ROUND)
    and `mc68881_fp80_addsub_unit` (5-cycle: IDLE->UNPACK->ALIGN->ADDSUB->NORM_ROUND)
    with start/busy/done handshake matching the existing `trig_div_inst` pattern.
  - Replaced combinational `mul_fp80` / `add_sub_fp80` calls in trig unit's
    `ST_FP_MUL` and `ST_FP_ADD` case arms with sequential unit delegation.
  - Removed all trig MUL/ADD MCP constraints from XDC (mul_a/b_reg->tmp_reg,
    add_a/b/rm/rp_reg->tmp_reg, a/x_reg->tmp_reg 4-cycle paths).
  - `tmp_reg` is now only written from registered sequential unit outputs
    (trig_mul_result, trig_add_result, trig_div_result) and reset.
  - Removed dead `fp_exec_cycles_left_reg` signal.
  - Latency impact: MUL +2 cycles, ADD +1 cycle per micro-op (~10-15% trig op increase).
  - All trig paths should close timing under single-cycle 100ns constraints.

### DEF-DIVREM-002: DIV NaN Policy Marks All NaN Inputs Invalid
- Status: Closed (2026-03-02)
- Files: `src/mc68881_pkg.vhd`, `src/mc68881_divrem_unit.vhd`, `src/mc68881_sgl_ops_unit.vhd`,
  `src/mc68881_trig_unit.vhd`, `src/mc68881_top.vhd`, `src/mc68881_alu.vhd`
- Resolution summary:
  - Added `fp80_is_snan`, `fp80_is_qnan`, `fp80_quiet_nan`, `fp80_propagate_nan` to pkg.
  - Top-level exception classifier fires INVALID only for SNaN inputs, not all NaN.
  - Divrem, sgl_ops, trig units use payload-preserving NaN propagation.
  - Two-NaN priority: SNaN over QNaN; same type prefers destination operand.
  - Domain errors (0/0, inf/inf, sqrt(neg), trig(inf)) unchanged: canonical QNaN + INVALID.
  - Removed dead `divrem_flag_invalid` signal from ALU.
  - Added 6 NaN discrimination regression tests to `tb/tb_mc68881_alu.vhd`.

### DEF-CIR-004: Dialog Stuck On Transfer Primitive After FSAVE/FRESTORE/Abort
- Status: Closed for operand-transfer states (2026-11-16); follow-ups open (below)
- Files: `src/mc68881_top.vhd`, `tb/tb_mc68881_cir_interrupt.vhd`
- Problem: `CIR_XFER_SRC`/`CIR_XFER_DST` ignored a new FSAVE/FRESTORE opword and a
  Control CIR write while waiting for operand words (e.g. after a bus error on the
  operand transfer), so the dialog stayed on a transfer primitive.
- Resolution summary:
  - Control CIR write raises one-shot `cir_abort_req` (UM 7.2.2: abort).
  - Both transfer states handle, in priority order: abort -> `CIR_IDLE`; FSAVE ->
    `CIR_SAVE_WAIT`; FRESTORE -> `CIR_RESTORE_FORMAT`; else the original transfer logic.
  - `tb_mc68881_cir_interrupt` covers FSAVE in SRC and DST, control-CIR abort in SRC and
    DST (FP0 unchanged), and null FRESTORE in SRC; each expects the response back to
    `$0900` and a follow-up FMOVE.L round trip to work.
- Open follow-ups (exit: each covered by a test in `tb_mc68881_cir_interrupt`):
  - The interrupted instruction is abandoned, not resumable after FRESTORE.
  - FSAVE/FRESTORE/abort are not handled in other waiting states: decode, condition
    evaluation (`COND_*`), execute, and the 68882 pending-transfer states.
  - AB/XA response-bit semantics for the abort path are not confirmed against hardware.
- Vivado (non-incremental, 50 MHz, 2026-11-17): with the staging XDC block, WNS +0.425 ns, TNS 0, 0 failing
  endpoints (28927). Re-run still needed after the trig divider shift-register change.

### DEF-BUS-001: 8-Bit Port Byte-Lane Access And DSACK A4 (issues #72, #74)
- Status: Closed for the CIR dialog (2026-11-19); register-map overlap tracked below
- Files: `src/mc68881_top.vhd`, `tb/tb_mc68881_cir_dialog.vhd` (TESTS 16, 16A-16D)
- Problem 1 (#74): with `size_n='0'` the host repeated a whole 32-bit value at one address
  for every beat; `a0_in` only fed the DSACK size code, so a real 8-bit host stepping
  through bytes (UM 10.1.3, Fig 10-2) corrupted every CIR transfer.
- Problem 2 (#72b): DSACK took A4 from `a_in(4)`, but the CIR register code is A4..A1, so
  real A4 is `a_in(3)`.  Every CIR operand access on a 32-bit port got a 16-bit DSACK.
- Resolution summary:
  - Byte-lane adapter in `mc68881_top.vhd` (active when `size_n='0'` and `cir_mode_reg='1'`
    for the Table 9-1 CIR codes plus Restore): assembles written bytes per Fig 10-2 and
    gives the core one write carrying the whole item on the final byte; slices the core's
    read word into bytes (driven on all four lanes) and pulses the core read strobe on the
    final byte only.  Item widths: 16-bit CIRs 2 bytes (A0), 32-bit CIRs 4 bytes ({A1,A0}),
    byte/word immediates and destinations 1/2 bytes (memory-format commands only).
  - Latched DSACK A4 is `a_in(3) or a_in(4)` in CIR mode (legacy mode keeps `a_in(4)`).
  - Items stay low-aligned inside the core, as for 32-bit hosts.
- Datasheet map (2026-11-27): generic `datasheet_cir_map_g` (default false) decodes the CIR
  registers at their Table 9-1 codes in CIR mode, with no aliasing: Response 0, Control 1,
  Save 2, Restore 3, Operand 8, Register Select 10, Instruction Address 12, Operand Address 14.
  This removes the Instruction Address 8-bit limitation below when the generic is on.
  Covered by `tb/tb_mc68881_cir_datasheet_map.vhd`: 8-, 16- and 32-bit ports, DSACK, and
  FSAVE/FRESTORE.
  It also covers: the Condition CIR (cpBcc), a Control abort, a Response read clearing
  `cir_response_pending`, and mode switches with non-zero data that leave the core untouched.
- Known deviations with the generic on (each exits when the named plan step lands):
  - Odd halves of 32-bit CIRs ($12/$1A/$1E, codes 9/13/15) decode to nothing on the 32-bit
    port: reads return 0 and writes are dropped.  On 8- and 16-bit ports they fold onto their
    32-bit CIR (Step 7, 2026-11-27).  A 32-bit host always uses the even code, so this is
    left as is.  Repro: generic on, 32-bit port, write the Operand CIR at code 9.
  - A read of Restore (code 3) returns 0, but Table 9-1 makes Restore R/W and FRESTORE reads
    the format word back to verify it (MC68881UM: an invalid word reads back as $02XX).  This already
    happens with the generic off.  It is a protocol feature, not data placement, so Step 7
    does not fix it.  Exit: Restore read-back support (not in the remap plan).
  - 68882 pending-instruction path (`CIR_PENDING_XFER_SRC`): byte/word memory-format
    immediates still get a 4-byte length and a 4-byte item, unlike the main path.  Repro:
    generic on, `fpu_version_g = FPU_68882`, issue FMOVE.B #imm while an instruction is
    executing.  Exit: extend `bl_imm_proc` and the pending primitive length to the pending
    format (`pending_src_fmt_reg`).
- Data placement with the generic on (plan Step 7, 2026-11-27): 16-bit CIRs and word/byte
  immediates left-aligned on the 32-bit port, D31-D16/D15-D0 steering on the 16-bit port,
  extended word 0 sign+exponent in bits 31-16, and byte/word transfer lengths of 1/2.
  Covered by `tb_mc68881_cir_datasheet_map` (DS12-DS14) for 8-, 16- and 32-bit ports, and
  by `tb_mc68881_wrapper_datasheet`.
  - A read of Operand (code 8) outside a transfer returns the legacy `result_hi_reg`, not a
    defined value.  The generic is now kept (2026-11-29), so the legacy decode is not
    removed.  Exit: gate the code-8 read to the transfer states when the generic is on.
  - Register Select (code 10) always reads 0, because `cir_regselect_word` is never
    assigned.  FMOVEM with a dynamic list cannot read it.  Exit: FMOVEM Register Select
    support (not in the remap plan).
- Software (plan Step 8a, 2026-11-29): the `validation/` drivers support both maps through
  `MC68881_DATASHEET_CIR_MAP` (default 0), with mode-switch helpers that work from either
  mode.  Covered in RTL simulation by `tb_mc68881_wrapper_datasheet` W6, and by syntax builds
  of both settings.  Not yet run on hardware.
- Open with the generic off (the default), and open until plan Step 8b flips the default (see
  `docs/plans/2026-11-19-true-cir-register-remap.md`):
  - Response/Save sit at legacy codes 13/12, which alias the upper half of Instruction
    Address, so 8-bit host writes of Instruction Address (12/13) are not supported.
    Operand Address (14/15) is.
  - Peripheral mode (`cir_mode_reg='0'`) and legacy-only codes 16..27/29..31 keep the
    repeat-the-word-per-beat behaviour in 8-bit mode (no byte lanes).
  - 16-bit port still repeats the 32-bit value per beat instead of steering D31-D16/D15-D0
    (fixed with the generic on by Step 7).
- Vivado (non-incremental, 50 MHz, 2026-11-19): first build with the combinational strobe gating met
  timing at only WNS +0.058 ns (the gating's state dependence sat in front of the CIR write-enable
  cone feeding op_sel -> micro_total -> micro_remaining).  With the immediate width registered
  (`bl_imm_n_reg`): WNS +0.260 ns, TNS 0, WHS +0.024 ns, 0 failing endpoints (30333), post-impl
  Slice LUTs 59986, FF 14265, BRAM 10.5.

### DEF-DIVREM-001: DIV/SQRT Underflow Flushes Tiny Results To Zero
- Status: Closed (2026-03-02)
- File: `src/mc68881_divrem_unit.vhd`
- Resolution summary:
  - Implemented IEEE 754 gradual underflow for DIV and SQRT paths.
  - When `exp_res_i <= 0`, mantissa is right-shifted by `1 - exp_res_i` via
    `shift_right_with_sticky` before rounding, preserving precision in the sticky bit.
  - Post-rounding `exp_res_i <= 0` branch now packs subnormal (exp=0, mant=mant_main)
    instead of flushing to zero.
  - Fixed sign-clearing bug in ST_POST_DIV that discarded the correct sign for
    negative underflow results (`div_res_u.sign := '0'` removed).
  - Added DIV subnormal regression test (min_normal / 2.0 → subnormal).

### DEF-PACKED-002: Full Packed-Decimal Default QoR Still Above Release Gate
- Status: Closed (2026-03-02)
- Files: `src/mc68881_packed_decimal_unit.vhd`, `src/mc68881_top.xdc`,
  `project/fpga68881/fpga68881.runs/impl_1/runme.log`,
  `project/fpga68881/fpga68881.runs/impl_1/mc68881_top_utilization_placed.rpt`,
  `project/fpga68881/fpga68881.runs/impl_1/mc68881_top_timing_summary_routed.rpt`
- Resolution summary:
  - Added dedicated packed arithmetic staging in `mc68881_packed_decimal_unit`
    (`AR_ST_IDLE -> AR_ST_WAIT -> AR_ST_COMMIT`) with registered operand/result
    boundaries for `mul_fp80`, `add_sub_fp80`, and `fp80_to_int_trunc`.
  - Split packed encode digit application into distinct subtract and scale
    micro-states to avoid add+mul combinational chaining in one cycle.
  - Added packed-unit multicycle constraints in `mc68881_top.xdc`
    (setup 5 / hold 4) for staged packed helper paths.
  - Functional regressions pass with default full-packed mode:
    `powershell -ExecutionPolicy Bypass -File scripts/run_tests.ps1`.
- Closure evidence:
  - Implementation run closes timing:
    `WNS=4.751ns`, `TNS=0.000ns`, `WHS=0.009ns`, `THS=0.000ns`
    (`.../impl_1/runme.log`, `.../mc68881_top_timing_summary_routed.rpt`).
  - Post-place implementation utilization reports:
    `Slice LUTs = 85354 / 133800 (63.79%)`
    (`.../impl_1/mc68881_top_utilization_placed.rpt`).

### DEF-PACKED-001: Packed-Decimal Conversion Is Limited To Integer-Centric Subset
- Status: Closed (2026-02-28)
- Files: `src/mc68881_top.vhd`, `tb/tb_mc68881_fmove_fmovem.vhd`
- Resolution summary:
  - Full FP80 digit-extraction encoder replaces integer-only fast path:
    unified multiply-and-truncate loop handles all finite values.
  - Full 17-digit FP80 accumulation decoder replaces 9-digit integer path:
    unbounded exponent scaling handles full MC68881 range (+/-9999).
  - OPERR exception wired for invalid BCD nibbles (A-F) via
    `packed96_has_invalid_bcd` and `exc_event_force_invalid_reg`.
  - Round-to-nearest-even (banker's rounding) replaces half-up.
  - `packed_encode_is_inexact` rewritten to mirror new encoder logic.
  - Test coverage added: 1.25 encode/decode round-trip, invalid BCD OPERR,
    round-to-nearest-even for exact-halfway cases (1500 k=1 odd rounds up,
    2500 k=1 even stays), pi k=17 EXC.INEXACT assertion.
  - 17-digit precision-limit inexact detection added: residual check
    after digit extraction catches FP80 values with >17 significant
    decimal digits.
  - Subnormal pre-normalization added: leading mantissa zeros counted
    to correct exp10 estimate, preventing all-zero mantissa for
    subnormal inputs.
  - Dead `decimal_digit_count` function removed.
- Remaining (tracked elsewhere):
  - NaN payload/SNaN distinction: resolved in C2 / DEF-DIVREM-002.

### DEF-TRIG-001: FCOS(-40.75) Sign Check
- Status: Closed (2026-02-15)
- Resolution summary:
  - The recorded failure was due to an incorrect reference expectation.
  - Correct expected value is negative:
    - `cos(-40.75) = x"BFFEFEF297A986C98000"`.
  - DUT result (`x"BFFEFEF297A2A2085F69"`) is same sign and within configured tolerance.
- Follow-up:
  - Keep `tb/tb_mc68881_known_defects.vhd` as a persistent recheck for this vector.

## TODO: Tighten Torture TB Transcendental Tolerances
- Tolerances were tightened after the transcendental accuracy improvement series
  (degree-9 Horner, Cody-Waite, table-assisted ATAN/LOG, TANH via EXP).
- Current tolerances: 1e-5 to 1e-16 depending on operation (trig ~1e-7, LOG ~1e-16).
  Previously 5-20%. Further tightening possible as polynomial precision improves.

## TODO: Torture TB Coverage Gaps
- **Unused golden vectors**: ~8 generated vectors never tested: `TV_ETOXM1_TINY`,
  `TV_ETOXM1_0P01`, `TV_ETOX_0P01`, `TV_LOGN_1P01`, `TV_LOGN_HUGE`, `TV_LOGN_TINY`,
  `TV_LOGNP1_TINY`, `TV_LOGNP1_0P01`. Either add test calls or remove dead constants.
- **Missing operation coverage**: No torture tests for MOD, REM, SCALE, SGLDIV, SGLMUL,
  INT, INTRZ, GETEXP, GETMAN, CMP, TST. Only tested in basic ALU TB sweep, not the
  systematic edge-case/rounding-mode torture framework.
- **Negative zero semantics**: No tests for IEEE-754 sign-of-zero rules (e.g. `x-x` in
  round-minus-inf → `-0`, `(-x)*0 = -0`). Generator preserves negative zero sign but
  no TB vectors exercise it.
- **NaN type discrimination**: `check_result_nan` accepts any NaN encoding without
  distinguishing quiet vs signaling. Domain error results should be verified as QNaN.
- **Generator overflow handling**: `fp80_hex` silently maps overflow to infinity for all
  rounding modes. IEEE-754 says RZ/RM (positive overflow) should produce max finite.
  Affects MUL HUGE*TWO RZ/RM golden vectors (currently tested as +inf).
- **Subnormal reference flush**: `fp80_hex_safe` flushes subnormal results to zero.
  DIV TINY/TWO and MUL TINY*HALF comments should note the reference is flushed to zero.

G) MC68882 Upgrade
------------------
Target: Add MC68882 mode via `fpu_version_g` generic (FPU_68881 default, FPU_68882 optional).

[x] G1. Package: add `fpu_version_t` type, 68882 frame constants, helper functions, new CIR states.
    - `fpu_version_t` enum (FPU_68881, FPU_68882) in mc68881_pkg.
    - Frame constants: IDLE_FW_82=$0038/14W, BUSY_FW_82=$00D4/53W.
    - 8 helper functions: frame_idle_fw/busy_fw/idle_words/busy_words(ver),
      is_valid_idle_fw/busy_fw(fw), idle_words_for_fw/busy_words_for_fw(fw).
    - 4 new CIR states: CIR_PENDING_DECODE, CIR_PENDING_XFER_SRC, _WAIT, _WAIT2.

[x] G2. Top-level: add `fpu_version_g` generic, version-resolved local constants.
    - Entity generic `fpu_version_g : fpu_version_t := FPU_68881`.
    - Architecture constants VER_FRAME_IDLE_FW/BUSY_FW/IDLE_WORDS/BUSY_WORDS.
    - Widened signal ranges: cir_xfer_word_idx 0..52, cir_xfer_word_count 0..53.
    - 15 pending instruction pipeline signals (pending_valid/opword/command/operand_staging/...).

[x] G3. FSAVE: version-aware frame format output.
    - CIR_SAVE_WAIT uses VER_FRAME_* constants.
    - SAVE_FRAME data mux: 8 extra words (idle 6-13, busy 45-52) for pending pipeline state.
    - Idle words 6-13 multiplex between pending state (68882 idle) and operand data (busy).

[x] G4. FRESTORE: cross-compatible format acceptance.
    - Accepts both 68881 ($0018/$00B4) and 68882 ($0038/$00D4) format words via is_valid_*_fw().
    - Restore commit check widened to accept both busy word counts.
    - Extra 68882 words (idle 6-13, busy 45-52) restore pending pipeline state.
    - Null restore clears pending_valid_reg.

[x] G5. Pending instruction pipeline (68882 mode only).
    - CIR_EXECUTE: accept new cpGEN while ALU busy (gated on fpu_version_g = FPU_68882).
    - CIR_PENDING_DECODE/XFER_SRC/WAIT/WAIT2: mirror normal CIR flow for pending operands.
    - CIR_EXECUTE_DONE: auto-launch pending instruction via pending_launch_reg pulse.
    - bus_frame_proc: pending_launch_reg handler mirrors cir_launch_alu operand loading.
    - alu_control_proc: pending_launch_reg dispatch, FPIAR capture, cycle counting.
    - Response primitive: CIR_EXECUTE returns NULL (not BUSY) when pending slot empty in 68882.
    - was_pending_launch_reg + launch_dst_reg_idx_reg for correct writeback routing.

[ ] G6. New testbench: tb_mc68882_fsave.vhd.
    - 9 frame format tests (null/idle/busy save, idle/busy round-trip, cross-compat, invalid).
    - 10 pending pipeline tests (back-to-back, handoff, full queue, exception, FSAVE preempt).

[ ] G7. Update test runner: add tb_mc68882_fsave.vhd to scripts/run_tests.ps1.

[x] G8. (Nice-to-have) Clock speed target 50 MHz.
    - XDC constraint set to 20.0ns (50 MHz). Timing met post-route physopt (WNS=+0.000ns).
    - Multi-cycle path constraints added for format conversion paths (operand→result MCP=14,
      fp_reg_file→result_hi/lo MCP=2, operand→fp_reg_file MCP=3, operand→exc_event_result MCP=3,
      simple_*→result MCP=3, cir_dst_reg_idx→result MCP=2, fpcr→exc_event_force MCP=2,
      fp_reg_file→cir_operand_staging MCP=2).
    - Sequential FP units (mul/add/div) in trig and ALU eliminate combinational FP MCPs.
    - No alu_latency changes required — existing values absorb extra hold cycles.

[ ] G9. 50 MHz timing margin: pipeline log_unbiased_exp → mul_a_reg path.
    - Tightest path at 50 MHz: log_unbiased_exp_reg → mul_a_reg (39.9ns, MCP=2, 0.000ns slack).
    - 50 logic levels, 60% route-dominated. fp80_from_int(log_unbiased_exp_reg) conversion.
    - Options: (a) register the fp80_from_int output in an intermediate pipeline stage,
      (b) Vivado placement constraints (pblock) to keep trig_inst compact,
      (c) bump MCP to 3 if RTL can guarantee 3-cycle separation (currently 2-cycle via
      ST_LOG_GETEXP_HOLD).

## Implementation Snapshot (2026-03-18, Graphics + Toolchain + FMOVECR)
- Milestone:
  - **GCC cross-compiler toolchain** — m68k-elf-gcc 14.2.0 with `--with-cpu=68000`
    producing clean 68000 + 68881 code. Hardware `FSIN` verified: `sin(1.0) = 0.841471`.
  - **Undocumented FMOVECR constants** — 10 undocumented ROM entries (offsets 0x01-0x0A)
    added from WinUAE (Toni Wilen, verified against real 68881/68882 silicon), plus
    undocumented default for offsets 0x10-0x2F. Testbench extended to 36 constants.
  - **BIOS S-record loader fix** — drains termination record line to prevent trailing
    bytes appearing as invalid command.
  - LUT increase of ~1.2K from previous snapshot (61.6K → 62.8K) due to expanded
    FMOVECR ROM table (64 entries vs 22) and graphics framebuffer support.
  - Timing still met at 33 MHz with +0.045ns slack.
- Run data (non-incremental synthesis + implementation):
  - Utilization (post-place): `Slice LUTs = 62834 / 133800 (46.96%)`
  - DSPs: 34 / 740 (4.59%)
  - Registers: 13661 / 267600 (5.11%)
  - BRAM: 8 tiles / 365 (2.19%)
  - Timing: `WNS=+0.045ns`, `TNS=0.000ns`, `WHS=+0.035ns`, `THS=0.000ns`
  - 349/349 GHDL regression tests passing.

## Implementation Snapshot (2026-03-07, Timing Hardening)
- Milestone:
  - **33 MHz timing hardened** — WNS improved from +0.026ns to +0.265ns (+10× margin).
  - Packed decimal encode pipeline split into 3 stages: exponent extraction →
    DSP multiply (bin_exp × 77, pipelined input) → scale computation.
    Resolves DPIP-1 methodology warning and eliminates packed decimal from top 10 paths.
  - MCP=2 added for fp_reg_file_reg → MOVE REG_TO_MEM exception destinations
    (force_inexact, force_overflow, force_underflow, exc_event_result, exc_event_opa).
  - Phase 4 torture tests: 51 new tests (349 total) covering domain boundaries,
    domain errors, EXP boundary, cross-function consistency, inverse round-trips,
    monotonicity, ETOXM1/LOGNP1 small args, back-to-back ops, SINH/COSH identity.
  - LUT reduction from 64.6K to 61.6K (-3K) due to DSP pipelining optimizations
    and timing-driven placement improvements.
- Run data (non-incremental synthesis + implementation):
  - Utilization (post-place): `Slice LUTs = 61606 / 133800 (46.04%)`
  - DSPs: 33 / 740 (4.46%)
  - Registers: 13639 / 267600 (5.10%)
  - BRAM: 8 tiles / 365 (2.19%)
  - Timing: `WNS=+0.265ns`, `TNS=0.000ns`, `WHS=+0.025ns`, `THS=0.000ns`
  - 349/349 GHDL regression tests passing.
  - Power: 0.329W total (0.190W dynamic, 0.139W static).

## Implementation Snapshot (2026-03-07, 33 MHz Timing Closure)
- Milestone:
  - **33 MHz timing closure achieved** (WNS = +0.026ns, WHS = +0.044ns).
  - Clock target raised from 10 MHz (100ns) to 33 MHz (30.303ns) — 3.3× speedup.
  - Transcendental accuracy improvements: degree-9 Horner polynomial, BRAM
    coefficient ROM (5 sets × 10 coeffs), table-assisted ATAN/LOG range reduction,
    Cody-Waite argument reduction (trig/EXP), TANH via EXP pipeline.
  - Accuracy: 30–55 bits across transcendental ops (previously 5–20 bits).
  - Multi-cycle path constraints added for: operand staging → operand_reg (MCP=3),
    operand_reg → MOVE destinations (MCP=2), move_cfg_decoded_reg → MOVE
    destinations (MCP=2), log_unbiased_exp_reg → mul_a/log_exp_term (MCP=2),
    a_reg → log/x_reg (MCP=7), simple ops (MCP=2), packed int_trunc (MCP=4).
  - RTL hold states: ST_LOG_GETEXP_HOLD (trig LOG exponent conversion),
    CIR_XFER_SRC_WAIT (operand staging format conversion).
  - LUT increase from 52K to 65K due to BRAM coefficient ROM control logic,
    table-assisted reduction tables, and extended polynomial evaluation.
- Run data (non-incremental synthesis + implementation):
  - Utilization (post-place): `Slice LUTs = 64583 / 133800 (48.27%)`
  - DSPs: 33 / 740 (4.46%)
  - Registers: 13418 / 267600 (5.01%)
  - BRAM: 8 tiles / 365 (2.19%)
  - Timing: `WNS=+0.026ns`, `TNS=0.000ns`, `WHS=+0.033ns`, `THS=0.000ns`
  - 298/298 GHDL regression tests passing.

## Implementation Snapshot (2026-03-05, Phase 5)
- Milestone:
  - CIR Phase 5 complete (timing/cycle tests and regression matrix closure).
  - 19 new tests (T47-T65) added to `tb/tb_mc68881_cir_dialog.vhd`: protocol ordering
    verification, primitive progression, violation scenarios, cycle-overhead bounds,
    and CIR access timing assertions.
  - All S7 exit criteria met. No RTL changes (verification-only phase).
  - Measured cycle overheads: cpGEN FADD=58cy, cpCond=10cy, cpSAVE Idle=27cy,
    cpRESTORE Idle=24cy, CIR DSACK=3cy, save stream=21cy (7 reads), operand turnaround=24cy.
- Run data: No RTL changes; Phase 4 synthesis/timing numbers remain current.
  - Utilization: `Slice LUTs = 52361 / 133800 (39.13%)`
  - Timing: `WNS=16.631ns`, `TNS=0.000ns`

## Implementation Snapshot (2026-03-05, Phase 4)
- Milestone:
  - CIR Phase 4 complete (exception dialog paths, FPIAR capture).
  - Tree-based CLZ optimization: replaced all sequential 64-iteration CLZ loops
    (fgetexp_fp80, fgetman_fp80, fgetexp_unbiased_int, packed-decimal encoder/decoder,
    addsub count_leading_zeros) with a shared `clz()` function in mc68881_pkg using
    binary-halving tree structure. Reduces synthesis from ~64-125 cascaded priority
    encoder stages to ~6-11 LUT levels.
  - Critical path moved from trig CLZ (682 logic levels, 399.9ns) to packed-decimal
    scaling path (112 logic levels, 83.3ns) — a fundamentally different bottleneck.
  - LUT usage dropped ~10 percentage points (49% → 39%) due to elimination of
    cascaded mux chains from sequential CLZ synthesis.
  - New worst path: `cir_operand_staging_reg[12]` → `operand_reg_reg[1][76]`
    (packed-decimal-to-FP80 conversion via scale_fp80_by_pow10).
  - Effective Fmax: ~12 MHz (up from ~10 MHz practical limit in Phase 3).
- Run data (non-incremental synthesis + implementation):
  - Utilization (post-place): `Slice LUTs = 52361 / 133800 (39.13%)`
  - DSPs: 33 / 740 (4.46%)
  - Registers: 13131 / 267600 (4.91%)
  - BRAM: 5 tiles / 365 (1.37%)
  - Timing: `WNS=16.631ns`, `TNS=0.000ns`
  - WNS improvement of +7.9 ns from Phase 3 (+8.700 → +16.631); 83% slack margin.

## Implementation Snapshot (2026-03-04, Phase 3)
- Milestone:
  - CIR Phase 3 complete (FSAVE/FRESTORE with Null/Idle/Busy frames).
  - Full save/restore hierarchy: ALU (5 words) → trig (11 words) → divrem (6 words) →
    modrem_post (4 words) = 26 sub-unit words, plus 12 header/operand words, 3 packed,
    4 padding = 45 total Busy frame words.
  - Fixed d_out_reg race condition and operand read edge-detection bugs.
  - LUT usage decreased ~200 LUTs from Phase 2 (64,865 → 64,641) despite added logic,
    likely due to dead code removal and signal cleanup.
- Run data (non-incremental synthesis + implementation):
  - Utilization (post-place): `Slice LUTs = 64641 / 133800 (48.31%)`
  - DSPs: 33 / 740 (4.46%)
  - Registers: 13096 / 267600 (4.89%)
  - BRAM: 5 tiles / 365 (1.37%)
  - Timing: `WNS=8.700ns`, `TNS=0.000ns`
  - WNS regression of ~1.2 ns from Phase 2 (+9.875 → +8.700); still 87% slack margin.

## Implementation Snapshot (2026-03-04, Phase 2)
- Milestone:
  - CIR Phase 2 complete (conditional dialog paths: FBcc/FDBcc/FScc/FTRAPcc/FNOP).
  - Unified dispatch refactor (eff_op_class/eff_op_sel) reduced LUT count vs Phase 1.
  - Net LUT reduction of ~1,700 LUTs from Phase 1 snapshot (66,572 → 64,865).
- Run data (non-incremental synthesis + implementation):
  - Utilization (post-place): `Slice LUTs = 64865 / 133800 (48.48%)`
  - DSPs: 33 / 740 (4.46%)
  - Registers: 11908 / 267600 (4.45%)
  - BRAM: 5 tiles / 365 (1.37%)
  - Timing: `WNS=9.875ns`, `TNS=0.000ns`
  - WNS regression of ~1.5 ns from Phase 1 (+11.404 → +9.875); still 90% slack margin.

## Implementation Snapshot (2026-03-04, Phase 1)
- Milestone:
  - CIR Phase 1 complete (dialog FSM, reg-to-reg, memory transfers).
  - 8-phase LUT reduction applied: divider elimination, fintrz/fgetman de-duplication,
    compare_fp80 consolidation, carry-propagation serialization, selective ALU dispatch,
    format converter sharing.
  - LUT reductions offset CIR additions: net +565 LUTs vs pre-CIR baseline (66,007).
  - Timing dramatically improved: WNS from +0.404 ns to +11.404 ns (+11 ns gain)
    due to carry-propagation serialization breaking worst combinational paths.
  - CIR was initially gatable (`ENABLE_CIR_g`); later replaced by a runtime
    register (address 13 bit 0) and the generic was removed.
- Run data (non-incremental synthesis + implementation):
  - Utilization (post-place): `Slice LUTs = 66572 / 133800 (49.75%)`
  - DSPs: 33 / 740 (4.46%)
  - Registers: 11903 / 267600 (4.45%)
  - BRAM: 5 tiles / 365 (1.37%)
  - Timing: `WNS=11.404ns`, `TNS=0.000ns`, `WHS=0.010ns`, `THS=0.000ns`
  - DRC: 0 errors, warnings only (unconstrained I/O, DSP pipelining — pre-existing)
- LUT reduction breakdown:
  - Phase 1 (packed divider → bit index): ~1,000 LUTs
  - Phase 2 (fintrz de-dup): ~800 LUTs
  - Phase 3 (fgetman de-dup): ~400 LUTs
  - Phase 4 (compare_fp80 consolidation): ~1,500 LUTs
  - Phase 5 (ST_ENC_KROUND serialization): ~2,400 LUTs
  - Phase 6 (ST_ENC_POSTROUND serialization): ~1,200 LUTs
  - Phase 7 (ALU selective dispatch): ~600 LUTs
  - Phase 8 (format converter sharing): ~800 LUTs

## Implementation Snapshot (2026-03-03)
- Milestone:
  - Post-synth LUT usage at 44% after DEF-LUT-001 + DEF-LUT-002 + review fixes
    (NaN/infinity early-exit in sequential FP units allows dead-code pruning).
  - DSP usage reduced from 65 to 33 via FP unit sharing and sync reset DSP packing.
  - Design now fits on smaller FPGAs: Artix-7 100T, Zynq UltraScale+ ZU3EG,
    Cyclone V 5CEBA7.
- Run data (non-incremental synthesis):
  - Utilization (post-synth): `Slice LUTs = 59304 / 134600 (44.06%)`
  - DSPs: 33 / 740 (4.46%)
  - Registers: 11736 / 269200 (4.36%)
  - BRAM: 5 tiles / 365 (1.37%)

## Implementation Snapshot (2026-02-23)
- Milestone:
  - Routed timing met and post-implementation LUT usage is under 50%.
- Run data (non-incremental batch flow via `scripts/run_impl.tcl`):
  - Timing: `WNS=1.356ns`, `TNS=0.000ns`, `WHS=0.026ns`, `THS=0.000ns`
    (`reports/timing_summary.rpt`).
  - Utilization (post-impl): `Slice LUTs = 66523 / 134600 (49.42%)`
    (`reports/post_impl_util.rpt`).
  - Utilization (post-synth): `Slice LUTs = 69364 / 134600 (51.53%)`
    (`reports/post_synth_util.rpt`).
- Reproducibility:
  - Fresh clean run started 2026-02-23 11:27 and completed 12:08
    (`vivado -mode batch -source scripts/run_impl.tcl`).
  - Reproduced the same routed timing/utilization metrics above.
- RTL timing-focused structural changes in this iteration:
  - Added staged exponent metadata path in `src/mc68881_trig_unit.vhd`
    (`log_unbiased_exp_reg`, `log_exp_term_zero_reg`) and moved FP80 exponent
    conversion/scaling to follow-up states (`ST_LOG_GETEXP_POST`,
    `ST_LOGNP1_GETEXP_POST`) to shorten the `log_exp_term_reg` cone.

## CIR Coprocessor Interface Closure

# CIR Coprocessor Interface Closure Checklist

Reference: `docs/MC68881UM.pdf` coprocessor interface chapter, especially instruction dialogs.

Purpose: track closure from current memory-mapped host protocol to MC68881-style coprocessor dialog behavior.

Legend:
- `[ ]` Not started
- `[~]` In progress
- `[x]` Done

## Current Baseline (2026-02-15)
- Current top-level host contract is register-mapped (`OPSEL` + operand/result/status regs), not primitive-dialog driven.
- `FNOP`/`FSAVE`/`FRESTORE` decode + class routing exist, but program/system control behavior is placeholder.
- DSACK timing and address-space decode are implemented and tested.

## Mapping to Existing Plan Checklist

### A) Design Quality
- `[x]` S7-A1. Add typed primitive model for CIR transactions.
  - Map: `A6` (central opcode metadata), `A7` (typed decode records).
  - Done: `cir_state_t` FSM enum, `cir_cmd_type_t` command type, CIR address constants,
    and helper functions added to `mc68881_pkg.vhd`.
- `[~]` S7-A2. Add opcode-class metadata hooks for CIR dialog kind.
  - Map: `A5` (explicit operation classes), `A6`.
  - Deferred: OpWord[8:6] dispatch is functional; metadata field not required for correctness.

### B) Functional Completeness
- `[x]` S7-B1. Program-control dialog implementation (`FBcc/FDBcc/FScc/FNOP`).
  - Map: `B6`.
  - Done: CIR conditional dialog path for cpCond/cpBcc complete.
  - Done: CIR FSM naturally ignores OpWord writes when not in CIR_IDLE (flags auto-cleared).
  - Verified by Tests 47, 49, 50, 56 in `tb/tb_mc68881_cir_dialog.vhd`.
- `[x]` S7-B2. System-control dialog implementation (`FTRAPcc/FSAVE/FRESTORE`).
  - Map: `B7`.
  - Done: cpSAVE/cpRESTORE dialog with Null/Idle/Busy frame support.
  - Done: 45-word Busy frame with full sub-unit save/restore hierarchy.
  - Done: FRESTORE commit, Null reset, invalid format word exception.
- `[x]` S7-B3. Command/condition/response protocol ordering rules.
  - Map: `B6`, `B7`.
  - Done: Instruction-boundary sequencing verified. CIR FSM gating prevents overlapping
    dialogs (OpWord writes ignored when FSM not in CIR_IDLE). Protocol violation flag
    (STATUS bit 5) and response_pending lifecycle (STATUS bit 4) confirmed.
  - Verified by Tests 47-50 in `tb/tb_mc68881_cir_dialog.vhd`.

### C) Exceptions and Architectural Side Effects
- `[x]` S7-C1. Pre- vs mid-instruction exception dialog behavior.
  - Map: `C3`, `C5`.
  - Done: Pre-instruction exception (BSUN, invalid format word) and post-instruction
    exception (DZ, OVERFLOW, INVALID/SNAN) dialog paths implemented with correct
    response primitive encoding and ack sequencing.
  - Tests: T40 (BSUN trap), T41 (FDIV/0 post-instruction), T42 (DZ without enable),
    T44 (BSUN without enable), T45 (OVERFLOW post-instruction), T46 (exception priority).
- `[x]` S7-C2. BSUN conditional exception behavior in conditional dialogs.
  - Map: `C2`, `C3`, `C4`.
  - Done: BSUN trap delivery with FPCR enable (T40), BSUN without FPCR enable sets
    FPSR but no trap dialog (T44). Full trap-delivery/ack sequencing verified.
- `[x]` S7-C3. FPIAR update semantics tied to dialog phase.
  - Map: `C5`, `C4`.
  - Done: FPIAR capture from CIR_ADDR_INSTADDR verified (T43).
- `[x]` S7-C4. Format exception handling for FSAVE/FRESTORE.
  - Map: `C3`, `C4`.
  - Done: Invalid format word raises Pre-Instruction Exception (vector $0E).
  - Done: Test 36 verifies exception response for invalid format word $DEAD.

### D) Verification and Coverage
- `[x]` S7-D1. Add dedicated coprocessor-dialog protocol TB.
  - Map: `D1`, `D5`.
  - Done: Primitive progression verified for cpGEN reg-to-reg, cpGEN mem-source,
    cpCond, cpBcc-W, cpSAVE/cpRESTORE in Tests 51-55 (`tb/tb_mc68881_cir_dialog.vhd`).
- `[x]` S7-D2. Add protocol-violation TB scenarios.
  - Map: `D1`, `D5`.
  - Done: Protocol violation scenarios verified in Tests 56-58 (double OpWord,
    FRESTORE without format, condition write to cpGEN) in `tb/tb_mc68881_cir_dialog.vhd`.
- `[x]` S7-D3. Add context-switch dialog TB with format-word/state-frame matrix.
  - Map: `D1`, `D5`, `D6`.
  - Done: Tests 32-39 in `tb/tb_mc68881_cir_dialog.vhd` cover Null/Idle/Busy
    FSAVE, FRESTORE Null reset, FRESTORE Idle/Busy round-trip, invalid format
    word exception, and full save→restore→save data integrity verification.
- `[x]` S7-D4. Extend top-level exception-path checks for CIR dialogs.
  - Map: `D1`, `C3`, `C5`.
  - Done: Tests 40-46 in `tb/tb_mc68881_cir_dialog.vhd` verify EXC/AEXC/FPIAR side
    effects for BSUN, DZ, OVERFLOW, INVALID exception dialog paths, including
    priority ordering and enable/disable gating.
- `[x]` S7-D5. Add cycle-overhead checks for dialog startup/termination.
  - Map: `D4`, `E4`.
  - Done: Cycle-overhead bounds verified in Tests 59-62 (cpGEN FADD=58cy <=200,
    cpCond=10cy <=50, cpSAVE Idle=27cy <=100, cpRESTORE Idle=24cy <=100)
    in `tb/tb_mc68881_cir_dialog.vhd`.

### E) Bus Interface and Timing
- `[x]` S7-E1. Preserve DSACK/addressing correctness while adding CIR semantics.
  - Map: `E1`, `E2`, `E3`.
  - Done: All existing DSACK tests remain green through Phase 4.
  - Multi-beat DSACK cycling tests (16-bit x2, 8-bit x4) verify repeated handshake
    sequencing and data integrity across narrow bus transfers (`tb/tb_mc68881_top.vhd`).
- `[x]` S7-E2. Add CIR-specific access timing checks.
  - Map: `E1`, `D4`.
  - Done: CIR access timing verified in Tests 63-65 (DSACK latency=3cy <=10,
    save stream=21cy <=50, operand turnaround=24cy <=200) in `tb/tb_mc68881_cir_dialog.vhd`.

## Incremental Implementation Plan (Recommended Order)
- `[x]` Phase 1: Define CIR primitive types + internal dialog state machine skeleton.
  - Done: CIR types/constants/helpers in `mc68881_pkg.vhd`, dialog FSM skeleton
    in `mc68881_top.vhd`, cpGEN reg-to-reg path through ALU, memory-source and
    memory-destination transfers with E2E tests. Edge-detect operand writes,
    command flag re-trigger fix, CMP/TST writeback gating.
- `[x]` Phase 2: Implement conditional dialog path (`FNOP/FScc` first), then `FBcc/FDBcc/FTRAPcc`.
  - Done: CIR conditional dialog path for cpCond (FScc/FDBcc/FTRAPcc) and cpBcc
    (FBcc/FNOP) instruction types. Condition evaluation routed through existing
    `alu_control_proc` OP_CLASS_PROG_CTRL dispatch via unified `eff_op_class`/
    `eff_op_sel` refactor (Option C). CIR_COND_EVAL state with
    `cir_condition_written` flag gates entry until both OpWord and Condition CIR
    writes complete. `cond_selector` variable in OP_CLASS_PROG_CTRL reads
    `cir_condition_reg` directly for CIR path (avoids same-clock-edge timing
    issue with `operand_reg`). Fixed double exc_classification bug where
    `exc_event_valid_reg` from CIR ARITH valid handler overwrote correct FPSR CC.
    E2E tests: FNOP, FBcc taken/not-taken, FScc true/false, BSUN via CIR (6 tests).
- `[x]` Phase 3: Implement FSAVE/FRESTORE format-word and state-frame flow.
  - Done: cpSAVE/cpRESTORE CIR dialog FSM (CIR_SAVE_WAIT/FORMAT/FRAME,
    CIR_RESTORE_FORMAT/FRAME) with Null, Idle, and Busy frame support.
  - Done: 45-word Busy frame layout (6 header + 6 operand + 26 ALU/sub-unit +
    3 packed + 4 padding) with full save/restore hierarchy wiring through
    ALU → trig → divrem → modrem_post.
  - Done: FRESTORE commit restores FPSR and operands from captured frame data;
    Null FRESTORE resets FPU to power-on state; invalid format word raises
    Pre-Instruction Exception.
  - Done: Fixed d_out_reg race condition (sync_read latch gated on DSACK_IDLE,
    extended to CIR_SAVE_FRAME) and added cir_operand_read_prev edge-detect.
  - Tests: 8 new E2E tests (32-39) covering Null/Idle/Busy FSAVE, FRESTORE
    Null reset, FRESTORE Idle/Busy round-trip, invalid format word exception,
    and full save→restore→save data integrity verification.
- `[x]` Phase 4: Wire full exception dialog paths (pre/mid/BSUN/format) and FPIAR capture points.
  - Done: Exception dialog paths (pre-instruction, mid-instruction, BSUN, format error),
    FPIAR capture from CIR_ADDR_INSTADDR, exception priority (INVALID > DIVZERO).
  - Done: Tree-based CLZ optimization — replaced 5 sequential 64-iteration CLZ loops
    with shared `clz()` function using binary-halving tree (O(log N) logic depth).
    Critical path dropped from 682 logic levels to 112; WNS recovered from +0.612ns
    to +16.631ns; LUTs dropped from 49% to 39%.
  - Tests: 46 CIR dialog tests (tb_mc68881_cir_dialog), full ALU regression,
    known defects regression — all passing.
- `[x]` Phase 5: Close timing/cycle tests and regression matrix.
  - Done: 19 new tests (T47-T65) in `tb/tb_mc68881_cir_dialog.vhd`.
  - Protocol ordering (T47-T50), primitive progression (T51-T55),
    violation scenarios (T56-T58), cycle overhead (T59-T62), CIR timing (T63-T65).
  - All 65 CIR dialog tests passing, full GHDL regression green.

## Exit Criteria
- `[x]` All S7-B*, S7-C*, S7-D* items marked done.
  - S7-A2 deferred (OpWord[8:6] dispatch sufficient). All other items closed.
- `[x]` `B7` in this checklist can move to `[x]`.
- `[x]` No open CIR protocol-related defects in this checklist.
- `[x]` `scripts/run_tests.ps1` passes with new dialog testbenches enabled in CI/pre-push analyze lists.
