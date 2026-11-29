library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.mc68881_pkg.all;

-- MC68881 command word note:
-- bits[12:10] are dual-use per Motorola encoding.
--   bit14=0 → memory source → bits[12:10] = source data format
--   bit14=1 → register source → bits[12:10] = FP register index

entity mc68881_top is
  generic (
    -- `true`: full packed-decimal conversion path.
    -- `false`: synthesis-safe packed-decimal fallback for debug/triage builds.
    packed_decimal_full_g : boolean := true;
    -- `true`: MC68040 hardware subset (11 ALU ops, no trig/sglops/modrem/getexp/getman).
    -- `false`: full MC68881 (37 ALU ops + 10 control/move).
    fpu_lite_g : boolean := false;
    -- FPU version: FPU_68881 (default) or FPU_68882.
    -- Selects FSAVE frame format and enables pending instruction pipeline.
    fpu_version_g : fpu_version_t := FPU_68881;
    -- `true`: in CIR mode decode exactly the MC68881UM Table 9-1 register
    -- map on a_in(3 downto 0) = A4..A1 (Response 0, Control 1, Save 2,
    -- Restore 3, Operation word 4, Command 5, Condition 7, Operand 8,
    -- Register select 10, Instruction address 12, Operand address 14); no
    -- legacy peripheral register is reachable and a write to the Response
    -- CIR selects peripheral mode.  `false`: historical overlapping map
    -- (Response 13, Save 12, Restore 28, legacy registers visible).
    datasheet_cir_map_g : boolean := false
  );
  port (
    -- Bus interface
    -- a_in carries the register-select address (A4-A1, matching Table 9-1;
    -- A0 is not part of register selection and is intentionally not present
    -- here). a0_in below is the real hardware A0 pin, used only to help
    -- select the system data bus port size.
    a_in    : in  std_logic_vector(4 downto 0);
    d_in    : in  std_logic_vector(31 downto 0);
    d_out   : out std_logic_vector(31 downto 0);
    -- Active-low SIZE pin; combined with a0_in to select the 8/16/32-bit
    -- port size (Table 9-2). Normally hardwired on the motherboard.
    size_n  : in  std_logic;
    a0_in   : in  std_logic;
    as_n    : in  std_logic; -- active low
    cs_n    : in  std_logic; -- active low
    rw      : in  std_logic; -- high=read, low=write
    ds_n    : in  std_logic; -- active low
    dsack0_n: out std_logic;
    dsack1_n: out std_logic;
    reset_n : in  std_logic;
    clk     : in  std_logic;
    sense_n      : inout std_logic;
    status_valid : out std_logic   -- '1' when result is ready (for interrupt generation)
  );
end entity mc68881_top;

architecture rtl of mc68881_top is
  -- Version-resolved FSAVE frame constants (elaboration-time, zero runtime cost).
  constant VER_FRAME_IDLE_FW    : std_logic_vector(15 downto 0) := frame_idle_fw(fpu_version_g);
  constant VER_FRAME_BUSY_FW    : std_logic_vector(15 downto 0) := frame_busy_fw(fpu_version_g);
  constant VER_FRAME_IDLE_WORDS : natural := frame_idle_words(fpu_version_g);
  constant VER_FRAME_BUSY_WORDS : natural := frame_busy_words(fpu_version_g);

  -- Two-slot operand buffer (A/B) used by bus writes before ALU launch.
  type reg_array_t is array (0 to 1) of fp80_t;
  type reg_hi16_array_t is array (0 to 1) of std_logic_vector(15 downto 0);

  signal op_sel_reg    : fpu_op_t := FPU_OP_NOP;
  signal operand_reg   : reg_array_t := (others => (others => '0'));
  signal operand_hi16_reg : reg_hi16_array_t := (others => (others => '0'));
  signal result    : fp80_t := (others => '0');
  signal aux_result : fp80_t := (others => '0');
  signal result_lo_reg : std_logic_vector(FP80_RESULT_LO_WIDTH-1 downto 0) := (others => '0');
  signal result_hi_reg : std_logic_vector(FP80_RESULT_HI_WIDTH-1 downto 0) := (others => '0');
  signal result_ex_reg : std_logic_vector(FP80_RESULT_EX_WIDTH-1 downto 0) := (others => '0');
  signal result_ex_hi_reg : std_logic_vector(15 downto 0) := (others => '0');
  signal aux_result_lo_reg : std_logic_vector(FP80_RESULT_LO_WIDTH-1 downto 0) := (others => '0');
  signal aux_result_hi_reg : std_logic_vector(FP80_RESULT_HI_WIDTH-1 downto 0) := (others => '0');
  signal aux_result_ex_reg : std_logic_vector(FP80_RESULT_EX_WIDTH-1 downto 0) := (others => '0');
  signal aux_result_ex_hi_reg : std_logic_vector(15 downto 0) := (others => '0');
  signal valid     : std_logic := '0';
  signal aux_valid : std_logic := '0';
  signal quotient_valid : std_logic := '0';
  signal quotient_byte : std_logic_vector(7 downto 0) := (others => '0');
  signal busy      : std_logic := '0';
  signal alu_flag_divzero : std_logic := '0';
  signal op_start_reg  : std_logic := '0';
  signal status_valid_reg : std_logic := '0';
  signal status_busy_reg  : std_logic := '0';
  signal status_frame_valid_reg : std_logic := '0';
  signal status_frame_busy_reg  : std_logic := '0';
  signal fpcr_reg  : std_logic_vector(31 downto 0) := (others => '0');
  signal fpsr_reg  : std_logic_vector(31 downto 0) := (others => '0');
  signal fpiar_reg : std_logic_vector(31 downto 0) := (others => '0');
  signal move_cfg_reg : std_logic_vector(31 downto 0) := (others => '0');
  signal move_cfg_decoded_reg : move_cfg_t := move_cfg_default;
  signal round_mode : fp_round_mode_t := FP_RND_NEAREST;
  signal round_prec : fp_round_prec_t := FP_PREC_EXTENDED;

  -- Shared format converters (de-duplicated from FMOVE + CIR paths)
  signal conv_fp_src : fp80_t := (others => '0');
  signal conv_single_out : std_logic_vector(31 downto 0);
  signal conv_double_out : std_logic_vector(63 downto 0);
  signal src_kind_reg : fpu_src_kind_t := FPU_SRC_FPM;
  signal ea_mode_reg  : ea_mode_t := EA_MODE_DN_AN;
  signal cycle_case_reg : ea_cycle_case_t := EA_CYCLE_BEST;
  signal mc68020_src_reg : std_logic := '0';
  signal mc68020_dst_reg : std_logic := '0';
  signal packed_dynamic_k_reg : std_logic := '0';

  signal dsack0_i  : std_logic := '1';
  signal dsack1_i  : std_logic := '1';

  -- Pin-level bus strobes (every bus cycle, including each byte beat of an
  -- 8-bit access).  Used for DSACK timing and the read data path.
  signal bus_write_pin : std_logic;
  signal bus_read_pin  : std_logic;
  -- Core-visible strobes.  Identical to the pin-level strobes except in 8-bit
  -- CIR mode, where they pulse only on the final byte of an item so register
  -- side effects fire once per item rather than once per byte.
  signal bus_write : std_logic;
  signal bus_read  : std_logic;
  signal start_access : std_logic;
  signal addr      : unsigned(4 downto 0);
  -- Register code after the 8-bit byte-lane fold, before the datasheet map
  -- translation (ds_translate) produces addr.
  signal addr_pin  : unsigned(4 downto 0);
  -- '1' while the Table 9-1 decode is in force (datasheet_cir_map_g and
  -- CIR mode).  addr then only ever carries a CIR handler code or ADDR_INT_*.
  signal ds_decode : std_logic;
  -- Decode-side view of cir_mode_reg, frozen for the length of a bus cycle
  -- (datasheet_cir_map_g only).  The mode-switch write changes cir_mode_reg
  -- while bus_write is still high; without the freeze the rest of that cycle
  -- would be decoded under the other map (a write to code 0 becoming a legacy
  -- OPSEL launch, or an 8-bit return write folding onto Instruction Address).
  signal cir_mode_dec      : std_logic;
  signal cir_mode_hold_reg : std_logic := '1';
  -- Operand Address CIR (Table 9-1, $1C, R/W).  Only decoded when
  -- datasheet_cir_map_g selects the Table 9-1 map.
  signal cir_opaddr_reg : std_logic_vector(31 downto 0) := (others => '0');
  -- Core-visible write data (assembled item in 8-bit CIR mode).
  signal d_in_i    : std_logic_vector(31 downto 0);

  -- 8-bit port byte-lane adapter (MC68881UM 10.1.3, Figure 10-2).
  signal bl_active    : std_logic;                       -- adapter steering this access
  signal bl_n         : natural range 1 to 4;            -- item width in bytes
  signal bl_fold      : std_logic;                       -- clear A1 in the register code
  signal bl_k         : natural range 0 to 3;            -- byte index within the item
  signal bl_last      : std_logic;                       -- final byte of the item
  signal bl_lane_byte : std_logic_vector(7 downto 0);    -- write byte on lane k
  signal bl_bytes     : std_logic_vector(23 downto 0) := (others => '0');   -- bytes 0..2 assembled so far
  signal bl_item      : std_logic_vector(31 downto 0);   -- assembled write item
  signal d_out_core   : std_logic_vector(31 downto 0);   -- core read data before lane steering
  signal bl_rbyte     : std_logic_vector(7 downto 0);    -- read byte driven on all lanes
  signal bl_imm_n_reg : natural range 1 to 4 := 4;       -- registered Operand CIR item width
  -- Datasheet data placement (datasheet_cir_map_g; 16/32-bit ports too).
  signal bl_w         : natural range 1 to 4;            -- port width in bytes
  signal bl_c         : natural range 1 to 4;            -- bytes moved by this beat
  signal bl_lo16      : std_logic;                       -- 16-bit port: item on D15-D0
  signal bl_rsel32    : std_logic;                       -- 32-bit port Register Select read
  signal bl_chunk     : std_logic_vector(31 downto 0);   -- this beat's bytes, right-aligned
  signal bl_rdrive    : std_logic_vector(31 downto 0);   -- steered read data

  -- Memory-mapped register offsets used by host-side command/data protocol.
  constant ADDR_OPSEL  : unsigned(4 downto 0) := "00000";  -- 0
  constant ADDR_OPA_L  : unsigned(4 downto 0) := "00001";  -- 1
  constant ADDR_OPA_H  : unsigned(4 downto 0) := "00010";  -- 2
  constant ADDR_OPA_E  : unsigned(4 downto 0) := "00011";  -- 3
  constant ADDR_OPB_L  : unsigned(4 downto 0) := "00100";  -- 4
  constant ADDR_OPB_H  : unsigned(4 downto 0) := "00101";  -- 5
  constant ADDR_OPB_E  : unsigned(4 downto 0) := "00110";  -- 6
  constant ADDR_RES_L  : unsigned(4 downto 0) := "00111";  -- 7
  constant ADDR_RES_H  : unsigned(4 downto 0) := "01000";  -- 8
  constant ADDR_RES_E  : unsigned(4 downto 0) := "01001";  -- 9
  constant ADDR_STATUS : unsigned(4 downto 0) := "01010";  -- 10
  constant ADDR_FPCR   : unsigned(4 downto 0) := "01011";  -- 11
  constant ADDR_CIR_SAVE    : unsigned(4 downto 0) := "01100";  -- 12
  constant ADDR_CIR_RESPONSE: unsigned(4 downto 0) := "01101";  -- 13
  constant ADDR_FPSR   : unsigned(4 downto 0) := "01110";  -- 14
  constant ADDR_CYCLE_CFG0 : unsigned(4 downto 0) := "01111";  -- 15
  constant ADDR_CYCLE_CFG1 : unsigned(4 downto 0) := "10000";  -- 16
  constant ADDR_FRAME_CMD  : unsigned(4 downto 0) := "10001";  -- 17
  constant ADDR_FRAME_W0   : unsigned(4 downto 0) := "10010";  -- 18
  constant ADDR_FRAME_W1   : unsigned(4 downto 0) := "10011";  -- 19
  constant ADDR_FRAME_W2   : unsigned(4 downto 0) := "10100";  -- 20
  constant ADDR_FRAME_W3   : unsigned(4 downto 0) := "10101";  -- 21
  constant ADDR_CYCLE_TOTAL: unsigned(4 downto 0) := "10110";  -- 22
  constant ADDR_MOVE_CFG   : unsigned(4 downto 0) := "10111";  -- 23
  constant ADDR_FPIAR      : unsigned(4 downto 0) := "11000";  -- 24
  constant ADDR_AUX_RES_L  : unsigned(4 downto 0) := "11001";  -- 25
  constant ADDR_AUX_RES_H  : unsigned(4 downto 0) := "11010";  -- 26
  constant ADDR_AUX_RES_E  : unsigned(4 downto 0) := "11011";  -- 27
  constant ADDR_CIR_RESTORE : unsigned(4 downto 0) := "11100";  -- 28
  -- Internal-only codes produced by ds_translate for Table 9-1 registers that
  -- have no legacy handler code.  Their read-mux/write entries are gated on
  -- ds_decode, so the legacy map (where pins 29..31 decode to nothing) is
  -- unchanged.
  constant ADDR_INT_REGSELECT : unsigned(4 downto 0) := "11101";  -- 29
  constant ADDR_INT_OPADDR    : unsigned(4 downto 0) := "11110";  -- 30
  constant ADDR_INT_NONE      : unsigned(4 downto 0) := "11111";  -- 31

  type dsack_state_t is (DSACK_IDLE, DSACK_WAIT_ASSERT, DSACK_ASSERTED);
  signal dsack_state  : dsack_state_t := DSACK_IDLE;
  signal dsack_count  : natural range 0 to 3 := 0;
  signal dsack_active : std_logic := '0';
  signal latched_size : std_logic_vector(1 downto 0) := (others => '0');
  signal latched_a4   : std_logic := '0';
  signal sync_read    : std_logic := '0';
  signal sync_read_latched : std_logic := '0';  -- Holds sync_read active through full bus access
  -- CIR-mode guard: when high, overlapping addresses are routed to CIR
  -- decode and the peripheral decode ignores them (and vice versa).
  -- Default '1' (CIR mode): matches real MC68881 coprocessor protocol.
  -- Peripheral-mode apps write 0 to ADDR_CIR_RESPONSE to switch.
  signal cir_mode_reg    : std_logic := '1';
  signal cir_active      : std_logic := '0';
  signal d_out_reg    : std_logic_vector(31 downto 0) := (others => '0');
  signal d_out_comb   : std_logic_vector(31 downto 0) := (others => '0');
  constant DSACK_ASSERT_CYCLES_READ  : natural := 1;
  constant DSACK_ASSERT_CYCLES_WRITE : natural := 1;

  signal micro_active_reg    : std_logic := '0';
  signal micro_remaining_reg : natural := 0;
  signal micro_total_reg : std_logic_vector(31 downto 0) := (others => '0');
  signal result_ready_reg    : std_logic := '0';
  signal last_op_sel_reg     : fpu_op_t := FPU_OP_NOP;
  signal launch_dst_reg_idx_reg : natural range 0 to 7 := 0;  -- Captured dst FP reg for pending launch
  signal was_pending_launch_reg : std_logic := '0';  -- Tracks if active ALU op was pending-launched
  signal fpiar_issue_snapshot_reg : std_logic_vector(31 downto 0) := (others => '0');
  type fp_reg_file_t is array (0 to 7) of fp80_t;
  signal fp_reg_file_reg : fp_reg_file_t := (others => (others => '0'));
  signal fp_movem_shadow_reg : fp_reg_file_t := (others => (others => '0'));

  type frame_mem_t is array (0 to 3) of std_logic_vector(31 downto 0);
  signal frame_mem_reg : frame_mem_t := (others => (others => '0'));
  signal frame_busy_reg : std_logic := '0';
  signal frame_remaining_reg : natural := 0;
  signal frame_valid_reg : std_logic := '0';
  signal frame_restore_pending_reg : std_logic := '0';
  signal frame_start_save_reg : std_logic := '0';
  signal frame_start_restore_reg : std_logic := '0';
  signal fpu_initialized_reg : std_logic := '0';

  signal sys_ctrl_save_req_reg    : std_logic := '0';
  signal sys_ctrl_restore_req_reg : std_logic := '0';
  signal frame_op_waiting_reg     : std_logic := '0';

  signal op_sel_write_decoded : fpu_op_t := FPU_OP_NOP;
  signal op_class_write_decoded : fpu_op_class_t := OP_CLASS_NONE;
  signal conditional_prog_op_write : std_logic := '0';
  signal op_issue_pulse       : std_logic := '0';
  signal opsel_write_prev_reg : std_logic := '0';
  signal ctrl_move_write_req_reg : std_logic := '0';
  signal ctrl_move_sel_reg : std_logic_vector(1 downto 0) := (others => '0');
  signal ctrl_move_data_reg : std_logic_vector(31 downto 0) := (others => '0');
  -- CIR_RESPONSE register bit layout (conditional dialog response word):
  --   Bit  0 : cond_true       - condition evaluated true
  --   Bit  1 : branch_taken    - branch decision (FBcc/FDBcc)
  --   Bit  2 : decrement_taken - counter decremented (FDBcc only)
  --   Bit  3 : counter_expired - counter reached -1 (FDBcc only)
  --   Bit  4 : bsun_event      - BSUN raised (signaling condition + unordered)
  --   Bit  5 : trap_requested  - BSUN trap enabled via FPCR
  --   Bits 15:6  : reserved
  --   Bits 31:16 : updated loop counter (FDBcc only)
  signal cir_response_reg : std_logic_vector(31 downto 0) := (others => '0');
  signal cir_response_pending_reg : std_logic := '0';
  signal cir_trap_pending_reg : std_logic := '0';
  signal cir_protocol_violation_reg : std_logic := '0';

  -- CIR dialog state machine signals (coprocessor interface).
  signal cir_state_reg         : cir_dialog_state_t := CIR_IDLE;
  signal cir_opword_reg        : std_logic_vector(15 downto 0) := (others => '0');
  signal cir_command_reg       : std_logic_vector(15 downto 0) := (others => '0');
  signal cir_condition_reg     : std_logic_vector(5 downto 0) := (others => '0');
  signal cir_instr_type        : std_logic_vector(2 downto 0) := (others => '0');
  signal cir_src_fmt           : std_logic_vector(2 downto 0) := (others => '0');
  signal cir_dst_reg_idx       : natural range 0 to 7 := 0;
  signal cir_src_reg_idx       : natural range 0 to 7 := 0;
  signal cir_reg_to_reg        : std_logic := '0';
  signal cir_direction         : std_logic := '0';  -- Bit 13: 0=mem→reg, 1=reg→mem
  signal cir_xfer_word_idx     : natural range 0 to 52 := 0;
  signal cir_xfer_word_count   : natural range 0 to 53 := 0;
  signal cir_response_prim     : std_logic_vector(15 downto 0) := CIR_PRIM_NULL;
  signal cir_opword_written    : std_logic := '0';
  signal cir_command_written   : std_logic := '0';
  signal cir_condition_written : std_logic := '0';
  signal cir_exc_vector        : std_logic_vector(9 downto 0) := (others => '0');
  signal cir_control_ack       : std_logic := '0';
  -- One-cycle pulse on ANY Control CIR write (MC68881 UM 7.2.2: a control
  -- write aborts the dialog in progress). cir_control_ack stays the bit-0
  -- exception acknowledge used by the CIR_EXCEPT_* states.
  signal cir_abort_req         : std_logic := '0';
  signal frame_format_word_reg : std_logic_vector(15 downto 0) := (others => '0');
  signal cir_operand_read_data : std_logic_vector(31 downto 0) := (others => '0');
  signal cir_regselect_word    : std_logic_vector(15 downto 0) := (others => '0');
  signal cir_operand_addr_reg  : std_logic_vector(31 downto 0) := (others => '0');
  signal cir_instaddr_reg      : std_logic_vector(31 downto 0) := (others => '0');

  -- CIR ALU launch handshake signals.
  signal cir_launch_alu        : std_logic := '0';           -- One-cycle pulse from cir_dialog_proc
  signal cir_flags_consumed    : std_logic := '0';           -- One-cycle pulse: dialog_proc consumed written flags
  signal cir_decoded_op        : fpu_op_t := FPU_OP_NOP;     -- Combinational decode of command word
  signal cir_arith_active_reg  : std_logic := '0';           -- Tracks CIR-launched arith op in alu_control_proc
  signal cir_move_pending_reg  : std_logic := '0';           -- One-cycle deferred FMOVE copy

  -- MC68882 pending instruction pipeline (1-deep queue).
  -- In FPU_68881 mode these signals stay at default and all CIR_PENDING_* states are unreachable.
  signal pending_valid_reg       : std_logic := '0';
  signal pending_opword_reg      : std_logic_vector(15 downto 0) := (others => '0');
  signal pending_command_reg     : std_logic_vector(15 downto 0) := (others => '0');
  signal pending_instr_type      : std_logic_vector(2 downto 0) := (others => '0');
  signal pending_src_fmt_reg     : std_logic_vector(2 downto 0) := (others => '0');
  signal pending_dst_reg_idx_reg : natural range 0 to 7 := 0;
  signal pending_src_reg_idx_reg : natural range 0 to 7 := 0;
  signal pending_reg_to_reg      : std_logic := '0';
  signal pending_direction       : std_logic := '0';
  signal pending_decoded_op      : fpu_op_t := FPU_OP_NOP;
  signal pending_operand_staging : std_logic_vector(95 downto 0) := (others => '0');
  signal pending_xfer_word_count : natural range 0 to 3 := 0;
  signal pending_xfer_word_idx   : natural range 0 to 2 := 0;
  signal pending_instaddr_reg    : std_logic_vector(31 downto 0) := (others => '0');
  signal pending_launch_reg      : std_logic := '0';  -- One-cycle pulse: launch pending instruction via alu_control_proc
  signal pending_opword_seen_reg : std_logic := '0';  -- Latched: opword written while in CIR_EXECUTE (68882)
  signal pending_cmd_seen_reg    : std_logic := '0';  -- Latched: command written while in CIR_EXECUTE (68882)
  signal pending_skip_valid_reg  : natural range 0 to 2 := 0;  -- Guard: skip stale valid cycles after pending launch (2 needed)

  -- CIR operand staging for memory-source/destination transfers (up to 3 x 32-bit words).
  signal cir_operand_staging     : std_logic_vector(95 downto 0) := (others => '0');
  signal cir_operand_word_arrived : std_logic := '0';        -- Pulse from bus write → dialog proc
  signal cir_operand_read_done   : std_logic := '0';         -- Pulse from bus read → dialog proc
  signal cir_operand_read_prev   : std_logic := '0';         -- Edge-detect for operand reads
  signal cir_operand_write_prev  : std_logic := '0';         -- Edge-detect for operand writes

  -- CIR cpSAVE/cpRESTORE handshake signals (driven by cir_dialog_proc, read by bus_frame_proc).
  signal cir_save_req          : std_logic := '0';
  signal cir_save_word_idx     : natural range 0 to 63 := 0;
  signal cir_restore_word_idx  : natural range 0 to 63 := 0;
  signal cir_restore_fw_reg    : std_logic_vector(15 downto 0) := (others => '0');
  signal cir_restore_trigger   : std_logic := '0';
  signal cir_restore_null_req  : std_logic := '0';  -- Dialog FSM → bus_frame_proc: reset FPU (null restore)
  signal cir_restore_commit_req: std_logic := '0';  -- Dialog FSM → bus_frame_proc: commit idle frame
  signal cir_save_read_done    : std_logic := '0';  -- Pulse: host read Save CIR (format word)
  signal cir_save_read_prev    : std_logic := '0';  -- Edge-detect for Save CIR reads
  -- Restore staging for header words (Idle: 0-5, Busy: 0-11).
  type cir_frame_data_t is array (0 to CIR_FRAME_BUSY_HDR-1) of std_logic_vector(31 downto 0);
  signal cir_frame_data_reg    : cir_frame_data_t := (others => (others => '0'));

  -- ALU save/restore signals for Busy FSAVE/FRESTORE.
  signal alu_save_req_reg    : std_logic := '0';
  signal alu_save_data       : std_logic_vector(31 downto 0) := (others => '0');
  signal alu_save_addr       : natural range 0 to 25 := 0;
  signal alu_restore_req_reg : std_logic := '0';
  signal alu_restore_data    : std_logic_vector(31 downto 0) := (others => '0');
  signal alu_restore_addr    : natural range 0 to 25 := 0;
  signal alu_restore_wr_reg  : std_logic := '0';
  -- Packed decimal save/restore signals.
  signal packed_save_data    : std_logic_vector(31 downto 0) := (others => '0');
  signal packed_save_addr    : natural range 0 to 2 := 0;
  signal packed_restore_addr : natural range 0 to 2 := 0;
  signal packed_restore_wr   : std_logic := '0';
  -- Staging register for incoming restore data word (captured in cir_write_proc).
  signal cir_restore_word_data : std_logic_vector(31 downto 0) := (others => '0');

  signal exc_event_valid_reg : std_logic := '0';
  signal exc_event_result_reg : fp80_t := (others => '0');
  signal exc_event_opa_reg : fp80_t := (others => '0');
  signal exc_event_opb_reg : fp80_t := x"3FFF8000000000000000";
  signal exc_event_divzero_reg : std_logic := '0';
  signal exc_event_force_overflow_reg : std_logic := '0';
  signal exc_event_force_underflow_reg : std_logic := '0';
  signal exc_event_force_inexact_reg : std_logic := '0';
  signal exc_event_force_invalid_reg : std_logic := '0';
  signal exc_event_force_bsun_reg : std_logic := '0';

  type packed_req_mode_t is (PACKED_REQ_NONE, PACKED_REQ_ENCODE, PACKED_REQ_DECODE);

  signal packed_pending_reg : std_logic := '0';
  signal packed_req_start_reg : std_logic := '0';
  signal packed_req_mode_reg : packed_req_mode_t := PACKED_REQ_NONE;
  signal packed_req_fp_reg : fp80_t := (others => '0');
  signal packed_req_word_reg : std_logic_vector(95 downto 0) := (others => '0');
  signal packed_req_fallback_reg : fp80_t := (others => '0');
  signal packed_req_k_reg : integer range -64 to 17 := 0;
  signal packed_req_dst_idx_reg : natural range 0 to 7 := 0;
  signal packed_req_is_encode : std_logic := '0';
  signal packed_unit_busy : std_logic := '0';

  signal packed_result_valid_reg : std_logic := '0';
  signal packed_result_word_reg : std_logic_vector(95 downto 0) := (others => '0');
  signal packed_result_fp_reg : fp80_t := (others => '0');
  signal packed_result_inexact_reg : std_logic := '0';
  signal packed_result_invalid_reg : std_logic := '0';

  -- Packed decimal <-> ALU shared FP unit routing
  signal packed_fp_mul_start  : std_logic;
  signal packed_fp_mul_a      : fp80_t;
  signal packed_fp_mul_b      : fp80_t;
  signal packed_fp_mul_done   : std_logic;
  signal packed_fp_mul_result : fp80_t;
  signal packed_fp_add_start  : std_logic;
  signal packed_fp_add_a      : fp80_t;
  signal packed_fp_add_b      : fp80_t;
  signal packed_fp_add_sub    : boolean;
  signal packed_fp_add_done   : std_logic;
  signal packed_fp_add_result : fp80_t;

  constant FRAME_LATENCY : natural := 6;
  constant FP_EXP_ALL_ONES : unsigned(FP_EXP_WIDTH-1 downto 0) := (others => '1');
  constant FP80_CLASSIFY_ONE : fp80_t := x"3FFF8000000000000000";

  constant FPSR_CC_NAN      : natural := 24;
  constant FPSR_CC_INF      : natural := 25;
  constant FPSR_CC_ZERO     : natural := 26;
  constant FPSR_CC_NEG      : natural := 27;
  constant FPSR_QUOT_LSB    : natural := 16;
  constant FPSR_QUOT_MSB    : natural := 23;
  constant FPSR_AEXC_LSB    : natural := 0;
  constant FPSR_AEXC_MSB    : natural := 7;
  constant FPSR_EXC_LSB     : natural := 8;
  constant FPSR_EXC_MSB     : natural := 15;
  -- MC68881 FPSR EXC byte layout (Table 2-2): bits [15:8] of FPSR.
  -- Constants are offsets within the 8-bit EXC byte.
  constant FPSR_EXC_INEX1  : natural := 0;  -- Packed decimal input inexact
  constant FPSR_EXC_INEX2  : natural := 1;  -- Arithmetic result inexact
  constant FPSR_EXC_DZ     : natural := 2;  -- Divide by zero
  constant FPSR_EXC_UNFL   : natural := 3;  -- Underflow
  constant FPSR_EXC_OVFL   : natural := 4;  -- Overflow
  constant FPSR_EXC_OPERR  : natural := 5;  -- Operand error (domain)
  constant FPSR_EXC_SNAN   : natural := 6;  -- Signaling NaN
  constant FPSR_EXC_BSUN   : natural := 7;  -- Branch/set on unordered

  -- MC68881 FPCR exception enable bits (mirror EXC byte, offset by 8).
  constant FPCR_EXC_EN_INEX1  : natural := 8;
  constant FPCR_EXC_EN_INEX2  : natural := 9;
  constant FPCR_EXC_EN_DZ     : natural := 10;
  constant FPCR_EXC_EN_UNFL   : natural := 11;
  constant FPCR_EXC_EN_OVFL   : natural := 12;
  constant FPCR_EXC_EN_OPERR  : natural := 13;
  constant FPCR_EXC_EN_SNAN   : natural := 14;
  constant FPCR_EXC_EN_BSUN   : natural := 15;

  -- MC68881 FPSR AEXC byte layout (Table 2-2): bits [7:0] of FPSR.
  -- AEXC has its own 5-bit layout, different from EXC.
  constant FPSR_AEXC_INEX : natural := 0;
  constant FPSR_AEXC_DZ   : natural := 1;
  constant FPSR_AEXC_UNFL : natural := 2;
  constant FPSR_AEXC_OVFL : natural := 3;
  constant FPSR_AEXC_IOP  : natural := 4;

  type access_class_t is (
    ACCESS_NONE,
    ACCESS_OPERAND,
    ACCESS_RESULT,
    ACCESS_STATUS,
    ACCESS_FPCR,
    ACCESS_FPSR,
    ACCESS_FPIAR,
    ACCESS_CIR,
    ACCESS_FRAME,
    ACCESS_MOVE,
    ACCESS_CFG
  );
  signal access_class : access_class_t := ACCESS_NONE;

  function signed8_to_integer(bits : std_logic_vector(7 downto 0)) return integer is
  begin
    return to_integer(signed(bits));
  end function;

  function signed16_to_integer(bits : std_logic_vector(15 downto 0)) return integer is
    variable magnitude : unsigned(14 downto 0);
  begin
    if bits(15) = '0' then
      return to_integer(unsigned(bits(14 downto 0)));
    elsif bits = x"8000" then
      return -32768;
    else
      magnitude := unsigned(not bits(14 downto 0)) + 1;
      return -to_integer(magnitude);
    end if;
  end function;

  function signed32_to_integer(bits : std_logic_vector(31 downto 0)) return integer is
    variable magnitude : unsigned(30 downto 0);
  begin
    if bits(31) = '0' then
      return to_integer(unsigned(bits(30 downto 0)));
    elsif bits = x"80000000" then
      return integer'low;
    else
      magnitude := unsigned(not bits(30 downto 0)) + 1;
      return -to_integer(magnitude);
    end if;
  end function;

  function clamp_integer(value : integer; min_value : integer; max_value : integer) return integer is
  begin
    if value < min_value then
      return min_value;
    elsif value > max_value then
      return max_value;
    else
      return value;
    end if;
  end function;

  type fmovecr_rom_t is array (0 to 127) of fp80_t;

  -- Undocumented constant used as default for offsets 0x10-0x2F
  -- (from WinUAE / Toni Wilen, verified against real 68881/68882 silicon)
  constant FMOVECR_UNDOC_DEFAULT : fp80_t := x"40000000000000000000";

  constant FMOVECR_ROM : fmovecr_rom_t := (
    -- Documented constants (offsets 0x00, 0x0B-0x0F, 0x30-0x3F)
    16#00# => x"4000C90FDAA22168C235", -- pi
    16#0B# => x"3FFD9A209A84FBCFF798", -- log10(2)
    16#0C# => x"4000ADF85458A2BB4A9A", -- e
    16#0D# => x"3FFFB8AA3B295C17F0BC", -- log2(e)
    16#0E# => x"3FFDDE5BD8A937287195", -- log10(e)
    16#0F# => x"00000000000000000000", -- 0.0
    16#30# => x"3FFEB17217F7D1CF79AC", -- ln(2)
    16#31# => x"4000935D8DDDAAA8AC17", -- ln(10)
    16#32# => x"3FFF8000000000000000", -- 10^0
    16#33# => x"4002A000000000000000", -- 10^1
    16#34# => x"4005C800000000000000", -- 10^2
    16#35# => x"400C9C40000000000000", -- 10^4
    16#36# => x"4019BEBC200000000000", -- 10^8
    16#37# => x"40348E1BC9BF04000000", -- 10^16
    16#38# => x"40699DC5ADA82B70B59E", -- 10^32
    16#39# => x"40D3C2781F49FFCFA6D5", -- 10^64
    16#3A# => x"41A893BA47C980E98CE0", -- 10^128
    16#3B# => x"4351AA7EEBFB9DF9DE8E", -- 10^256
    16#3C# => x"46A3E319A0AEA60E91C7", -- 10^512
    16#3D# => x"4D48C976758681750C17", -- 10^1024
    16#3E# => x"5A929E8B3B5DC53D5DE5", -- 10^2048
    16#3F# => x"7525C46052028A20979B", -- 10^4096
    -- Undocumented constants (offsets 0x01-0x0A)
    -- From WinUAE / Toni Wilen, verified against real 68881/68882 silicon
    16#01# => x"4001FE00068200000000", -- undoc: rounding-dependent
    16#02# => x"4001FFC0050380000000", -- undoc
    16#03# => x"20007FFFFFFF00000000", -- undoc: can set Inf/NaN CC bits
    16#04# => x"0000FFFFFFFFFFFFFFFF", -- undoc
    16#05# => x"3C00FFFFFFFFFFFFF800", -- undoc
    16#06# => x"3F80FFFFFF0000000000", -- undoc
    16#07# => x"0001F65D8D9C00000000", -- undoc: sets NaN CC, rounding-dependent
    16#08# => x"7FFF001E000000000000", -- undoc
    16#09# => x"3FFF000E000000000000", -- undoc
    16#0A# => x"7F000006000000000000", -- undoc
    -- Offsets 0x10-0x2F: undocumented, all return same default value
    16#10# => FMOVECR_UNDOC_DEFAULT, 16#11# => FMOVECR_UNDOC_DEFAULT,
    16#12# => FMOVECR_UNDOC_DEFAULT, 16#13# => FMOVECR_UNDOC_DEFAULT,
    16#14# => FMOVECR_UNDOC_DEFAULT, 16#15# => FMOVECR_UNDOC_DEFAULT,
    16#16# => FMOVECR_UNDOC_DEFAULT, 16#17# => FMOVECR_UNDOC_DEFAULT,
    16#18# => FMOVECR_UNDOC_DEFAULT, 16#19# => FMOVECR_UNDOC_DEFAULT,
    16#1A# => FMOVECR_UNDOC_DEFAULT, 16#1B# => FMOVECR_UNDOC_DEFAULT,
    16#1C# => FMOVECR_UNDOC_DEFAULT, 16#1D# => FMOVECR_UNDOC_DEFAULT,
    16#1E# => FMOVECR_UNDOC_DEFAULT, 16#1F# => FMOVECR_UNDOC_DEFAULT,
    16#20# => FMOVECR_UNDOC_DEFAULT, 16#21# => FMOVECR_UNDOC_DEFAULT,
    16#22# => FMOVECR_UNDOC_DEFAULT, 16#23# => FMOVECR_UNDOC_DEFAULT,
    16#24# => FMOVECR_UNDOC_DEFAULT, 16#25# => FMOVECR_UNDOC_DEFAULT,
    16#26# => FMOVECR_UNDOC_DEFAULT, 16#27# => FMOVECR_UNDOC_DEFAULT,
    16#28# => FMOVECR_UNDOC_DEFAULT, 16#29# => FMOVECR_UNDOC_DEFAULT,
    16#2A# => FMOVECR_UNDOC_DEFAULT, 16#2B# => FMOVECR_UNDOC_DEFAULT,
    16#2C# => FMOVECR_UNDOC_DEFAULT, 16#2D# => FMOVECR_UNDOC_DEFAULT,
    16#2E# => FMOVECR_UNDOC_DEFAULT, 16#2F# => FMOVECR_UNDOC_DEFAULT,
    -- Offsets 0x40-0x7F: generate F-line exception on real hardware
    -- (handled by decode logic, not ROM — filled with zero here)
    others => (others => '0')
  );

  function fmovecr_constant(ccc : std_logic_vector(6 downto 0)) return fp80_t is
    variable ccc_index : natural range 0 to 127 := 0;
  begin
    ccc_index := to_integer(unsigned(ccc));
    return FMOVECR_ROM(ccc_index);
  end function;

  subtype packed96_t is std_logic_vector(95 downto 0);
  type dec_digits_t is array (0 to 16) of natural range 0 to 9;
  type natural12_t is array (0 to 11) of natural;

  constant POW2_SMALL : natural12_t := (
    1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 2048
  );
  constant FP80_ONE : fp80_t := x"3FFF8000000000000000";
  constant FP80_TEN_POW_1 : fp80_t := x"4002A000000000000000";
  constant FP80_TEN_POW_2 : fp80_t := x"4005C800000000000000";
  constant FP80_TEN_POW_4 : fp80_t := x"400C9C40000000000000";
  constant FP80_TEN_POW_8 : fp80_t := x"4019BEBC200000000000";
  constant FP80_TEN_POW_16 : fp80_t := x"40348E1BC9BF04000000";
  constant FP80_TEN_POW_32 : fp80_t := x"40699DC5ADA82B70B59E";
  constant FP80_TEN_POW_64 : fp80_t := x"40D3C2781F49FFCFA6D5";
  constant FP80_TEN_POW_128 : fp80_t := x"41A893BA47C980E98CE0";
  constant FP80_TEN_POW_256 : fp80_t := x"4351AA7EEBFB9DF9DE8E";
  constant FP80_TEN_POW_512 : fp80_t := x"46A3E319A0AEA60E91C7";
  constant FP80_TEN_POW_1024 : fp80_t := x"4D48C976758681750C17";
  constant FP80_TEN_POW_2048 : fp80_t := x"5A929E8B3B5DC53D5DE5";
  constant FP80_TEN_POW_4096 : fp80_t := x"7525C46052028A20979B";

  function bcd_digit(value : natural) return std_logic_vector is
    variable nibble : std_logic_vector(3 downto 0) := (others => '0');
  begin
    assert value <= 9 report "bcd_digit: value out of range" severity failure;
    nibble := std_logic_vector(to_unsigned(value mod 10, 4));
    return nibble;
  end function;

  -- Returns 0..9 for valid BCD, -1 for invalid (non-decimal nibble A-F).
  function bcd_to_natural(nibble : std_logic_vector(3 downto 0)) return integer is
    variable digit_i : integer := 0;
  begin
    digit_i := to_integer(unsigned(nibble));
    if digit_i >= 0 and digit_i <= 9 then
      return digit_i;
    end if;
    return -1;
  end function;

  function fp80_pow10_pow2(bit_idx : natural) return fp80_t is
  begin
    case bit_idx is
      when 0 => return FP80_TEN_POW_1;
      when 1 => return FP80_TEN_POW_2;
      when 2 => return FP80_TEN_POW_4;
      when 3 => return FP80_TEN_POW_8;
      when 4 => return FP80_TEN_POW_16;
      when 5 => return FP80_TEN_POW_32;
      when 6 => return FP80_TEN_POW_64;
      when 7 => return FP80_TEN_POW_128;
      when 8 => return FP80_TEN_POW_256;
      when 9 => return FP80_TEN_POW_512;
      when 10 => return FP80_TEN_POW_1024;
      when others => return FP80_TEN_POW_2048;
    end case;
  end function;

  -- Scale by 10^exp10 using bounded chunking/decomposition to avoid
  -- synthesis-unfriendly long linear loops.
  function scale_fp80_by_pow10(value : fp80_t; exp10 : integer) return fp80_t is
    variable scaled : fp80_t := value;
    variable abs_exp : natural := 0;
    variable bit_value : natural := 0;
  begin
    if exp10 = 0 or fp80_is_zero(value) then
      return value;
    end if;

    if exp10 > 0 then
      abs_exp := natural(exp10);
      for chunk_idx in 0 to 3 loop
        exit when abs_exp < 4096;
        scaled := mul_fp80(scaled, FP80_TEN_POW_4096, FP_RND_NEAREST, FP_PREC_EXTENDED);
        abs_exp := abs_exp - 4096;
      end loop;
      for bit_idx in 0 to 11 loop
        bit_value := (abs_exp / POW2_SMALL(bit_idx)) mod 2;
        if bit_value = 1 then
          scaled := mul_fp80(scaled, fp80_pow10_pow2(bit_idx), FP_RND_NEAREST, FP_PREC_EXTENDED);
        end if;
      end loop;
    else
      abs_exp := natural(-exp10);
      for chunk_idx in 0 to 3 loop
        exit when abs_exp < 4096;
        scaled := div_fp80(scaled, FP80_TEN_POW_4096, FP_RND_NEAREST, FP_PREC_EXTENDED);
        abs_exp := abs_exp - 4096;
      end loop;
      for bit_idx in 0 to 11 loop
        bit_value := (abs_exp / POW2_SMALL(bit_idx)) mod 2;
        if bit_value = 1 then
          scaled := div_fp80(scaled, fp80_pow10_pow2(bit_idx), FP_RND_NEAREST, FP_PREC_EXTENDED);
        end if;
      end loop;
    end if;

    return scaled;
  end function;

  -- Lightweight packed encoder used when packed_decimal_full_g = false.
  -- Encodes special classes exactly; finite values keep only MSD/exponent from
  -- the truncated integer magnitude as a synthesis-safe fallback.
  function fp80_to_packed96_fast(value : fp80_t) return packed96_t is
    variable packed : packed96_t := (others => '0');
    variable abs_val : fp80_t := (others => '0');
    variable int_mag : integer := 0;
    variable mag_n : natural := 0;
    variable exp10 : natural range 0 to 9 := 0;
    variable exp0 : natural := 0;
    variable exp1 : natural := 0;
    variable exp2 : natural := 0;
    variable exp3 : natural := 0;
  begin
    packed(95) := value(FP_WIDTH-1);

    if fp80_is_zero(value) then
      return packed;
    end if;

    if fp80_is_inf(value) then
      packed(93 downto 92) := "11";
      packed(91 downto 88) := x"F";
      packed(87 downto 84) := x"F";
      packed(83 downto 80) := x"F";
      packed(79 downto 76) := x"F";
      return packed;
    end if;

    if fp80_is_nan(value) then
      packed(93 downto 92) := "11";
      packed(91 downto 88) := x"F";
      packed(87 downto 84) := x"F";
      packed(83 downto 80) := x"F";
      packed(79 downto 76) := x"F";
      packed(67 downto 64) := x"1";
      packed(63 downto 0) := (others => '1');
      return packed;
    end if;

    abs_val := value;
    abs_val(FP_WIDTH-1) := '0';
    int_mag := fp80_to_int_trunc(abs_val);
    if int_mag < 0 then
      int_mag := integer'high;
    end if;
    mag_n := natural(int_mag);

    if mag_n = 0 then
      return packed;
    end if;

    for idx in 0 to 8 loop
      exit when mag_n < 10;
      mag_n := mag_n / 10;
      exp10 := exp10 + 1;
    end loop;

    exp0 := exp10 mod 10;
    exp1 := (exp10 / 10) mod 10;
    exp2 := (exp10 / 100) mod 10;
    exp3 := (exp10 / 1000) mod 10;

    packed(94) := '0';
    packed(93 downto 92) := "00";
    packed(91 downto 88) := bcd_digit(exp2);
    packed(87 downto 84) := bcd_digit(exp1);
    packed(83 downto 80) := bcd_digit(exp0);
    packed(79 downto 76) := bcd_digit(exp3);
    packed(75 downto 68) := (others => '0');
    packed(67 downto 64) := bcd_digit(mag_n mod 10);

    return packed;
  end function;

  -- Lightweight packed decoder used when packed_decimal_full_g = false.
  -- Decodes only leading digit + exponent into an integer-magnitude result.
  function packed96_to_fp80_fast(packed : packed96_t; fallback : fp80_t) return fp80_t is
    variable decoded_value : fp80_t := (others => '0');
    variable sign_m : std_logic := '0';
    variable exp0_i : integer := 0;
    variable exp1_i : integer := 0;
    variable exp2_i : integer := 0;
    variable exp3_i : integer := 0;
    variable exp10 : integer := 0;
    variable lead_digit : integer := 0;
    variable value_n : natural := 0;
    variable pos_scale : natural := 0;
  begin
    sign_m := packed(95);

    if packed(93 downto 92) = "11" then
      decoded_value(FP_WIDTH-1) := sign_m;
      decoded_value(FP_WIDTH-2 downto FP_WIDTH-1-FP_EXP_WIDTH) := (others => '1');
      decoded_value(FP_MANT_WIDTH-1) := '1';
      if packed(67 downto 0) /= (67 downto 0 => '0') then
        decoded_value(FP_MANT_WIDTH-2 downto 0) := (others => '1');
      end if;
      return decoded_value;
    end if;

    exp0_i := bcd_to_natural(packed(83 downto 80));
    exp1_i := bcd_to_natural(packed(87 downto 84));
    exp2_i := bcd_to_natural(packed(91 downto 88));
    exp3_i := bcd_to_natural(packed(79 downto 76));
    lead_digit := bcd_to_natural(packed(67 downto 64));
    if exp0_i < 0 or exp1_i < 0 or exp2_i < 0 or exp3_i < 0 or lead_digit < 0 then
      return fallback;
    end if;

    exp10 := exp3_i*1000 + exp2_i*100 + exp1_i*10 + exp0_i;
    if packed(94) = '1' then
      exp10 := -exp10;
    end if;

    value_n := natural(lead_digit);
    if exp10 > 0 then
      pos_scale := natural(exp10);
      for idx in 1 to 9 loop
        exit when idx > pos_scale;
        if value_n > natural(integer'high / 10) then
          value_n := natural(integer'high);
          exit;
        end if;
        value_n := value_n * 10;
      end loop;
      if pos_scale > 9 then
        value_n := natural(integer'high);
      end if;
    elsif exp10 < 0 then
      value_n := 0;
    end if;

    decoded_value := fp80_from_int(integer(value_n));
    decoded_value(FP_WIDTH-1) := sign_m;
    return decoded_value;
  end function;

  -- Encode fp80 to MC68881 96-bit packed-decimal format.
  -- Layout: SM(95) SE(94) YY(93:92) exp2(91:88) exp1(87:84) exp0(83:80)
  --         exp3(79:76) reserved(75:68) int_digit(67:64) frac_digits(63:0)
  -- Handles zero, infinity (YY=11, 0xF exponent nibbles), and NaN (YY=11
  -- plus non-zero mantissa). Finite values use a unified FP80
  -- multiply-and-truncate digit-extraction loop.
  -- Applies round-to-nearest-even when truncating to k significant digits.
  function fp80_to_packed96(value : fp80_t; k_factor : integer) return packed96_t is
    variable packed : packed96_t := (others => '0');
    variable digits : dec_digits_t := (others => 0);
    variable k_clamped : integer := 0;
    variable keep_digits : integer := 17;
    variable carry : integer := 0;
    variable exp10 : integer := 0;
    variable exp_abs : natural := 0;
    variable exp0 : natural := 0;
    variable exp1 : natural := 0;
    variable exp2 : natural := 0;
    variable exp3 : natural := 0;
    variable abs_val : fp80_t := (others => '0');
    variable scaled : fp80_t := (others => '0');
    variable ten : fp80_t := fp80_from_int(10);
    variable digit_int : integer := 0;
    variable digit_fp : fp80_t := (others => '0');
    variable bin_exp : integer := 0;
    variable has_trailing : boolean := false;
    variable round_digit : natural := 0;
  begin
    packed(95) := value(FP_WIDTH-1);

    if fp80_is_zero(value) then
      return packed;
    end if;

    if fp80_is_inf(value) then
      packed(93 downto 92) := "11";
      packed(91 downto 88) := x"F";
      packed(87 downto 84) := x"F";
      packed(83 downto 80) := x"F";
      packed(79 downto 76) := x"F";
      return packed;
    end if;

    if fp80_is_nan(value) then
      packed(93 downto 92) := "11";
      packed(91 downto 88) := x"F";
      packed(87 downto 84) := x"F";
      packed(83 downto 80) := x"F";
      packed(79 downto 76) := x"F";
      packed(67 downto 64) := x"1";
      packed(63 downto 0) := (others => '1');
      return packed;
    end if;

    -- Take absolute value
    abs_val := value;
    abs_val(FP_WIDTH-1) := '0';

    -- Estimate decimal exponent from binary exponent
    -- log10(2) ~= 77/256 = 0.30078 (close enough for initial estimate)
    bin_exp := to_integer(unsigned(abs_val(FP_WIDTH-2 downto FP_MANT_WIDTH))) - FP_EXP_BIAS;
    -- For subnormals (biased exponent = 0), adjust bin_exp by counting
    -- leading mantissa zeros so the exp10 estimate is accurate.
    if unsigned(abs_val(FP_WIDTH-2 downto FP_MANT_WIDTH)) = 0 then
      bin_exp := 1 - FP_EXP_BIAS - clz(unsigned(abs_val(FP_MANT_WIDTH-1 downto 0)));
    end if;
    if bin_exp >= 0 then
      exp10 := (bin_exp * 77) / 256;
    else
      exp10 := -(((-bin_exp) * 77 + 255) / 256);
    end if;

    -- Scale into [1.0, 10.0) from estimated decimal exponent.
    scaled := scale_fp80_by_pow10(abs_val, -exp10);

    -- Fine-tune: ensure scaled is in [1.0, 10.0)
    for i in 0 to 5 loop
      if compare_fp80(scaled, ten) >= 0 then
        scaled := div_fp80(scaled, ten, FP_RND_NEAREST, FP_PREC_EXTENDED);
        exp10 := exp10 + 1;
      elsif compare_fp80(scaled, FP80_ONE) < 0 then
        scaled := mul_fp80(scaled, ten, FP_RND_NEAREST, FP_PREC_EXTENDED);
        exp10 := exp10 - 1;
      else
        exit;
      end if;
    end loop;

    -- Extract 17 decimal digits via multiply-and-truncate.
    -- After extraction, propagate any trailing 9999... overflow caused
    -- by FP rounding errors in the scaling step.
    for d in 0 to 16 loop
      digit_int := fp80_to_int_trunc(scaled);
      if digit_int < 0 then digit_int := 0; end if;
      if digit_int > 9 then digit_int := 9; end if;
      digits(d) := digit_int;
      digit_fp := fp80_from_int(digit_int);
      scaled := mul_fp80(
        add_sub_fp80(scaled, digit_fp, true, FP_RND_NEAREST, FP_PREC_EXTENDED),
        ten, FP_RND_NEAREST, FP_PREC_EXTENDED);
    end loop;
    -- Fix trailing 9-overflow: if the last digit position would have
    -- rounded up (residual scaled >= 5), propagate a carry through
    -- trailing 9s.  This corrects e.g. 4.1999999... -> 4.2000000...
    digit_int := fp80_to_int_trunc(scaled);
    if digit_int >= 5 then
      carry := 1;
      for idx in 16 downto 0 loop
        if carry = 0 then
          exit;
        end if;
        if digits(idx) = 9 then
          digits(idx) := 0;
        else
          digits(idx) := digits(idx) + 1;
          carry := 0;
        end if;
      end loop;
      if carry = 1 then
        -- Overflow from MSD: shift digits right, set MSD=1, bump exp
        for idx in 16 downto 1 loop
          digits(idx) := digits(idx-1);
        end loop;
        digits(0) := 1;
        exp10 := exp10 + 1;
      end if;
    end if;
    carry := 0; -- reset for k-factor rounding below

    -- Apply k-factor rounding (round-to-nearest-even)
    k_clamped := clamp_integer(k_factor, -64, 17);
    if k_clamped > 0 then
      keep_digits := k_clamped;
    elsif k_clamped <= 0 then
      keep_digits := exp10 + 1 + (-k_clamped);
    end if;
    if keep_digits < 1 then
      keep_digits := 1;
    elsif keep_digits > 17 then
      keep_digits := 17;
    end if;

    if keep_digits < 17 then
      round_digit := digits(keep_digits);
      carry := 0;
      if round_digit > 5 then
        carry := 1;
      elsif round_digit = 5 then
        -- Check for trailing non-zero digits (above halfway)
        has_trailing := false;
        for idx in 1 to 16 loop
          if idx > keep_digits then
            if digits(idx) /= 0 then
              has_trailing := true;
              exit;
            end if;
          end if;
        end loop;
        if has_trailing then
          carry := 1;
        elsif digits(keep_digits - 1) mod 2 = 1 then
          carry := 1; -- exact halfway: round to even
        end if;
      end if;
      for idx in 16 downto 0 loop
        if idx < keep_digits then
          if carry = 1 then
            if digits(idx) = 9 then
              digits(idx) := 0;
            else
              digits(idx) := digits(idx) + 1;
              carry := 0;
            end if;
          end if;
        else
          digits(idx) := 0;
        end if;
      end loop;
      if carry = 1 then
        for idx in 16 downto 1 loop
          digits(idx) := digits(idx-1);
        end loop;
        digits(0) := 1;
        exp10 := exp10 + 1;
      end if;
    end if;

    -- Encode exponent
    if exp10 < 0 then
      packed(94) := '1';
      exp_abs := natural(-exp10);
    else
      packed(94) := '0';
      exp_abs := natural(exp10);
    end if;

    exp0 := exp_abs mod 10;
    exp1 := (exp_abs / 10) mod 10;
    exp2 := (exp_abs / 100) mod 10;
    exp3 := (exp_abs / 1000) mod 10;

    packed(93 downto 92) := "00";
    packed(91 downto 88) := bcd_digit(exp2);
    packed(87 downto 84) := bcd_digit(exp1);
    packed(83 downto 80) := bcd_digit(exp0);
    packed(79 downto 76) := bcd_digit(exp3);
    packed(75 downto 68) := (others => '0');
    packed(67 downto 64) := bcd_digit(digits(0));
    for idx in 0 to 15 loop
      packed(63 - idx*4 downto 60 - idx*4) := bcd_digit(digits(idx+1));
    end loop;
    return packed;
  end function;

  -- Check whether fp80_to_packed96 would lose precision for the given value
  -- and k-factor. Avoids the lossy packed96_to_fp80 decoder: checks the
  -- digit array directly to determine if any non-zero digit is truncated.
  function packed_encode_is_inexact(value : fp80_t; k_factor : integer) return boolean is
    variable digits : dec_digits_t := (others => 0);
    variable k_clamped : integer := 0;
    variable keep_digits : integer := 17;
    variable exp10 : integer := 0;
    variable abs_val : fp80_t := (others => '0');
    variable scaled : fp80_t := (others => '0');
    variable ten : fp80_t := fp80_from_int(10);
    variable digit_int : integer := 0;
    variable digit_fp : fp80_t := (others => '0');
    variable bin_exp : integer := 0;
  begin
    if fp80_is_zero(value) or fp80_is_inf(value) or fp80_is_nan(value) then
      return false;
    end if;

    abs_val := value;
    abs_val(FP_WIDTH-1) := '0';

    -- Estimate decimal exponent (mirrors encoder)
    bin_exp := to_integer(unsigned(abs_val(FP_WIDTH-2 downto FP_MANT_WIDTH))) - FP_EXP_BIAS;
    -- For subnormals (biased exponent = 0), adjust bin_exp by counting
    -- leading mantissa zeros so the exp10 estimate is accurate.
    if unsigned(abs_val(FP_WIDTH-2 downto FP_MANT_WIDTH)) = 0 then
      bin_exp := 1 - FP_EXP_BIAS - clz(unsigned(abs_val(FP_MANT_WIDTH-1 downto 0)));
    end if;
    if bin_exp >= 0 then
      exp10 := (bin_exp * 77) / 256;
    else
      exp10 := -(((-bin_exp) * 77 + 255) / 256);
    end if;

    scaled := scale_fp80_by_pow10(abs_val, -exp10);

    for i in 0 to 5 loop
      if compare_fp80(scaled, ten) >= 0 then
        scaled := div_fp80(scaled, ten, FP_RND_NEAREST, FP_PREC_EXTENDED);
        exp10 := exp10 + 1;
      elsif compare_fp80(scaled, FP80_ONE) < 0 then
        scaled := mul_fp80(scaled, ten, FP_RND_NEAREST, FP_PREC_EXTENDED);
        exp10 := exp10 - 1;
      else
        exit;
      end if;
    end loop;

    -- Extract 17 digits (mirrors encoder)
    for d in 0 to 16 loop
      digit_int := fp80_to_int_trunc(scaled);
      if digit_int < 0 then digit_int := 0; end if;
      if digit_int > 9 then digit_int := 9; end if;
      digits(d) := digit_int;
      digit_fp := fp80_from_int(digit_int);
      scaled := mul_fp80(
        add_sub_fp80(scaled, digit_fp, true, FP_RND_NEAREST, FP_PREC_EXTENDED),
        ten, FP_RND_NEAREST, FP_PREC_EXTENDED);
    end loop;

    -- FP80 has ~18.96 significant decimal digits.  If the residual after
    -- extracting 17 digits is non-zero, the packed format inherently rounds.
    if not fp80_is_zero(scaled) then
      return true;
    end if;

    -- Check if k-factor truncation loses non-zero digits
    k_clamped := clamp_integer(k_factor, -64, 17);
    if k_clamped > 0 then
      keep_digits := k_clamped;
    elsif k_clamped <= 0 then
      keep_digits := exp10 + 1 + (-k_clamped);
    end if;
    if keep_digits < 1 then
      keep_digits := 1;
    elsif keep_digits > 17 then
      keep_digits := 17;
    end if;

    if keep_digits < 17 then
      for idx in 0 to 16 loop
        if idx >= keep_digits then
          if digits(idx) /= 0 then
            return true;
          end if;
        end if;
      end loop;
    end if;

    return false;
  end function;

  -- Decode MC68881 96-bit packed-decimal to fp80.
  -- Detects infinity/NaN via YY=11 (produces canonical QNaN for NaN;
  -- payload preservation not yet implemented). Accumulates all 17 BCD
  -- mantissa digits via FP80 arithmetic and scales by 10^(exp10-16).
  -- Returns fallback for invalid BCD nibbles.
  function packed96_to_fp80(packed : packed96_t; fallback : fp80_t) return fp80_t is
    variable decoded_value : fp80_t := fallback;
    variable mant_digits : dec_digits_t := (others => 0);
    variable exp0_i : integer := 0;
    variable exp1_i : integer := 0;
    variable exp2_i : integer := 0;
    variable exp3_i : integer := 0;
    variable exp10 : integer := 0;
    variable scale_exp : integer := 0;
    variable ten_fp80 : fp80_t := fp80_from_int(10);
    variable digit_fp : fp80_t := (others => '0');
    variable sign_m : std_logic := '0';
    variable idx : integer := 0;
    variable all_zero : boolean := true;
  begin
    sign_m := packed(95);

    -- Infinity/NaN: YY=11
    if packed(93 downto 92) = "11" then
      decoded_value := (others => '0');
      decoded_value(FP_WIDTH-1) := sign_m;
      decoded_value(FP_WIDTH-2 downto FP_WIDTH-1-FP_EXP_WIDTH) := (others => '1');
      decoded_value(FP_MANT_WIDTH-1) := '1';
      if packed(67 downto 0) /= (67 downto 0 => '0') then
        decoded_value(FP_MANT_WIDTH-2 downto 0) := (others => '1');
      end if;
      return decoded_value;
    end if;

    -- Extract and validate exponent BCD nibbles
    exp0_i := bcd_to_natural(packed(83 downto 80));
    exp1_i := bcd_to_natural(packed(87 downto 84));
    exp2_i := bcd_to_natural(packed(91 downto 88));
    exp3_i := bcd_to_natural(packed(79 downto 76));
    if exp0_i < 0 or exp1_i < 0 or exp2_i < 0 or exp3_i < 0 then
      return fallback;
    end if;
    exp10 := exp3_i*1000 + exp2_i*100 + exp1_i*10 + exp0_i;
    if packed(94) = '1' then
      exp10 := -exp10;
    end if;

    -- Extract and validate all 17 mantissa digits
    idx := bcd_to_natural(packed(67 downto 64));
    if idx < 0 then
      return fallback;
    end if;
    mant_digits(0) := natural(idx);
    for nib_idx in 0 to 15 loop
      idx := bcd_to_natural(packed(63 - nib_idx*4 downto 60 - nib_idx*4));
      if idx < 0 then
        return fallback;
      end if;
      mant_digits(nib_idx+1) := natural(idx);
    end loop;

    -- Check for all-zero mantissa (packed zero)
    all_zero := true;
    for d in 0 to 16 loop
      if mant_digits(d) /= 0 then
        all_zero := false;
        exit;
      end if;
    end loop;
    if all_zero then
      decoded_value := (others => '0');
      decoded_value(FP_WIDTH-1) := sign_m;
      return decoded_value;
    end if;

    -- Accumulate all 17 digits via FP80 arithmetic
    decoded_value := fp80_from_int(mant_digits(0));
    for d in 1 to 16 loop
      digit_fp := fp80_from_int(mant_digits(d));
      decoded_value := add_sub_fp80(
        mul_fp80(decoded_value, ten_fp80, FP_RND_NEAREST, FP_PREC_EXTENDED),
        digit_fp, false, FP_RND_NEAREST, FP_PREC_EXTENDED);
    end loop;

    -- Scale by 10^(exp10 - 16) to position the decimal point
    scale_exp := exp10 - 16;
    decoded_value := scale_fp80_by_pow10(decoded_value, scale_exp);

    decoded_value(FP_WIDTH-1) := sign_m;
    return decoded_value;
  end function;

  -- Check if a packed-96 word contains invalid BCD nibbles (A-F).
  -- Skips check for YY=11 (infinity/NaN use non-BCD nibble encoding).
  function packed96_has_invalid_bcd(packed : packed96_t) return boolean is
  begin
    if packed(93 downto 92) = "11" then
      return false;
    end if;
    -- Check 4 exponent nibbles
    if bcd_to_natural(packed(91 downto 88)) < 0 then return true; end if;
    if bcd_to_natural(packed(87 downto 84)) < 0 then return true; end if;
    if bcd_to_natural(packed(83 downto 80)) < 0 then return true; end if;
    if bcd_to_natural(packed(79 downto 76)) < 0 then return true; end if;
    -- Check 17 mantissa nibbles
    if bcd_to_natural(packed(67 downto 64)) < 0 then return true; end if;
    for nib_idx in 0 to 15 loop
      if bcd_to_natural(packed(63 - nib_idx*4 downto 60 - nib_idx*4)) < 0 then
        return true;
      end if;
    end loop;
    return false;
  end function;

  function fp80_from_single(bits : std_logic_vector(31 downto 0)) return fp80_t is
    variable fp_value : fp80_t := (others => '0');
    variable exp_s : unsigned(7 downto 0) := unsigned(bits(30 downto 23));
    variable frac_s : unsigned(22 downto 0) := unsigned(bits(22 downto 0));
    variable frac_norm_s : unsigned(22 downto 0) := (others => '0');
    variable exp80 : integer := 0;
    variable lz_s : integer range 0 to 22 := 0;
  begin
    fp_value(FP_WIDTH-1) := bits(31);
    if exp_s = 0 then
      if frac_s = 0 then
        return fp_value;
      end if;
      for idx in 22 downto 0 loop
        if frac_s(idx) = '1' then
          lz_s := 22 - idx;
          exit;
        end if;
      end loop;
      exp80 := FP_EXP_BIAS - 127 - lz_s;
      fp_value(FP_WIDTH-2 downto FP_WIDTH-1-FP_EXP_WIDTH) := std_logic_vector(to_unsigned(exp80, FP_EXP_WIDTH));
      frac_norm_s := shift_left(frac_s, lz_s);
      fp_value(FP_MANT_WIDTH-1) := '1';
      fp_value(FP_MANT_WIDTH-2 downto FP_MANT_WIDTH-23) := std_logic_vector(frac_norm_s(21 downto 0));
      return fp_value;
    elsif exp_s = to_unsigned(255, 8) then
      fp_value(FP_WIDTH-2 downto FP_WIDTH-1-FP_EXP_WIDTH) := (others => '1');
      if frac_s /= 0 then
        fp_value(FP_MANT_WIDTH-1) := '1';
        fp_value(FP_MANT_WIDTH-2 downto FP_MANT_WIDTH-24) := std_logic_vector(frac_s);
      end if;
      return fp_value;
    else
      exp80 := to_integer(exp_s) - 127 + FP_EXP_BIAS;
      fp_value(FP_WIDTH-2 downto FP_WIDTH-1-FP_EXP_WIDTH) := std_logic_vector(to_unsigned(exp80, FP_EXP_WIDTH));
      fp_value(FP_MANT_WIDTH-1) := '1';
      fp_value(FP_MANT_WIDTH-2 downto FP_MANT_WIDTH-24) := std_logic_vector(frac_s);
      return fp_value;
    end if;
  end function;

  function fp80_from_double(bits : std_logic_vector(63 downto 0)) return fp80_t is
    variable fp_value : fp80_t := (others => '0');
    variable exp_d : unsigned(10 downto 0) := unsigned(bits(62 downto 52));
    variable frac_d : unsigned(51 downto 0) := unsigned(bits(51 downto 0));
    variable frac_norm_d : unsigned(51 downto 0) := (others => '0');
    variable exp80 : integer := 0;
    variable lz_d : integer range 0 to 51 := 0;
  begin
    fp_value(FP_WIDTH-1) := bits(63);
    if exp_d = 0 then
      if frac_d = 0 then
        return fp_value;
      end if;
      for idx in 51 downto 0 loop
        if frac_d(idx) = '1' then
          lz_d := 51 - idx;
          exit;
        end if;
      end loop;
      exp80 := FP_EXP_BIAS - 1023 - lz_d;
      fp_value(FP_WIDTH-2 downto FP_WIDTH-1-FP_EXP_WIDTH) := std_logic_vector(to_unsigned(exp80, FP_EXP_WIDTH));
      frac_norm_d := shift_left(frac_d, lz_d);
      fp_value(FP_MANT_WIDTH-1) := '1';
      fp_value(FP_MANT_WIDTH-2 downto FP_MANT_WIDTH-52) := std_logic_vector(frac_norm_d(50 downto 0));
      return fp_value;
    elsif exp_d = to_unsigned(2047, 11) then
      fp_value(FP_WIDTH-2 downto FP_WIDTH-1-FP_EXP_WIDTH) := (others => '1');
      if frac_d /= 0 then
        fp_value(FP_MANT_WIDTH-1) := '1';
        fp_value(FP_MANT_WIDTH-2 downto FP_MANT_WIDTH-53) := std_logic_vector(frac_d);
      end if;
      return fp_value;
    else
      exp80 := to_integer(exp_d) - 1023 + FP_EXP_BIAS;
      fp_value(FP_WIDTH-2 downto FP_WIDTH-1-FP_EXP_WIDTH) := std_logic_vector(to_unsigned(exp80, FP_EXP_WIDTH));
      fp_value(FP_MANT_WIDTH-1) := '1';
      fp_value(FP_MANT_WIDTH-2 downto FP_MANT_WIDTH-53) := std_logic_vector(frac_d);
      return fp_value;
    end if;
  end function;

  function should_round_up(
    sign_bit : std_logic;
    lsb_bit : std_logic;
    guard_bit : std_logic;
    sticky_bit : std_logic;
    mode : fp_round_mode_t
  ) return std_logic is
    variable remainder_nonzero : std_logic := '0';
  begin
    remainder_nonzero := guard_bit or sticky_bit;
    case mode is
      when FP_RND_NEAREST =>
        if guard_bit = '1' and (sticky_bit = '1' or lsb_bit = '1') then
          return '1';
        end if;
      when FP_RND_ZERO =>
        null;
      when FP_RND_MINUS_INF =>
        if sign_bit = '1' and remainder_nonzero = '1' then
          return '1';
        end if;
      when FP_RND_PLUS_INF =>
        if sign_bit = '0' and remainder_nonzero = '1' then
          return '1';
        end if;
    end case;
    return '0';
  end function;

  function fp80_to_single(value : fp80_t; mode : fp_round_mode_t) return std_logic_vector is
    variable bits32 : std_logic_vector(31 downto 0) := (others => '0');
    variable exp80_u : unsigned(FP_EXP_WIDTH-1 downto 0) := unsigned(value(FP_WIDTH-2 downto FP_WIDTH-1-FP_EXP_WIDTH));
    variable frac80 : unsigned(FP_MANT_WIDTH-2 downto 0) := unsigned(value(FP_MANT_WIDTH-2 downto 0));
    variable mant80 : unsigned(FP_MANT_WIDTH-1 downto 0) := unsigned(value(FP_MANT_WIDTH-1 downto 0));
    variable exp80_i : integer := 0;
    variable exp32 : integer := 0;
    variable sig_base : unsigned(23 downto 0) := (others => '0');
    variable sig_round : unsigned(24 downto 0) := (others => '0');
    variable guard_bit : std_logic := '0';
    variable sticky_bit : std_logic := '0';
    variable round_up : std_logic := '0';
    variable shift_total : integer := 0;
    variable sticky_hi : integer := -1;
  begin
    bits32(31) := value(FP_WIDTH-1);
    exp80_i := to_integer(exp80_u);

    if exp80_u = 0 then
      -- fp80 subnormal: magnitude far below single range.
      -- Directed rounding away from zero produces minimum subnormal.
      if mant80 /= 0 then
        if (mode = FP_RND_PLUS_INF and value(FP_WIDTH-1) = '0') or
           (mode = FP_RND_MINUS_INF and value(FP_WIDTH-1) = '1') then
          bits32(0) := '1';
        end if;
      end if;
      return bits32;
    elsif exp80_u = FP_EXP_ALL_ONES then
      bits32(30 downto 23) := (others => '1');
      if frac80 /= 0 then
        bits32(22 downto 0) := value(FP_MANT_WIDTH-2 downto FP_MANT_WIDTH-24);
        if bits32(22 downto 0) = std_logic_vector(to_unsigned(0, 23)) then
          bits32(22) := '1';
        end if;
      end if;
      return bits32;
    else
      exp32 := exp80_i - FP_EXP_BIAS + 127;
      if exp32 > 0 then
        sig_base := mant80(FP_MANT_WIDTH-1 downto FP_MANT_WIDTH-24);
        guard_bit := mant80(FP_MANT_WIDTH-25);
        sticky_bit := '0';
        for idx in 0 to FP_MANT_WIDTH-26 loop
          if mant80(idx) = '1' then
            sticky_bit := '1';
          end if;
        end loop;
        round_up := should_round_up(value(FP_WIDTH-1), sig_base(0), guard_bit, sticky_bit, mode);
        sig_round := resize(sig_base, sig_round'length);
        if round_up = '1' then
          sig_round := sig_round + 1;
        end if;
        if sig_round(sig_round'left) = '1' then
          exp32 := exp32 + 1;
          sig_base := sig_round(sig_round'left downto 1);
        else
          sig_base := sig_round(sig_base'range);
        end if;

        if exp32 >= 255 then
          case mode is
            when FP_RND_NEAREST =>
              bits32(30 downto 23) := (others => '1');
              bits32(22 downto 0) := (others => '0');
            when FP_RND_ZERO =>
              bits32(30 downto 23) := std_logic_vector(to_unsigned(254, 8));
              bits32(22 downto 0) := (others => '1');
            when FP_RND_MINUS_INF =>
              if value(FP_WIDTH-1) = '1' then
                bits32(30 downto 23) := (others => '1');
                bits32(22 downto 0) := (others => '0');
              else
                bits32(30 downto 23) := std_logic_vector(to_unsigned(254, 8));
                bits32(22 downto 0) := (others => '1');
              end if;
            when FP_RND_PLUS_INF =>
              if value(FP_WIDTH-1) = '0' then
                bits32(30 downto 23) := (others => '1');
                bits32(22 downto 0) := (others => '0');
              else
                bits32(30 downto 23) := std_logic_vector(to_unsigned(254, 8));
                bits32(22 downto 0) := (others => '1');
              end if;
          end case;
          return bits32;
        end if;

        bits32(30 downto 23) := std_logic_vector(to_unsigned(exp32, 8));
        bits32(22 downto 0) := std_logic_vector(sig_base(22 downto 0));
        return bits32;
      else
        -- Gradual underflow: right-shift significand into subnormal range.
        shift_total := 40 + (1 - exp32);
        sig_base := (others => '0');
        guard_bit := '0';
        sticky_bit := '0';
        if shift_total < FP_MANT_WIDTH then
          sig_base := shift_right(mant80, shift_total)(23 downto 0);
        end if;

        if shift_total > 0 and shift_total - 1 < FP_MANT_WIDTH then
          guard_bit := mant80(shift_total - 1);
        end if;
        sticky_hi := shift_total - 2;
        if sticky_hi > FP_MANT_WIDTH-1 then
          sticky_hi := FP_MANT_WIDTH-1;
        end if;
        for idx in 0 to FP_MANT_WIDTH-1 loop
          if idx <= sticky_hi then
            if mant80(idx) = '1' then
              sticky_bit := '1';
            end if;
          end if;
        end loop;

        round_up := should_round_up(value(FP_WIDTH-1), sig_base(0), guard_bit, sticky_bit, mode);
        sig_round := resize(sig_base, sig_round'length);
        if round_up = '1' then
          sig_round := sig_round + 1;
        end if;

        if sig_round(23) = '1' then
          bits32(30 downto 23) := std_logic_vector(to_unsigned(1, 8));
          bits32(22 downto 0) := (others => '0');
        else
          bits32(30 downto 23) := (others => '0');
          bits32(22 downto 0) := std_logic_vector(sig_round(22 downto 0));
        end if;
        return bits32;
      end if;
    end if;
  end function;

  function fp80_to_double(value : fp80_t; mode : fp_round_mode_t) return std_logic_vector is
    variable bits64 : std_logic_vector(63 downto 0) := (others => '0');
    variable exp80_u : unsigned(FP_EXP_WIDTH-1 downto 0) := unsigned(value(FP_WIDTH-2 downto FP_WIDTH-1-FP_EXP_WIDTH));
    variable frac80 : unsigned(FP_MANT_WIDTH-2 downto 0) := unsigned(value(FP_MANT_WIDTH-2 downto 0));
    variable mant80 : unsigned(FP_MANT_WIDTH-1 downto 0) := unsigned(value(FP_MANT_WIDTH-1 downto 0));
    variable exp80_i : integer := 0;
    variable exp64 : integer := 0;
    variable sig_base : unsigned(52 downto 0) := (others => '0');
    variable sig_round : unsigned(53 downto 0) := (others => '0');
    variable guard_bit : std_logic := '0';
    variable sticky_bit : std_logic := '0';
    variable round_up : std_logic := '0';
    variable shift_total : integer := 0;
    variable sticky_hi : integer := -1;
  begin
    bits64(63) := value(FP_WIDTH-1);
    exp80_i := to_integer(exp80_u);

    if exp80_u = 0 then
      -- fp80 subnormal: magnitude far below double range.
      -- Directed rounding away from zero produces minimum subnormal.
      if mant80 /= 0 then
        if (mode = FP_RND_PLUS_INF and value(FP_WIDTH-1) = '0') or
           (mode = FP_RND_MINUS_INF and value(FP_WIDTH-1) = '1') then
          bits64(0) := '1';
        end if;
      end if;
      return bits64;
    elsif exp80_u = FP_EXP_ALL_ONES then
      bits64(62 downto 52) := (others => '1');
      if frac80 /= 0 then
        bits64(51 downto 0) := value(FP_MANT_WIDTH-2 downto FP_MANT_WIDTH-53);
        if bits64(51 downto 0) = std_logic_vector(to_unsigned(0, 52)) then
          bits64(51) := '1';
        end if;
      end if;
      return bits64;
    else
      exp64 := exp80_i - FP_EXP_BIAS + 1023;
      if exp64 > 0 then
        sig_base := mant80(FP_MANT_WIDTH-1 downto FP_MANT_WIDTH-53);
        guard_bit := mant80(FP_MANT_WIDTH-54);
        sticky_bit := '0';
        for idx in 0 to FP_MANT_WIDTH-55 loop
          if mant80(idx) = '1' then
            sticky_bit := '1';
          end if;
        end loop;
        round_up := should_round_up(value(FP_WIDTH-1), sig_base(0), guard_bit, sticky_bit, mode);
        sig_round := resize(sig_base, sig_round'length);
        if round_up = '1' then
          sig_round := sig_round + 1;
        end if;
        if sig_round(sig_round'left) = '1' then
          exp64 := exp64 + 1;
          sig_base := sig_round(sig_round'left downto 1);
        else
          sig_base := sig_round(sig_base'range);
        end if;

        if exp64 >= 2047 then
          case mode is
            when FP_RND_NEAREST =>
              bits64(62 downto 52) := (others => '1');
              bits64(51 downto 0) := (others => '0');
            when FP_RND_ZERO =>
              bits64(62 downto 52) := std_logic_vector(to_unsigned(2046, 11));
              bits64(51 downto 0) := (others => '1');
            when FP_RND_MINUS_INF =>
              if value(FP_WIDTH-1) = '1' then
                bits64(62 downto 52) := (others => '1');
                bits64(51 downto 0) := (others => '0');
              else
                bits64(62 downto 52) := std_logic_vector(to_unsigned(2046, 11));
                bits64(51 downto 0) := (others => '1');
              end if;
            when FP_RND_PLUS_INF =>
              if value(FP_WIDTH-1) = '0' then
                bits64(62 downto 52) := (others => '1');
                bits64(51 downto 0) := (others => '0');
              else
                bits64(62 downto 52) := std_logic_vector(to_unsigned(2046, 11));
                bits64(51 downto 0) := (others => '1');
              end if;
          end case;
          return bits64;
        end if;

        bits64(62 downto 52) := std_logic_vector(to_unsigned(exp64, 11));
        bits64(51 downto 0) := std_logic_vector(sig_base(51 downto 0));
        return bits64;
      else
        shift_total := 11 + (1 - exp64);
        sig_base := (others => '0');
        guard_bit := '0';
        sticky_bit := '0';
        if shift_total < FP_MANT_WIDTH then
          sig_base := shift_right(mant80, shift_total)(52 downto 0);
        end if;

        if shift_total > 0 and shift_total - 1 < FP_MANT_WIDTH then
          guard_bit := mant80(shift_total - 1);
        end if;
        sticky_hi := shift_total - 2;
        if sticky_hi > FP_MANT_WIDTH-1 then
          sticky_hi := FP_MANT_WIDTH-1;
        end if;
        for idx in 0 to FP_MANT_WIDTH-1 loop
          if idx <= sticky_hi then
            if mant80(idx) = '1' then
              sticky_bit := '1';
            end if;
          end if;
        end loop;

        round_up := should_round_up(value(FP_WIDTH-1), sig_base(0), guard_bit, sticky_bit, mode);
        sig_round := resize(sig_base, sig_round'length);
        if round_up = '1' then
          sig_round := sig_round + 1;
        end if;

        if sig_round(52) = '1' then
          bits64(62 downto 52) := std_logic_vector(to_unsigned(1, 11));
          bits64(51 downto 0) := (others => '0');
        else
          bits64(62 downto 52) := (others => '0');
          bits64(51 downto 0) := std_logic_vector(sig_round(51 downto 0));
        end if;
        return bits64;
      end if;
    end if;
  end function;

  function decode_src_kind(bits : std_logic_vector(2 downto 0)) return fpu_src_kind_t is
  begin
    case bits is
      when "000" => return FPU_SRC_FPM;
      when "001" => return FPU_SRC_MEM_INTEGER;
      when "010" => return FPU_SRC_MEM_SINGLE;
      when "011" => return FPU_SRC_MEM_DOUBLE;
      when "100" => return FPU_SRC_MEM_EXTENDED;
      when others => return FPU_SRC_MEM_PACKED;
    end case;
  end function;

  function decode_ea_mode(bits : std_logic_vector(4 downto 0)) return ea_mode_t is
  begin
    case bits is
      when "00000" => return EA_MODE_DN_AN;
      when "00001" => return EA_MODE_AN_INDIRECT;
      when "00010" => return EA_MODE_AN_POSTINC;
      when "00011" => return EA_MODE_AN_PREDEC;
      when "00100" => return EA_MODE_D16_AN_PC;
      when "00101" => return EA_MODE_ABS_W;
      when "00110" => return EA_MODE_ABS_L;
      when "00111" => return EA_MODE_IMMEDIATE;
      when "01000" => return EA_MODE_D8_AN_PC_XN;
      when "01001" => return EA_MODE_D16_AN_PC_XN;
      when "01010" => return EA_MODE_B;
      when "01011" => return EA_MODE_D16_B;
      when "01100" => return EA_MODE_D32_B;
      when "01101" => return EA_MODE_B_INDIRECT_I;
      when "01110" => return EA_MODE_B_INDIRECT_I_D16;
      when "01111" => return EA_MODE_B_INDIRECT_I_D32;
      when "10000" => return EA_MODE_D16_B_INDIRECT_I;
      when "10001" => return EA_MODE_D16_B_INDIRECT_I_D16;
      when "10010" => return EA_MODE_D16_B_INDIRECT_I_D32;
      when "10011" => return EA_MODE_D32_B_INDIRECT_I;
      when "10100" => return EA_MODE_D32_B_INDIRECT_I_D16;
      when others  => return EA_MODE_D32_B_INDIRECT_I_D32;
    end case;
  end function;

  function decode_cycle_case(bits : std_logic_vector(1 downto 0)) return ea_cycle_case_t is
  begin
    case bits is
      when "00" => return EA_CYCLE_BEST;
      when "01" => return EA_CYCLE_CACHE;
      when others => return EA_CYCLE_WORST;
    end case;
  end function;

  function compare_fp80_ordered(a : fp80_t; b : fp80_t) return integer is
    variable a_sign : std_logic := a(FP_WIDTH-1);
    variable b_sign : std_logic := b(FP_WIDTH-1);
    variable a_exp  : unsigned(FP_EXP_WIDTH-1 downto 0);
    variable b_exp  : unsigned(FP_EXP_WIDTH-1 downto 0);
    variable a_mant : unsigned(FP_MANT_WIDTH-1 downto 0);
    variable b_mant : unsigned(FP_MANT_WIDTH-1 downto 0);
    variable mag_cmp : integer := 0;
  begin
    a_exp := unsigned(a(FP_WIDTH-2 downto FP_WIDTH-1-FP_EXP_WIDTH));
    b_exp := unsigned(b(FP_WIDTH-2 downto FP_WIDTH-1-FP_EXP_WIDTH));
    a_mant := unsigned(a(FP_MANT_WIDTH-1 downto 0));
    b_mant := unsigned(b(FP_MANT_WIDTH-1 downto 0));

    if fp80_is_zero(a) and fp80_is_zero(b) then
      return 0;
    end if;

    if a_sign /= b_sign then
      if a_sign = '1' then
        return -1;
      end if;
      return 1;
    end if;

    if a_exp > b_exp then
      mag_cmp := 1;
    elsif a_exp < b_exp then
      mag_cmp := -1;
    elsif a_mant > b_mant then
      mag_cmp := 1;
    elsif a_mant < b_mant then
      mag_cmp := -1;
    else
      mag_cmp := 0;
    end if;

    if a_sign = '1' then
      return -mag_cmp;
    end if;
    return mag_cmp;
  end function;

  function fpsr_cc_from_result(value : fp80_t) return std_logic_vector is
    variable cc_bits : std_logic_vector(3 downto 0) := (others => '0');
  begin
    -- Data-type classification bits (mutually exclusive).
    if fp80_is_nan(value) then
      cc_bits(0) := '1';
    elsif fp80_is_inf(value) then
      cc_bits(1) := '1';
    elsif fp80_is_zero(value) then
      cc_bits(2) := '1';
    end if;
    -- N bit always reflects sign independently (datasheet Table 2-1).
    cc_bits(3) := value(FP_WIDTH-1);
    return cc_bits;
  end function;

  function fp80_exp_is_zero_nonzero_mant(value : fp80_t) return boolean is
    variable exp_bits : unsigned(FP_EXP_WIDTH-1 downto 0) := (others => '0');
    variable mant_bits : unsigned(FP_MANT_WIDTH-1 downto 0) := (others => '0');
  begin
    exp_bits := unsigned(value(FP_WIDTH-2 downto FP_WIDTH-1-FP_EXP_WIDTH));
    mant_bits := unsigned(value(FP_MANT_WIDTH-1 downto 0));
    return exp_bits = 0 and mant_bits /= 0;
  end function;

  function fpsr_cc_from_compare(a : fp80_t; b : fp80_t) return std_logic_vector is
    variable cc_bits : std_logic_vector(3 downto 0) := (others => '0');
    variable cmp : integer := 0;
  begin
    if fp80_is_nan(a) or fp80_is_nan(b) then
      cc_bits(0) := '1';
      return cc_bits;
    end if;

    cmp := compare_fp80_ordered(a, b);
    if cmp = 0 then
      cc_bits(2) := '1';
    elsif cmp < 0 then
      cc_bits(3) := '1';
    end if;
    return cc_bits;
  end function;

  function normalize_fcc_condition(condition_sel : std_logic_vector(5 downto 0)) return std_logic_vector is
    variable sel : std_logic_vector(5 downto 0) := (others => '0');
  begin
    -- Fold upper 32 condition codes (0x20-0x3F) to lower 32 (0x00-0x1F)
    -- per MC68881 architecture; bit 5 has no effect on condition semantics.
    sel := '0' & condition_sel(4 downto 0);
    return sel;
  end function;

  function is_signaling_fcc_condition(condition_sel : std_logic_vector(5 downto 0)) return boolean is
    variable sel : std_logic_vector(5 downto 0) := (others => '0');
  begin
    sel := normalize_fcc_condition(condition_sel);
    -- 0x10..0x1F are the "with NAN exception" signaling condition variants.
    return sel(4) = '1';
  end function;

  function is_conditional_prog_op(op_sel : fpu_op_t) return boolean is
  begin
    return op_sel = FPU_OP_FSCC or op_sel = FPU_OP_FBCC or op_sel = FPU_OP_FDBCC or op_sel = FPU_OP_FTRAPCC;
  end function;

  function eval_fcc_condition(
    condition_sel : std_logic_vector(5 downto 0);
    cc_bits : std_logic_vector(3 downto 0)
  ) return std_logic is
    variable nan_set : boolean := false;
    variable inf_set : boolean := false;
    variable zero_set : boolean := false;
    variable neg_set : boolean := false;
    variable unordered : boolean := false;
    variable ordered : boolean := false;
    variable greater_than : boolean := false;
    variable less_than : boolean := false;
    variable equal_to : boolean := false;
    variable sel : std_logic_vector(5 downto 0);
  begin
    nan_set := cc_bits(0) = '1';
    inf_set := cc_bits(1) = '1';
    zero_set := cc_bits(2) = '1';
    neg_set := cc_bits(3) = '1';
    unordered := nan_set;
    ordered := not unordered;
    equal_to := ordered and zero_set;
    greater_than := ordered and (not zero_set) and (not neg_set);
    less_than := ordered and neg_set and (not zero_set);

    sel := normalize_fcc_condition(condition_sel);
    case sel is
      when "000000" => return '0'; -- F
      when "000001" => if equal_to then return '1'; else return '0'; end if; -- EQ
      when "000010" => if greater_than then return '1'; else return '0'; end if; -- OGT
      when "000011" => if greater_than or equal_to then return '1'; else return '0'; end if; -- OGE
      when "000100" => if less_than then return '1'; else return '0'; end if; -- OLT
      when "000101" => if less_than or equal_to then return '1'; else return '0'; end if; -- OLE
      when "000110" => if greater_than or less_than then return '1'; else return '0'; end if; -- OGL
      when "000111" => if ordered then return '1'; else return '0'; end if; -- OR
      when "001000" => if unordered then return '1'; else return '0'; end if; -- UN
      when "001001" => if unordered or equal_to then return '1'; else return '0'; end if; -- UEQ
      when "001010" => if unordered or greater_than then return '1'; else return '0'; end if; -- UGT
      when "001011" => if unordered or greater_than or equal_to then return '1'; else return '0'; end if; -- UGE
      when "001100" => if unordered or less_than then return '1'; else return '0'; end if; -- ULT
      when "001101" => if unordered or less_than or equal_to then return '1'; else return '0'; end if; -- ULE
      when "001110" => if not equal_to then return '1'; else return '0'; end if; -- NE
      when "001111" => return '1'; -- T
      when "010000" => return '0'; -- SF
      when "010001" => if equal_to then return '1'; else return '0'; end if; -- SEQ
      when "010010" => if greater_than then return '1'; else return '0'; end if; -- GT
      when "010011" => if greater_than or equal_to then return '1'; else return '0'; end if; -- GE
      when "010100" => if less_than then return '1'; else return '0'; end if; -- LT
      when "010101" => if less_than or equal_to then return '1'; else return '0'; end if; -- LE
      when "010110" => if greater_than or less_than then return '1'; else return '0'; end if; -- GL
      when "010111" => if greater_than or less_than or equal_to then return '1'; else return '0'; end if; -- GLE
      when "011000" => if unordered then return '1'; else return '0'; end if; -- NGLE
      when "011001" => if unordered or equal_to then return '1'; else return '0'; end if; -- NGL
      when "011010" => if unordered or greater_than then return '1'; else return '0'; end if; -- NLE
      when "011011" => if unordered or greater_than or equal_to then return '1'; else return '0'; end if; -- NLT
      when "011100" => if unordered or less_than then return '1'; else return '0'; end if; -- NGE
      when "011101" => if unordered or less_than or equal_to then return '1'; else return '0'; end if; -- NGT
      when "011110" => if not equal_to then return '1'; else return '0'; end if; -- SNE
      when others   => return '1'; -- ST
    end case;
  end function;

begin
  -- Shared format converters — single instance each, driven by conv_fp_src.
  -- Source mux: CIR path uses cir_dst_reg_idx, FMOVE path uses move_cfg src_idx.
  conv_fp_src <= fp_reg_file_reg(cir_dst_reg_idx)
                 when cir_state_reg = CIR_XFER_DST
                 else fp_reg_file_reg(move_cfg_decoded_reg.src_idx);
  conv_single_out <= fp80_to_single(conv_fp_src, round_mode);
  conv_double_out <= fp80_to_double(conv_fp_src, round_mode);

  bus_write_pin <= '1' when (cs_n = '0' and as_n = '0' and ds_n = '0' and rw = '0') else '0';
  bus_read_pin  <= '1' when (cs_n = '0' and as_n = '0' and ds_n = '0' and rw = '1') else '0';

  -- ---------------------------------------------------------------------
  -- 8-bit port byte-lane adapter (MC68881UM 10.1.3, Figure 10-2).
  --
  -- With SIZE low every CIR access moves ONE byte, selected by the address
  -- pins, and a multi-byte item (16-bit CIR, 32-bit CIR, byte/word immediate)
  -- is transferred MSB first across consecutive byte addresses.  The core
  -- itself always sees whole items, so this adapter:
  --   * assembles written bytes and hands the core one write pulse, carrying
  --     the whole item, on the item's final byte;
  --   * slices the core's read word into bytes and pulses the core-visible
  --     read strobe only on the item's final byte, so read side effects
  --     (operand word advance, Save/Response read-done) fire once per item;
  --   * clears A1 in the register code for the 32-bit CIRs, where {A1,A0}
  --     select the byte instead of being part of the register select.
  -- Items are low-aligned in the core's d_in_i/d_out_core (16-bit CIRs in
  -- bits 15:0, immediates in bits 7:0 / 15:0), exactly as for 32-bit hosts.
  --
  -- Legacy map (datasheet_cir_map_g false): active on 8-bit ports only, for
  -- the CIR codes (a_in 0..15 plus Restore) while cir_mode_reg = '1'.
  -- Peripheral-mode registers and the legacy-only codes 16..27/29..31 keep the
  -- repeat-the-whole-word-per-beat behaviour.  Response/Save live at codes
  -- 13/12 there, which alias the upper half of Instruction Address, so 8-bit
  -- host writes of Instruction Address are not supported in that map.
  --
  -- Datasheet map (datasheet_cir_map_g true): active for every port width in
  -- CIR mode, decoding the Table 9-1 geometry on A4..A1, and placing data per
  -- MC68881UM 10.1.1-10.1.3.  Each beat moves a chunk of bl_c bytes:
  --   * 32-bit port: the whole item in one beat, left-aligned (16-bit CIRs and
  --     word immediates on D31-D16, byte immediates on D31-D24); a Register
  --     Select read drives D15-D0 high.
  --   * 16-bit port: 16-bit units on D15-D0 when A4=1 and A1=1, else D31-D16;
  --     a 32-bit item takes two beats, A1=0 (bits 31-16) then A1=1 (15-0),
  --     so the odd codes 9/13/15 fold onto their 32-bit CIR.
  --   * 8-bit port: Figure 10-2 byte lanes, as for the legacy map.
  -- Read chunks are replicated across the bus.
  -- ---------------------------------------------------------------------
  bl_geometry : process(a_in, a0_in, size_n, rw, cir_mode_reg, cir_mode_dec, bl_imm_n_reg)
    variable code : integer range 0 to 31;
    variable n    : natural range 1 to 4;
    variable fold : std_logic;
    variable act  : std_logic;
    variable k    : natural range 0 to 3;
    variable w    : natural range 1 to 4;
    variable c    : natural range 1 to 4;
  begin
    n    := 2;
    fold := '0';
    act  := '1';
    if size_n = '0' then
      w := 1;
    elsif a0_in = '0' then
      w := 2;
    else
      w := 4;
    end if;
    if datasheet_cir_map_g then
      -- Table 9-1 geometry on A4..A1 only (a_in(4) is not a CIR address bit).
      code := to_integer(unsigned(a_in(3 downto 0)));
      case code is
        when 0 to 7 | 10 to 11 =>
          n := 2;                     -- 16-bit CIRs (incl. Register Select)
        when others =>
          n := 4;                     -- Operand, Instruction/Operand Address
          fold := '1';
      end case;
    else
      code := to_integer(unsigned(a_in));
      case code is
        when 0 to 7 =>
          n := 2;                     -- 16-bit CIRs; A1 is part of the code
        when 8 to 11 | 14 to 15 =>
          n := 4;                     -- Operand, Register Select, Operand Address
          fold := '1';
        when 12 =>
          if rw = '1' then
            n := 2;                   -- Save (read)
          else
            n := 4;                   -- Instruction Address (write)
          end if;
        when 13 =>
          n := 2;                     -- Response
        when 28 =>
          n := 2;                     -- Restore
        when others =>
          act := '0';
      end case;
    end if;

    -- Byte/word immediate and destination operands are a single left-aligned
    -- unit of 1 or 2 bytes.  The width comes from bl_imm_n_reg, a registered
    -- summary of the dialog state (see bl_imm_proc) so that the strobe gating
    -- below depends only on the bus pins and one flop, not on the dialog FSM.
    if code = 8 or code = 9 then      -- Operand CIR in both maps
      n := bl_imm_n_reg;
    end if;

    -- Bytes per beat: one on an 8-bit port (the only width the legacy map
    -- adapts); in the datasheet map up to the port width.
    c := 1;
    if datasheet_cir_map_g and w > 1 then
      if n < w then c := n; else c := w; end if;
      -- 32-bit port: a 32-bit CIR is one beat at its even code; the odd
      -- codes 9/13/15 stay undecoded there.
      if w = 4 then fold := '0'; end if;
    end if;

    -- Index of the beat's first byte within the item (Figure 10-2: lane k
    -- carries D31-24 for k=0 down to D7-0 for k=3).
    k := 0;
    if c = 1 then
      if n = 4 then
        if a_in(0) = '1' then k := 2; end if;
        if a0_in = '1' then k := k + 1; end if;
      elsif n = 2 then
        if a0_in = '1' then k := 1; end if;
      end if;
    elsif c = 2 and n = 4 then
      if a_in(0) = '1' then k := 2; end if;  -- 16-bit port: A1 selects the half
    end if;

    if datasheet_cir_map_g then
      if cir_mode_dec = '1' then
        bl_active <= act;
      else
        bl_active <= '0';
      end if;
    elsif size_n = '0' and cir_mode_reg = '1' then
      bl_active <= act;
    else
      bl_active <= '0';
    end if;
    bl_n    <= n;
    bl_fold <= fold;
    bl_k    <= k;
    bl_w    <= w;
    bl_c    <= c;
    if w = 2 and a_in(3) = '1' and a_in(0) = '1' then
      bl_lo16 <= '1';
    else
      bl_lo16 <= '0';
    end if;
    if w = 4 and code = 10 then
      bl_rsel32 <= '1';
    else
      bl_rsel32 <= '0';
    end if;
    if k + c = n then
      bl_last <= '1';
    else
      bl_last <= '0';
    end if;
  end process;

  -- Write byte arrives on the lane selected by k.
  with bl_k select bl_lane_byte <=
    d_in(31 downto 24) when 0,
    d_in(23 downto 16) when 1,
    d_in(15 downto 8)  when 2,
    d_in(7 downto 0)   when others;

  -- Remember bytes 0..2 of the item as they arrive.
  bl_capture : process(clk)
  begin
    if rising_edge(clk) then
      if bl_active = '1' and bus_write_pin = '1' then
        if bl_c = 1 then
          case bl_k is
            when 0 => bl_bytes(23 downto 16) <= bl_lane_byte;
            when 1 => bl_bytes(15 downto 8)  <= bl_lane_byte;
            when 2 => bl_bytes(7 downto 0)   <= bl_lane_byte;
            when others => null;
          end case;
        elsif bl_c = 2 and bl_k = 0 then
          bl_bytes(23 downto 8) <= bl_chunk(15 downto 0);   -- 16-bit port, high half
        end if;
      end if;
    end if;
  end process;

  -- Registered item width for the Operand CIR in a memory-format transfer:
  -- 1 byte for a byte operand, 2 for a word operand, otherwise 4.  Only
  -- memory-format cpGEN/FMOVE dialogs carry a format code (command bits 15:14
  -- = "01"); control-register moves reuse those bits as a register select.
  -- The dialog enters a transfer state at least a clock before the host can
  -- access the Operand CIR, so the one-clock register delay is not visible.
  -- The width is frozen while a bus access is open: the dialog leaves the
  -- transfer state about two clocks after DSACK, and a host still holding
  -- the read must keep seeing the same lanes.
  bl_imm_proc : process(clk)
  begin
    if rising_edge(clk) then
      if start_access = '0' then
        bl_imm_n_reg <= 4;
        if cir_command_reg(15 downto 14) = "01" and
           (cir_state_reg = CIR_XFER_SRC or cir_state_reg = CIR_XFER_SRC_WAIT or
            cir_state_reg = CIR_XFER_SRC_WAIT2 or cir_state_reg = CIR_XFER_DST or
            cir_state_reg = CIR_XFER_DST_WAIT) then
          if cir_src_fmt = CIR_SRC_BYTE then
            bl_imm_n_reg <= 1;
          elsif cir_src_fmt = CIR_SRC_WORD then
            bl_imm_n_reg <= 2;
          end if;
        end if;
      end if;
    end if;
  end process;

  -- This beat's bytes, right-aligned, taken from the lanes of section 10.1.
  bl_chunk_proc : process(bl_w, bl_c, bl_lo16, bl_lane_byte, d_in)
    variable h : std_logic_vector(15 downto 0);
  begin
    if bl_w = 1 then
      bl_chunk <= x"000000" & bl_lane_byte;
    elsif bl_w = 2 then
      if bl_lo16 = '1' then h := d_in(15 downto 0); else h := d_in(31 downto 16); end if;
      if bl_c = 1 then
        bl_chunk <= x"000000" & h(15 downto 8);
      else
        bl_chunk <= x"0000" & h;
      end if;
    else
      if bl_c = 1 then
        bl_chunk <= x"000000" & d_in(31 downto 24);
      elsif bl_c = 2 then
        bl_chunk <= x"0000" & d_in(31 downto 16);
      else
        bl_chunk <= d_in;
      end if;
    end if;
  end process;

  bl_item <= bl_bytes(23 downto 16) & bl_bytes(15 downto 8) & bl_bytes(7 downto 0) & bl_lane_byte
               when (bl_n = 4 and bl_c = 1) else
             bl_bytes(23 downto 8) & bl_chunk(15 downto 0)
               when (bl_n = 4 and bl_c = 2 and bl_k = 2) else
             x"0000" & bl_bytes(23 downto 16) & bl_lane_byte
               when (bl_n = 2 and bl_c = 1) else
             bl_chunk;

  d_in_i <= bl_item when bl_active = '1' else d_in;
  addr_pin <= unsigned(a_in(4 downto 1) & '0') when (bl_active = '1' and bl_fold = '1')
              else unsigned(a_in);
  cir_mode_dec <= cir_mode_hold_reg when (datasheet_cir_map_g and start_access = '1')
                  else cir_mode_reg;
  cir_mode_hold_proc : process(clk, reset_n)
  begin
    if reset_n = '0' then
      cir_mode_hold_reg <= '1';
    elsif rising_edge(clk) then
      cir_mode_hold_reg <= cir_mode_dec;
    end if;
  end process;
  ds_decode <= '1' when (datasheet_cir_map_g and cir_mode_dec = '1') else '0';

  -- Table 9-1 decode (datasheet_cir_map_g, CIR mode only).  The CIR code on
  -- A4..A1 is translated, per direction, onto the internal handler code that
  -- already implements it; reserved codes and wrong-direction accesses become
  -- ADDR_INT_NONE (reads 0, writes ignored).  a_in(4) is not a CIR address bit
  -- and is ignored, so the 16-code block aliases.  A write to Response (code 0)
  -- keeps the legacy CIR/peripheral mode escape (d(0)=0 leaves CIR mode).
  -- With the generic off, or in peripheral mode, addr = addr_pin unchanged.
  ds_translate : process(addr_pin, rw, ds_decode)
    variable c : natural range 0 to 15;
  begin
    addr <= addr_pin;
    if ds_decode = '1' then
      c := to_integer(addr_pin(3 downto 0));
      addr <= ADDR_INT_NONE;
      case c is
        when 0 =>
          addr <= ADDR_CIR_RESPONSE;
        when 1 =>
          if rw = '0' then addr <= CIR_ADDR_CONTROL; end if;
        when 2 =>
          if rw = '1' then addr <= ADDR_CIR_SAVE; end if;
        when 3 =>
          addr <= ADDR_CIR_RESTORE;
        when 4 | 5 | 7 =>
          if rw = '0' then addr <= '0' & addr_pin(3 downto 0); end if;
        when 8 =>
          addr <= CIR_ADDR_OPERAND;
        when 10 =>
          if rw = '1' then addr <= ADDR_INT_REGSELECT; end if;
        when 12 =>
          if rw = '0' then addr <= CIR_ADDR_INSTADDR; end if;
        when 14 =>
          addr <= ADDR_INT_OPADDR;
        when others =>
          null;                       -- 6, 11 reserved; 9/13/15 until Step 7
      end case;
    end if;
  end process;
  bus_write <= bus_write_pin when (bl_active = '0' or bl_last = '1') else '0';
  bus_read  <= bus_read_pin  when (bl_active = '0' or bl_last = '1') else '0';

  -- Read byte: slice byte k out of the low-aligned n-byte item and drive it
  -- on every lane (the board ties D31/D23/D15/D7 etc. together for an 8-bit
  -- port, so the byte is visible whichever lane the host samples).
  bl_read_byte : process(bl_n, bl_k, bl_c, bl_rsel32, d_out_core)

    variable lsb      : natural range 0 to 24;
    variable b        : std_logic_vector(7 downto 0);
    variable h        : std_logic_vector(15 downto 0);
  begin
    lsb := 8 * (bl_n - 1 - bl_k);
    b := d_out_core(lsb + 7 downto lsb);
    bl_rbyte <= b;
    -- Datasheet map, 16/32-bit ports: the beat's 16-bit unit (bytes k, k+1)
    -- on both halves, or the whole item.
    if bl_k = 0 and bl_n = 4 then
      h := d_out_core(31 downto 16);
    else
      h := d_out_core(15 downto 0);
    end if;
    if bl_c = 1 then
      bl_rdrive <= b & b & b & b;
    elsif bl_c = 2 then
      if bl_rsel32 = '1' then
        bl_rdrive <= h & x"FFFF";           -- UM 10.1.1: D15-D0 driven high
      else
        bl_rdrive <= h & h;
      end if;
    else
      bl_rdrive <= d_out_core;
    end if;
  end process;
  d_out <= bl_rdrive when (bl_active = '1' and rw = '1')
           else d_out_core;
  -- START = CS + AS + (R/W · DS) (active low signals except R/W).
  start_access <= '1' when (cs_n = '0' and as_n = '0' and ((rw = '1' and ds_n = '0') or rw = '0')) else '0';

  -- Address classification is reused by bus read timing and decode logic.
  process(addr)
  begin
    access_class <= ACCESS_NONE;
    case addr is
      when ADDR_OPSEL | ADDR_OPA_L | ADDR_OPA_H | ADDR_OPA_E | ADDR_OPB_L | ADDR_OPB_H | ADDR_OPB_E =>
        access_class <= ACCESS_OPERAND;
      when ADDR_RES_L | ADDR_RES_H | ADDR_RES_E | ADDR_AUX_RES_L | ADDR_AUX_RES_H | ADDR_AUX_RES_E =>
        access_class <= ACCESS_RESULT;
      when ADDR_STATUS =>
        access_class <= ACCESS_STATUS;
      when ADDR_FPCR =>
        access_class <= ACCESS_FPCR;
      when ADDR_FPSR =>
        access_class <= ACCESS_FPSR;
      when ADDR_FPIAR =>
        access_class <= ACCESS_FPIAR;
      when ADDR_CIR_SAVE | ADDR_CIR_RESPONSE | ADDR_CIR_RESTORE =>
        access_class <= ACCESS_CIR;
      when ADDR_FRAME_CMD | ADDR_FRAME_W0 | ADDR_FRAME_W1 | ADDR_FRAME_W2 | ADDR_FRAME_W3 =>
        access_class <= ACCESS_FRAME;
      when ADDR_MOVE_CFG =>
        access_class <= ACCESS_MOVE;
      when ADDR_CYCLE_CFG0 | ADDR_CYCLE_CFG1 | ADDR_CYCLE_TOTAL =>
        access_class <= ACCESS_CFG;
      when others =>
        access_class <= ACCESS_NONE;
    end case;
  end process;

  -- CIR is active when the mode register is set OR the FSM is running.
  cir_active <= '1' when (cir_mode_reg = '1' or cir_state_reg /= CIR_IDLE) else '0';

  sync_read <= '1' when (bus_read_pin = '1' and
                         (access_class = ACCESS_CIR or cir_state_reg = CIR_SAVE_FRAME or
                          (addr = CIR_ADDR_OPERAND and
                           (cir_state_reg = CIR_XFER_DST or cir_state_reg = CIR_XFER_DST_WAIT)))) else '0';
  -- FPCR mode control: bits 7-6 precision, 5-4 rounding mode.
  round_mode <= decode_round_mode(fpcr_reg(5 downto 4));
  round_prec <= decode_round_prec(fpcr_reg(7 downto 6));
  -- Peripheral OPSEL decode.  It is only consumed on a write with
  -- addr = ADDR_OPSEL, and it feeds op_issue_pulse and the micro-cycle count in
  -- the same clock.  With the datasheet map the port adapter is only active in
  -- CIR mode, where ds_translate never produces ADDR_OPSEL, so d_in_i = d_in on
  -- every write that uses this decode.  Reading the raw pins there keeps the
  -- adapter's width/steering logic (bl_imm_n_reg -> bl_item) off the
  -- OPSEL -> micro_remaining path.  The legacy map can reach ADDR_OPSEL with
  -- the 8-bit adapter active (CIR address 0), so it keeps d_in_i.
  op_sel_write_decoded <= decode_op_sel_word(d_in) when datasheet_cir_map_g
                          else decode_op_sel_word(d_in_i);
  op_class_write_decoded <= op_class(op_sel_write_decoded);
  conditional_prog_op_write <= '1' when is_conditional_prog_op(op_sel_write_decoded) else '0';
  -- CIR: combinational decode of command word opcode bits [6:0] to fpu_op_t.
  cir_decoded_op <= cir_decode_cpgen_opcode(cir_command_reg);

  -- Busy frame save/restore address routing (concurrent).
  -- Layout: 0-5 header, 6-11 operands, 12-37 ALU (26 words), 38-40 packed (3), 41-44 pad.
  -- FSAVE: map cir_save_word_idx to sub-unit save_addr.
  alu_save_addr    <= cir_save_word_idx - 12 when cir_save_word_idx >= 12 and cir_save_word_idx <= 37 else 0;
  packed_save_addr <= cir_save_word_idx - 38 when cir_save_word_idx >= 38 and cir_save_word_idx <= 40 else 0;
  -- FRESTORE: map cir_restore_word_idx to sub-unit restore_addr.
  alu_restore_addr    <= cir_restore_word_idx - 12 when cir_restore_word_idx >= 12 and cir_restore_word_idx <= 37 else 0;
  packed_restore_addr <= cir_restore_word_idx - 38 when cir_restore_word_idx >= 38 and cir_restore_word_idx <= 40 else 0;
  -- Restore data bus: shared between ALU and packed (only one writes at a time).
  alu_restore_data <= cir_restore_word_data;

  -- One-cycle launch pulse on the rising edge of an OPSEL write when engines
  -- are idle.  The opsel_write_prev_reg guard ensures sustained bus_write
  -- levels do not re-fire the pulse on subsequent clocks.
  op_issue_pulse <= '1' when (
    (bus_write = '1' and
     addr = ADDR_OPSEL and
     opsel_write_prev_reg = '0' and
     op_class_write_decoded /= OP_CLASS_NONE and
     micro_active_reg = '0' and
     frame_busy_reg = '0' and
     busy = '0' and
     not (conditional_prog_op_write = '1' and cir_response_pending_reg = '1'))
    or
    (cir_launch_alu = '1')
    or
    (pending_launch_reg = '1')
  ) else '0';

  alu_inst : entity work.mc68881_alu
    generic map (
      fpu_lite => fpu_lite_g
    )
    port map (
      clk    => clk,
      reset_n => reset_n,
      start  => op_start_reg,
      op_sel => op_sel_reg,
      round_mode => round_mode,
      round_prec => round_prec,
      a_in   => operand_reg(0),
      b_in   => operand_reg(1),
      result => result,
      valid  => valid,
      busy   => busy,
      quotient_byte  => quotient_byte,
      quotient_valid => quotient_valid,
      aux_result => aux_result,
      aux_valid  => aux_valid,
      flag_divzero => alu_flag_divzero,
      packed_fp_mul_start  => packed_fp_mul_start,
      packed_fp_mul_a      => packed_fp_mul_a,
      packed_fp_mul_b      => packed_fp_mul_b,
      packed_fp_mul_done   => packed_fp_mul_done,
      packed_fp_mul_result => packed_fp_mul_result,
      packed_fp_add_start  => packed_fp_add_start,
      packed_fp_add_a      => packed_fp_add_a,
      packed_fp_add_b      => packed_fp_add_b,
      packed_fp_add_sub    => packed_fp_add_sub,
      packed_fp_add_done   => packed_fp_add_done,
      packed_fp_add_result => packed_fp_add_result,
      save_req       => alu_save_req_reg,
      save_data      => alu_save_data,
      save_addr      => alu_save_addr,
      restore_req    => alu_restore_req_reg,
      restore_data   => alu_restore_data,
      restore_addr   => alu_restore_addr,
      restore_wr     => alu_restore_wr_reg
    );

  -- Bus/register process:
  -- 1) latches operand/control writes
  -- 2) updates FPSR exception bits from completed results
  -- 3) services frame save/restore state.
  bus_frame_proc : process(clk, reset_n)
    variable status_frame_word : std_logic_vector(31 downto 0);
    variable exc_flags : std_logic_vector(7 downto 0);
    variable exc_status_byte : std_logic_vector(7 downto 0);
    variable accrued_exc_byte : std_logic_vector(7 downto 0);
    variable cc_bits : std_logic_vector(3 downto 0);
    variable exc_policy : op_exception_policy_t;
    variable a_zero : boolean;
    variable b_zero : boolean;
    variable a_inf  : boolean;
    variable b_inf  : boolean;
    variable a_nan  : boolean;
    variable b_nan  : boolean;
    variable res_zero : boolean;
    variable res_inf  : boolean;
    variable res_nan  : boolean;
    variable res_subnormal : boolean;
    variable aexc_combined : std_logic_vector(7 downto 0);
    variable class_opa : fp80_t := (others => '0');
    variable class_opb : fp80_t := FP80_CLASSIFY_ONE;
    variable class_result : fp80_t := (others => '0');
    variable class_divzero : std_logic := '0';
    variable class_force_overflow : std_logic := '0';
    variable class_force_underflow : std_logic := '0';
    variable class_force_inexact : std_logic := '0';
    variable class_force_invalid : std_logic := '0';
    variable class_force_bsun : std_logic := '0';
    variable cir_source_val : fp80_t := (others => '0');
  begin
    if reset_n = '0' then
      op_sel_reg <= FPU_OP_NOP;
      operand_reg <= (others => (others => '0'));
      operand_hi16_reg <= (others => (others => '0'));
      fpcr_reg <= (others => '0');
      fpsr_reg <= (others => '0');
      fpiar_reg <= (others => '0');
      move_cfg_reg <= (others => '0');
      move_cfg_decoded_reg <= move_cfg_default;
      src_kind_reg <= FPU_SRC_FPM;
      ea_mode_reg <= EA_MODE_DN_AN;
      cycle_case_reg <= EA_CYCLE_BEST;
      mc68020_src_reg <= '0';
      mc68020_dst_reg <= '0';
      packed_dynamic_k_reg <= '0';
      frame_mem_reg <= (others => (others => '0'));
      frame_busy_reg <= '0';
      frame_remaining_reg <= 0;
      frame_valid_reg <= '0';
      frame_restore_pending_reg <= '0';
      frame_start_save_reg <= '0';
      frame_start_restore_reg <= '0';
      fpu_initialized_reg <= '0';
      opsel_write_prev_reg <= '0';
      cir_restore_trigger <= '0';
    elsif rising_edge(clk) then
      frame_start_save_reg <= '0';
      frame_start_restore_reg <= '0';
      cir_restore_trigger <= '0';  -- One-shot: cleared each cycle, set by ADDR_CIR_RESTORE write
      -- Track OPSEL write level for edge detection in protocol violation check.
      if bus_write = '1' and addr = ADDR_OPSEL then
        opsel_write_prev_reg <= '1';
      else
        opsel_write_prev_reg <= '0';
      end if;

      if bus_write = '1' then
        case addr is
          when ADDR_OPSEL =>
            op_sel_reg <= op_sel_write_decoded;
          -- Addresses 1,4,5,14 have write-side overlap with CIR registers; skip
          -- when CIR active.  (7,8 also overlap but are read-only in peripheral mode.)
          when ADDR_OPA_L =>
            if cir_active = '0' then
              operand_reg(0)(FP80_RESULT_LO_WIDTH-1 downto 0) <= d_in_i;
            end if;
          when ADDR_OPA_H =>
            operand_reg(0)(FP80_RESULT_LO_WIDTH+FP80_RESULT_HI_WIDTH-1 downto FP80_RESULT_LO_WIDTH) <= d_in_i;
          when ADDR_OPA_E =>
            operand_reg(0)(FP_WIDTH-1 downto FP_WIDTH-FP80_RESULT_EX_WIDTH) <= d_in_i(FP80_RESULT_EX_WIDTH-1 downto 0);
            operand_hi16_reg(0) <= d_in_i(31 downto 16);
          when ADDR_OPB_L =>
            if cir_active = '0' then
              operand_reg(1)(FP80_RESULT_LO_WIDTH-1 downto 0) <= d_in_i;
            end if;
          when ADDR_OPB_H =>
            if cir_active = '0' then
              operand_reg(1)(FP80_RESULT_LO_WIDTH+FP80_RESULT_HI_WIDTH-1 downto FP80_RESULT_LO_WIDTH) <= d_in_i;
            end if;
          when ADDR_OPB_E =>
            operand_reg(1)(FP_WIDTH-1 downto FP_WIDTH-FP80_RESULT_EX_WIDTH) <= d_in_i(FP80_RESULT_EX_WIDTH-1 downto 0);
            operand_hi16_reg(1) <= d_in_i(31 downto 16);
          when ADDR_FPCR =>
            fpcr_reg(15 downto 0) <= d_in_i(15 downto 0);
            fpcr_reg(31 downto 16) <= (others => '0');
          when ADDR_FPSR =>
            if cir_active = '0' then
              fpsr_reg <= d_in_i;
            end if;
          when ADDR_FPIAR =>
            fpiar_reg <= d_in_i;
          when ADDR_CIR_SAVE =>
            fpiar_reg <= d_in_i;
          when ADDR_CIR_RESTORE =>
            -- Capture format word for FRESTORE dialog.
            cir_restore_fw_reg <= d_in_i(15 downto 0);
            cir_restore_trigger <= '1';
          when ADDR_MOVE_CFG =>
            move_cfg_reg <= d_in_i;
            move_cfg_decoded_reg <= decode_move_cfg(d_in_i);
          when ADDR_CYCLE_CFG0 =>
            src_kind_reg <= decode_src_kind(d_in_i(2 downto 0));
            ea_mode_reg <= decode_ea_mode(d_in_i(7 downto 3));
          when ADDR_CYCLE_CFG1 =>
            cycle_case_reg <= decode_cycle_case(d_in_i(1 downto 0));
            mc68020_src_reg <= d_in_i(2);
            mc68020_dst_reg <= d_in_i(3);
            packed_dynamic_k_reg <= d_in_i(4);
          when ADDR_FRAME_CMD =>
            if d_in_i(0) = '1' then
              frame_start_save_reg <= '1';
            end if;
            if d_in_i(1) = '1' then
              frame_start_restore_reg <= '1';
            end if;
          when ADDR_FRAME_W0 =>
            frame_mem_reg(0) <= d_in_i;
            frame_valid_reg <= '1';
          when ADDR_FRAME_W1 =>
            frame_mem_reg(1) <= d_in_i;
            frame_valid_reg <= '1';
          when ADDR_FRAME_W2 =>
            frame_mem_reg(2) <= d_in_i;
            frame_valid_reg <= '1';
          when ADDR_FRAME_W3 =>
            frame_mem_reg(3) <= d_in_i;
            frame_valid_reg <= '1';
          when others =>
            null;
        end case;
      end if;

      -- CIR launch: load operands (and op_sel for cpGEN) into ALU inputs.
      -- For monadic ops the ALU uses only a_in (operand_reg(0)) as the source,
      -- so we must place the source operand there (not the destination FP reg).
      -- For dyadic ops, operand_reg(0) = FPn (destination), operand_reg(1) = source.
      if cir_launch_alu = '1' then
        if cir_instr_type = CIR_TYPE_CPCOND or
           cir_instr_type = CIR_TYPE_CPBCC_W or
           cir_instr_type = CIR_TYPE_CPBCC_L then
          -- CIR conditional: load condition selector into operand A.
          operand_reg(0) <= (others => '0');
          operand_reg(0)(5 downto 0) <= cir_condition_reg;
        else
          op_sel_reg <= cir_decoded_op;
          -- Compute source value into variable for potential use in both slots.
          if cir_reg_to_reg = '1' then
            cir_source_val := fp_reg_file_reg(cir_src_reg_idx);
          else
            case cir_src_fmt is
              when CIR_SRC_LONG =>
                cir_source_val := fp80_from_int(
                  signed32_to_integer(cir_operand_staging(31 downto 0)));
              when CIR_SRC_SINGLE =>
                cir_source_val := fp80_from_single(
                  cir_operand_staging(31 downto 0));
              when CIR_SRC_EXTENDED =>
                if datasheet_cir_map_g then
                  cir_source_val := cir_operand_staging(31 downto 16) &
                                    cir_operand_staging(63 downto 32) &
                                    cir_operand_staging(95 downto 64);
                else
                  cir_source_val := cir_operand_staging(15 downto 0) &
                                    cir_operand_staging(63 downto 32) &
                                    cir_operand_staging(95 downto 64);
                end if;
              when CIR_SRC_WORD =>
                cir_source_val := fp80_from_int(
                  signed16_to_integer(cir_operand_staging(15 downto 0)));
              when CIR_SRC_DOUBLE =>
                cir_source_val := fp80_from_double(
                  cir_operand_staging(31 downto 0) &
                  cir_operand_staging(63 downto 32));
              when CIR_SRC_BYTE =>
                cir_source_val := fp80_from_int(
                  signed8_to_integer(cir_operand_staging(7 downto 0)));
              when CIR_SRC_PACKED =>
                cir_source_val := packed96_to_fp80_fast(
                  cir_operand_staging(31 downto 0) &
                  cir_operand_staging(63 downto 32) &
                  cir_operand_staging(95 downto 64),
                  fp_reg_file_reg(cir_dst_reg_idx));
              when others =>
                cir_source_val := (others => '0');
            end case;
          end if;
          operand_reg(1) <= cir_source_val;
          -- Monadic ops: ALU uses only a_in, so source goes to operand_reg(0).
          -- Dyadic ops: a_in = FPn (destination register), b_in = source.
          if op_is_monadic(cir_decoded_op) then
            operand_reg(0) <= cir_source_val;
          else
            operand_reg(0) <= fp_reg_file_reg(cir_dst_reg_idx);
          end if;
        end if;
      end if;

      -- MC68882 pending instruction auto-launch: mirrors cir_launch_alu but reads
      -- from pending_* registers. Only fires for cpGEN (arithmetic/move).
      if fpu_version_g = FPU_68882 and pending_launch_reg = '1' then
        op_sel_reg <= pending_decoded_op;
        if pending_reg_to_reg = '1' then
          cir_source_val := fp_reg_file_reg(pending_src_reg_idx_reg);
        else
          case pending_src_fmt_reg is
            when CIR_SRC_LONG =>
              cir_source_val := fp80_from_int(
                signed32_to_integer(pending_operand_staging(31 downto 0)));
            when CIR_SRC_SINGLE =>
              cir_source_val := fp80_from_single(
                pending_operand_staging(31 downto 0));
            when CIR_SRC_EXTENDED =>
              if datasheet_cir_map_g then
                cir_source_val := pending_operand_staging(31 downto 16) &
                                  pending_operand_staging(63 downto 32) &
                                  pending_operand_staging(95 downto 64);
              else
                cir_source_val := pending_operand_staging(15 downto 0) &
                                  pending_operand_staging(63 downto 32) &
                                  pending_operand_staging(95 downto 64);
              end if;
            when CIR_SRC_WORD =>
              cir_source_val := fp80_from_int(
                signed16_to_integer(pending_operand_staging(15 downto 0)));
            when CIR_SRC_DOUBLE =>
              cir_source_val := fp80_from_double(
                pending_operand_staging(31 downto 0) &
                pending_operand_staging(63 downto 32));
            when CIR_SRC_BYTE =>
              cir_source_val := fp80_from_int(
                signed8_to_integer(pending_operand_staging(7 downto 0)));
            when CIR_SRC_PACKED =>
              cir_source_val := packed96_to_fp80_fast(
                pending_operand_staging(31 downto 0) &
                pending_operand_staging(63 downto 32) &
                pending_operand_staging(95 downto 64),
                fp_reg_file_reg(pending_dst_reg_idx_reg));
            when others =>
              cir_source_val := (others => '0');
          end case;
        end if;
        operand_reg(1) <= cir_source_val;
        if op_is_monadic(pending_decoded_op) then
          operand_reg(0) <= cir_source_val;
        else
          operand_reg(0) <= fp_reg_file_reg(pending_dst_reg_idx_reg);
        end if;
      end if;

      if ctrl_move_write_req_reg = '1' then
        case ctrl_move_sel_reg is
          when "00" =>
            fpcr_reg(15 downto 0) <= ctrl_move_data_reg(15 downto 0);
            fpcr_reg(31 downto 16) <= (others => '0');
          when "01" =>
            fpsr_reg <= ctrl_move_data_reg;
          when others =>
            fpiar_reg <= ctrl_move_data_reg;
        end case;
      end if;

      -- Exception classification is performed at operation-complete boundary
      -- (ALU valid or FMOVE conversion completion event).
      if valid = '1' or exc_event_valid_reg = '1' then
        exc_flags := (others => '0');
        exc_policy := op_exception_policy(last_op_sel_reg);
        if valid = '1' then
          class_opa := operand_reg(0);
          class_opb := operand_reg(1);
          class_result := result;
          class_divzero := alu_flag_divzero;
          class_force_overflow := '0';
          class_force_underflow := '0';
          class_force_inexact := '0';
          class_force_invalid := '0';
          class_force_bsun := '0';
        else
          class_opa := exc_event_opa_reg;
          class_opb := exc_event_opb_reg;
          class_result := exc_event_result_reg;
          class_divzero := exc_event_divzero_reg;
          class_force_overflow := exc_event_force_overflow_reg;
          class_force_underflow := exc_event_force_underflow_reg;
          class_force_inexact := exc_event_force_inexact_reg;
          class_force_invalid := exc_event_force_invalid_reg;
          class_force_bsun := exc_event_force_bsun_reg;
        end if;
        a_zero := fp80_is_zero(class_opa);
        b_zero := fp80_is_zero(class_opb);
        a_inf := fp80_is_inf(class_opa);
        b_inf := fp80_is_inf(class_opb);
        a_nan := fp80_is_nan(class_opa);
        b_nan := fp80_is_nan(class_opb);
        res_zero := fp80_is_zero(class_result);
        res_inf := fp80_is_inf(class_result);
        res_nan := fp80_is_nan(class_result);
        res_subnormal := fp80_exp_is_zero_nonzero_mant(class_result);

        -- SNAN: signaling NaN input triggers SNAN exception.
        if exc_policy.invalid_on_nan_inputs and
           (fp80_is_snan(class_opa) or fp80_is_snan(class_opb)) then
          exc_flags(FPSR_EXC_SNAN) := '1';
        end if;

        -- OPERR: domain error producing NaN result (not from NaN input propagation).
        if exc_policy.invalid_on_nan_result and res_nan and not a_nan and not b_nan then
          exc_flags(FPSR_EXC_OPERR) := '1';
        end if;

        if exc_policy.divzero_on_zero_divisor_nonzero_dividend then
          if b_zero and not a_zero then
            exc_flags(FPSR_EXC_DZ) := '1';
          end if;
        end if;

        -- Transcendental singularity: log(0) = -infinity is DZ, not OVERFLOW.
        if exc_policy.divzero_on_zero_input and a_zero then
          exc_flags(FPSR_EXC_DZ) := '1';
        end if;

        -- Trig/divrem unit explicit DZ flag (FLOGNP1(-1), FATANH(±1), etc.)
        if class_divzero = '1' then
          exc_flags(FPSR_EXC_DZ) := '1';
        end if;

        -- OPERR: 0/0, inf/inf, SQRT(negative), etc.
        if exc_policy.invalid_zero_over_zero and a_zero and b_zero then
          exc_flags(FPSR_EXC_OPERR) := '1';
        end if;

        if exc_policy.invalid_inf_over_inf and a_inf and b_inf then
          exc_flags(FPSR_EXC_OPERR) := '1';
        end if;

        if exc_policy.invalid_divisor_zero then
          if b_zero then
            exc_flags(FPSR_EXC_OPERR) := '1';
          end if;
        end if;

        if exc_policy.classify_overflow_underflow then
          if class_force_overflow = '1' then
            exc_flags(FPSR_EXC_OVFL) := '1';
          end if;

          if class_force_underflow = '1' then
            exc_flags(FPSR_EXC_UNFL) := '1';
          end if;

          if res_inf and not a_inf and not b_inf and not res_nan and
             exc_flags(FPSR_EXC_DZ) = '0' then
            exc_flags(FPSR_EXC_OVFL) := '1';
          end if;

          if (res_zero or res_subnormal) and not a_zero and not b_zero and not res_nan and not res_inf then
            exc_flags(FPSR_EXC_UNFL) := '1';
          end if;

          if exc_flags(FPSR_EXC_OVFL) = '1' or exc_flags(FPSR_EXC_UNFL) = '1'
             or class_force_inexact = '1' then
            exc_flags(FPSR_EXC_INEX2) := '1';
          end if;
        end if;

        -- class_force_invalid: packed BCD invalid, FGETEXP/FGETMAN infinity, etc.
        if class_force_invalid = '1' then
          exc_flags(FPSR_EXC_OPERR) := '1';
        end if;

        if class_force_bsun = '1' then
          exc_flags(FPSR_EXC_BSUN) := '1';
        end if;

        if exc_policy.update_exc_status then
          -- Datasheet Section 2.3.3: EXC byte is cleared then set per operation.
          exc_status_byte := exc_flags;
          fpsr_reg(FPSR_EXC_MSB downto FPSR_EXC_LSB) <= exc_status_byte;
        end if;

        if exc_policy.update_accumulated_exc then
          -- MC68881 AEXC combination rules (Table 2-2):
          -- AEXC has a separate 5-bit layout: IOP(4), OVFL(3), UNFL(2), DZ(1), INEX(0).
          aexc_combined := (others => '0');
          aexc_combined(FPSR_AEXC_IOP)  := exc_flags(FPSR_EXC_SNAN) or exc_flags(FPSR_EXC_OPERR);
          aexc_combined(FPSR_AEXC_OVFL) := exc_flags(FPSR_EXC_OVFL);
          aexc_combined(FPSR_AEXC_UNFL) := exc_flags(FPSR_EXC_UNFL) and
                                            (exc_flags(FPSR_EXC_INEX2) or exc_flags(FPSR_EXC_INEX1));
          aexc_combined(FPSR_AEXC_DZ)   := exc_flags(FPSR_EXC_DZ);
          aexc_combined(FPSR_AEXC_INEX) := exc_flags(FPSR_EXC_INEX2) or exc_flags(FPSR_EXC_INEX1) or
                                            exc_flags(FPSR_EXC_OVFL);
          accrued_exc_byte := fpsr_reg(FPSR_AEXC_MSB downto FPSR_AEXC_LSB);
          accrued_exc_byte := accrued_exc_byte or aexc_combined;
          fpsr_reg(FPSR_AEXC_MSB downto FPSR_AEXC_LSB) <= accrued_exc_byte;
        end if;

        -- BSUN updates FPSR EXC byte unconditionally (not gated by exception
        -- policy, since BSUN applies to program-control ops which use
        -- EXC_POLICY_NONE).
        if class_force_bsun = '1' then
          fpsr_reg(FPSR_EXC_LSB + FPSR_EXC_BSUN) <= '1';
        end if;

        if exc_policy.update_cc_from_compare then
          cc_bits := fpsr_cc_from_compare(class_opa, class_opb);
          fpsr_reg(FPSR_CC_NEG downto FPSR_CC_NAN) <= cc_bits;
        elsif exc_policy.update_cc_from_result then
          if exc_flags(FPSR_EXC_SNAN) = '1' or exc_flags(FPSR_EXC_OPERR) = '1' then
            cc_bits := (others => '0');
            cc_bits(0) := '1';
          else
            cc_bits := fpsr_cc_from_result(class_result);
          end if;
          fpsr_reg(FPSR_CC_NEG downto FPSR_CC_NAN) <= cc_bits;
        end if;

        if exc_policy.capture_fpiar_on_exception and exc_flags /= x"00" then
          fpiar_reg <= fpiar_issue_snapshot_reg;
        end if;

        if valid = '1' and quotient_valid = '1' then
          fpsr_reg(FPSR_QUOT_MSB downto FPSR_QUOT_LSB) <= quotient_byte;
        end if;
      end if;

      if op_issue_pulse = '1' then
        fpu_initialized_reg <= '1';
      end if;

      if frame_busy_reg = '1' then
        if frame_remaining_reg = 0 then
          frame_busy_reg <= '0';
          if frame_restore_pending_reg = '1' then
            if frame_mem_reg(0) = x"00000000" then
              -- Null frame: reset FPU state
              fpcr_reg <= (others => '0');
              fpsr_reg <= (others => '0');
              fpiar_reg <= (others => '0');
              fpu_initialized_reg <= '0';
            else
              -- Idle frame ($18): restore from W1/W2
              fpcr_reg <= frame_mem_reg(1);
              fpsr_reg <= frame_mem_reg(2);
              fpu_initialized_reg <= '1';
            end if;
            frame_restore_pending_reg <= '0';
            frame_valid_reg <= '0';
          else
            frame_valid_reg <= '1';
          end if;
        else
          frame_remaining_reg <= frame_remaining_reg - 1;
        end if;
      end if;

      if frame_start_save_reg = '1' and frame_busy_reg = '0' and micro_active_reg = '0' then
        status_frame_word := (others => '0');
        status_frame_word(0) := status_valid_reg;
        status_frame_word(1) := status_busy_reg;
        status_frame_word(2) := frame_valid_reg;
        status_frame_word(3) := frame_busy_reg;
        if fpu_initialized_reg = '0' then
          frame_mem_reg(0) <= x"00000000";  -- null frame format
          frame_mem_reg(1) <= (others => '0');
          frame_mem_reg(2) <= (others => '0');
          frame_mem_reg(3) <= (others => '0');
        else
          frame_mem_reg(0) <= x"00000018";  -- idle frame format
          frame_mem_reg(1) <= fpcr_reg;
          frame_mem_reg(2) <= fpsr_reg;
          frame_mem_reg(3) <= status_frame_word;
        end if;
        frame_busy_reg <= '1';
        frame_remaining_reg <= FRAME_LATENCY - 1;
        frame_valid_reg <= '0';
        frame_restore_pending_reg <= '0';
      elsif sys_ctrl_save_req_reg = '1' and frame_busy_reg = '0' then
        -- FSAVE opcode path: same capture logic as external FRAME_CMD save
        status_frame_word := (others => '0');
        status_frame_word(0) := status_valid_reg;
        status_frame_word(1) := status_busy_reg;
        status_frame_word(2) := frame_valid_reg;
        status_frame_word(3) := frame_busy_reg;
        if fpu_initialized_reg = '0' then
          frame_mem_reg(0) <= x"00000000";  -- null frame format
          frame_mem_reg(1) <= (others => '0');
          frame_mem_reg(2) <= (others => '0');
          frame_mem_reg(3) <= (others => '0');
        else
          frame_mem_reg(0) <= x"00000018";  -- idle frame format
          frame_mem_reg(1) <= fpcr_reg;
          frame_mem_reg(2) <= fpsr_reg;
          frame_mem_reg(3) <= status_frame_word;
        end if;
        frame_busy_reg <= '1';
        frame_remaining_reg <= FRAME_LATENCY - 1;
        frame_valid_reg <= '0';
        frame_restore_pending_reg <= '0';
      elsif frame_start_restore_reg = '1' and frame_busy_reg = '0' and micro_active_reg = '0' then
        frame_busy_reg <= '1';
        frame_remaining_reg <= FRAME_LATENCY - 1;
        frame_restore_pending_reg <= '1';
      elsif sys_ctrl_restore_req_reg = '1' and frame_busy_reg = '0' then
        -- FRESTORE opcode path
        frame_busy_reg <= '1';
        frame_remaining_reg <= FRAME_LATENCY - 1;
        frame_restore_pending_reg <= '1';
      end if;

      -- CIR FRESTORE null: reset FPU to power-on state.
      if cir_restore_null_req = '1' then
        fpu_initialized_reg <= '0';
        -- pending_valid_reg cleared in cir_dialog_proc (null restore clears CIR state).
      end if;

      -- CIR FRESTORE commit: mark FPU initialized and restore staged header data.
      if cir_restore_commit_req = '1' then
        fpu_initialized_reg <= '1';
        -- Busy frame: restore operands and FPSR from staged header words.
        -- Save layout: word 6=opA(31:0), 7=opA(79:64)&opA(63:48),
        --   8=opB(31:0), 9=opB(79:64)&opB(63:48), 10=opA(63:32), 11=opB(63:32).
        if cir_xfer_word_count = CIR_FRAME_BUSY_WORDS
           or cir_xfer_word_count = CIR_FRAME_BUSY_WORDS_82 then
          fpsr_reg <= cir_frame_data_reg(2);
          operand_reg(0)(31 downto 0)  <= cir_frame_data_reg(6);
          operand_reg(0)(63 downto 32) <= cir_frame_data_reg(10);
          operand_reg(0)(79 downto 64) <= cir_frame_data_reg(7)(31 downto 16);
          operand_reg(1)(31 downto 0)  <= cir_frame_data_reg(8);
          operand_reg(1)(63 downto 32) <= cir_frame_data_reg(11);
          operand_reg(1)(79 downto 64) <= cir_frame_data_reg(9)(31 downto 16);
        end if;
      end if;
    end if;
  end process;

  packed_req_is_encode <= '1' when packed_req_mode_reg = PACKED_REQ_ENCODE else '0';

  packed_engine_full_g : if packed_decimal_full_g generate
  begin
    packed_unit_inst : entity work.mc68881_packed_decimal_unit
      port map (
        clk             => clk,
        reset_n         => reset_n,
        req_valid       => packed_req_start_reg,
        req_encode      => packed_req_is_encode,
        req_fp          => packed_req_fp_reg,
        req_word        => packed_req_word_reg,
        req_fallback_fp => packed_req_fallback_reg,
        req_k           => packed_req_k_reg,
        busy            => packed_unit_busy,
        rsp_valid       => packed_result_valid_reg,
        rsp_word        => packed_result_word_reg,
        rsp_fp          => packed_result_fp_reg,
        rsp_inexact     => packed_result_inexact_reg,
        rsp_invalid     => packed_result_invalid_reg,
        fp_mul_start    => packed_fp_mul_start,
        fp_mul_a_out    => packed_fp_mul_a,
        fp_mul_b_out    => packed_fp_mul_b,
        fp_mul_done     => packed_fp_mul_done,
        fp_mul_result   => packed_fp_mul_result,
        fp_add_start    => packed_fp_add_start,
        fp_add_a_out    => packed_fp_add_a,
        fp_add_b_out    => packed_fp_add_b,
        fp_add_sub_out  => packed_fp_add_sub,
        fp_add_done     => packed_fp_add_done,
        fp_add_result   => packed_fp_add_result,
        save_req       => alu_save_req_reg,
        save_data      => packed_save_data,
        save_addr      => packed_save_addr,
        restore_req    => alu_restore_req_reg,
        restore_data   => alu_restore_data,
        restore_addr   => packed_restore_addr,
        restore_wr     => packed_restore_wr
      );
  end generate;

  -- Lightweight packed engine (packed_decimal_full_g = false).
  -- fp80_to_packed96_fast / packed96_to_fp80_fast are single large
  -- combinational cones (~150 ns encode, ~65 ns decode on Artix-7 -1), so
  -- they are evaluated from the registered packed_req_* operands and captured
  -- PACKED_FAST_CYCLES clock edges after the request registers load.  The
  -- packed_req_* registers are only written together with
  -- packed_req_start_reg and hold while packed_pending_reg = '1', so the
  -- capture is a true multicycle path (see the matching
  -- set_multicycle_path in mc68881_top.xdc; keep the two in sync).
  packed_engine_bypass_g : if not packed_decimal_full_g generate
    constant PACKED_FAST_CYCLES : natural := 10;
    signal fast_busy_reg  : std_logic := '0';
    signal fast_count_reg : natural range 0 to PACKED_FAST_CYCLES := 0;
  begin
    packed_unit_busy <= fast_busy_reg;

    packed_fast_proc : process(clk, reset_n)
    begin
      if reset_n = '0' then
        fast_busy_reg <= '0';
        fast_count_reg <= 0;
        packed_result_valid_reg <= '0';
        packed_result_word_reg <= (others => '0');
        packed_result_fp_reg <= (others => '0');
        packed_result_inexact_reg <= '0';
        packed_result_invalid_reg <= '0';
      elsif rising_edge(clk) then
        packed_result_valid_reg <= '0';
        if packed_req_start_reg = '1' then
          -- Request registers loaded on the previous edge (E0).  Capture
          -- happens on edge E0 + PACKED_FAST_CYCLES.
          fast_busy_reg <= '1';
          fast_count_reg <= PACKED_FAST_CYCLES - 2;
        elsif fast_busy_reg = '1' then
          if fast_count_reg = 0 then
            if packed_req_is_encode = '1' then
              packed_result_word_reg <= fp80_to_packed96_fast(packed_req_fp_reg);
              packed_result_fp_reg <= packed_req_fp_reg;
              packed_result_invalid_reg <= '0';
            else
              packed_result_word_reg <= (others => '0');
              packed_result_fp_reg <= packed96_to_fp80_fast(packed_req_word_reg,
                                                            packed_req_fallback_reg);
              if packed96_has_invalid_bcd(packed_req_word_reg) then
                packed_result_invalid_reg <= '1';
              else
                packed_result_invalid_reg <= '0';
              end if;
            end if;
            packed_result_inexact_reg <= '0';
            packed_result_valid_reg <= '1';
            fast_busy_reg <= '0';
          else
            fast_count_reg <= fast_count_reg - 1;
          end if;
        end if;
      end if;
    end process;

    packed_fp_mul_start <= '0';
    packed_fp_mul_a <= (others => '0');
    packed_fp_mul_b <= (others => '0');
    packed_fp_add_start <= '0';
    packed_fp_add_a <= (others => '0');
    packed_fp_add_b <= (others => '0');
    packed_fp_add_sub <= false;
    packed_save_data <= (others => '0');
  end generate;

  -- Operation scheduler and MOVE/MOVEM datapath handling.
  -- For ALU ops it starts the ALU and tracks modeled microcycle latency.
  alu_control_proc : process(clk, reset_n)
    variable total_cycles : natural := 0;
    variable src_idx : natural range 0 to 7 := 0;
    variable dst_idx : natural range 0 to 7 := 0;
    variable move_result : fp80_t := (others => '0');
    variable mode : move_cfg_mode_t := MOVE_CFG_MODE_REG_TO_REG;
    variable mem_fmt : std_logic_vector(1 downto 0) := (others => '0');
    variable ctrl_sel : std_logic_vector(1 downto 0) := (others => '0');
    variable mask : std_logic_vector(7 downto 0) := (others => '0');
    variable first_idx : integer := -1;
    variable mask_bit_idx : integer range 0 to 7 := 0;
    variable single_bits : std_logic_vector(31 downto 0) := (others => '0');
    variable double_bits : std_logic_vector(63 downto 0) := (others => '0');
    variable packed_word : packed96_t := (others => '0');
    variable ctrl_value : std_logic_vector(31 downto 0) := (others => '0');
    variable int_value : integer := 0;
    variable packed_k : integer := 0;
    variable move_cfg : move_cfg_t := move_cfg_default;
    variable move_exc_result : fp80_t := (others => '0');
    variable move_exc_opa : fp80_t := (others => '0');
    variable move_exc_opb : fp80_t := FP80_CLASSIFY_ONE;
    variable move_exc_enable : std_logic := '0';
    variable move_exc_force_overflow : std_logic := '0';
    variable move_exc_force_underflow : std_logic := '0';
    variable move_exc_force_inexact : std_logic := '0';
    variable move_exc_force_invalid : std_logic := '0';
    variable move_src_abs : fp80_t := (others => '0');
    variable single_max_abs : fp80_t := (others => '0');
    variable double_max_abs : fp80_t := (others => '0');
    variable prog_result : std_logic_vector(31 downto 0) := (others => '0');
    variable cir_response_word : std_logic_vector(31 downto 0) := (others => '0');
    variable cc_field : std_logic_vector(3 downto 0) := (others => '0');
    variable cond_true : std_logic := '0';
    variable signaling_cond : boolean := false;
    variable bsun_event : std_logic := '0';
    variable trap_requested : std_logic := '0';
    variable branch_taken : std_logic := '0';
    variable decrement_taken : std_logic := '0';
    variable counter_expired : std_logic := '0';
    variable fdb_count_before : unsigned(15 downto 0) := (others => '0');
    variable fdb_count_after : unsigned(15 downto 0) := (others => '0');
    variable move_deferred : std_logic := '0';
    variable eff_op_class : fpu_op_class_t := OP_CLASS_NONE;
    variable eff_op_sel   : fpu_op_t := FPU_OP_NOP;
    variable cond_selector : std_logic_vector(5 downto 0) := (others => '0');
  begin
    if reset_n = '0' then
      result_lo_reg <= (others => '0');
      result_hi_reg <= (others => '0');
      result_ex_reg <= (others => '0');
      result_ex_hi_reg <= (others => '0');
      aux_result_lo_reg <= (others => '0');
      aux_result_hi_reg <= (others => '0');
      aux_result_ex_reg <= (others => '0');
      aux_result_ex_hi_reg <= (others => '0');
      op_start_reg <= '0';
      micro_active_reg <= '0';
      micro_remaining_reg <= 0;
      micro_total_reg <= (others => '0');
      result_ready_reg <= '0';
      last_op_sel_reg <= FPU_OP_NOP;
      fpiar_issue_snapshot_reg <= (others => '0');
      fp_reg_file_reg <= (others => (others => '0'));
      fp_movem_shadow_reg <= (others => (others => '0'));
      ctrl_move_write_req_reg <= '0';
      ctrl_move_sel_reg <= (others => '0');
      ctrl_move_data_reg <= (others => '0');
      cir_response_reg <= (others => '0');
      cir_response_pending_reg <= '0';
      cir_trap_pending_reg <= '0';
      cir_protocol_violation_reg <= '0';
      exc_event_valid_reg <= '0';
      exc_event_result_reg <= (others => '0');
      exc_event_opa_reg <= (others => '0');
      exc_event_opb_reg <= FP80_CLASSIFY_ONE;
      exc_event_divzero_reg <= '0';
      exc_event_force_overflow_reg <= '0';
      exc_event_force_underflow_reg <= '0';
      exc_event_force_inexact_reg <= '0';
      exc_event_force_invalid_reg <= '0';
      exc_event_force_bsun_reg <= '0';
      cir_arith_active_reg <= '0';
      cir_move_pending_reg <= '0';
      sys_ctrl_save_req_reg <= '0';
      sys_ctrl_restore_req_reg <= '0';
      frame_op_waiting_reg <= '0';
      packed_pending_reg <= '0';
      packed_req_start_reg <= '0';
      packed_req_mode_reg <= PACKED_REQ_NONE;
      packed_req_fp_reg <= (others => '0');
      packed_req_word_reg <= (others => '0');
      packed_req_fallback_reg <= (others => '0');
      packed_req_k_reg <= 0;
      packed_req_dst_idx_reg <= 0;
    elsif rising_edge(clk) then
      op_start_reg <= '0';
      ctrl_move_write_req_reg <= '0';
      packed_req_start_reg <= '0';
      packed_req_mode_reg <= packed_req_mode_reg;
      packed_req_fp_reg <= packed_req_fp_reg;
      packed_req_word_reg <= packed_req_word_reg;
      packed_req_fallback_reg <= packed_req_fallback_reg;
      packed_req_k_reg <= packed_req_k_reg;
      packed_req_dst_idx_reg <= packed_req_dst_idx_reg;
      exc_event_valid_reg <= '0';
      exc_event_divzero_reg <= '0';
      exc_event_force_overflow_reg <= '0';
      exc_event_force_underflow_reg <= '0';
      exc_event_force_inexact_reg <= '0';
      exc_event_force_invalid_reg <= '0';
      exc_event_force_bsun_reg <= '0';
      sys_ctrl_save_req_reg <= '0';
      sys_ctrl_restore_req_reg <= '0';

      -- Keep cir_response_reg tracking FSM-based primitives when no
      -- conditional dialog result is pending.
      if cir_response_pending_reg = '0' then
        cir_response_reg <= x"0000" & cir_response_prim;
      end if;

      if packed_result_valid_reg = '1' and packed_pending_reg = '1' then
        if packed_req_mode_reg = PACKED_REQ_DECODE then
          fp_reg_file_reg(packed_req_dst_idx_reg) <= packed_result_fp_reg;
          result_lo_reg <= packed_result_fp_reg(FP80_RESULT_LO_WIDTH-1 downto 0);
          result_hi_reg <= packed_result_fp_reg(FP80_RESULT_LO_WIDTH+FP80_RESULT_HI_WIDTH-1 downto FP80_RESULT_LO_WIDTH);
          result_ex_reg <= packed_result_fp_reg(FP_WIDTH-1 downto FP_WIDTH-FP80_RESULT_EX_WIDTH);
          result_ex_hi_reg <= (others => '0');
          exc_event_valid_reg <= '1';
          exc_event_result_reg <= packed_result_fp_reg;
          exc_event_opa_reg <= packed_result_fp_reg;
          exc_event_opb_reg <= FP80_CLASSIFY_ONE;
          exc_event_force_invalid_reg <= packed_result_invalid_reg;
          result_ready_reg <= '1';
        else
          result_lo_reg <= packed_result_word_reg(31 downto 0);
          result_hi_reg <= packed_result_word_reg(63 downto 32);
          result_ex_reg <= packed_result_word_reg(79 downto 64);
          result_ex_hi_reg <= packed_result_word_reg(95 downto 80);
          exc_event_valid_reg <= '1';
          exc_event_result_reg <= packed_result_fp_reg;
          exc_event_opa_reg <= packed_req_fp_reg;
          exc_event_opb_reg <= FP80_CLASSIFY_ONE;
          exc_event_force_inexact_reg <= packed_result_inexact_reg;
          result_ready_reg <= '1';
        end if;
        packed_pending_reg <= '0';
      end if;

      if bus_read = '1' and addr = ADDR_CIR_RESPONSE then
        cir_response_pending_reg <= '0';
        -- Only clear trap_pending when NOT in the condition-eval pipeline,
        -- otherwise the CIR response read between CIR_COND_EVAL and
        -- CIR_COND_CHECK would race-clear the flag before it is sampled.
        if cir_state_reg /= CIR_COND_WAIT and cir_state_reg /= CIR_COND_CHECK then
          cir_trap_pending_reg <= '0';
        end if;
        cir_protocol_violation_reg <= '0';
      end if;

      -- Detect protocol violation only on the rising edge of an OPSEL write
      -- (opsel_write_prev_reg = '0') to avoid false positives when the host
      -- holds bus_write asserted across multiple clocks.
      if bus_write = '1' and addr = ADDR_OPSEL and
         opsel_write_prev_reg = '0' and
         conditional_prog_op_write = '1' and
         cir_response_pending_reg = '1' then
        cir_protocol_violation_reg <= '1';
      end if;

      if op_issue_pulse = '1' then
        result_ready_reg <= '0';
        result_ex_hi_reg <= (others => '0');
        aux_result_ex_hi_reg <= (others => '0');
        -- Use instruction address from CIR protocol when available.
        if cir_launch_alu = '1' then
          fpiar_issue_snapshot_reg <= cir_instaddr_reg;
        elsif pending_launch_reg = '1' then
          fpiar_issue_snapshot_reg <= pending_instaddr_reg;
        else
          fpiar_issue_snapshot_reg <= fpiar_reg;
        end if;
        micro_active_reg <= '1';

        -- Determine effective op and class for unified dispatch.
        if cir_launch_alu = '1' then
          if cir_instr_type = CIR_TYPE_CPCOND then
            eff_op_sel := FPU_OP_FSCC;
            eff_op_class := OP_CLASS_PROG_CTRL;
          elsif cir_instr_type = CIR_TYPE_CPBCC_W or
                cir_instr_type = CIR_TYPE_CPBCC_L then
            eff_op_sel := FPU_OP_FBCC;
            eff_op_class := OP_CLASS_PROG_CTRL;
          else
            eff_op_sel := cir_decoded_op;
            eff_op_class := op_class(cir_decoded_op);
          end if;
        elsif pending_launch_reg = '1' then
          -- MC68882 pending instruction launch: always cpGEN.
          eff_op_sel := pending_decoded_op;
          eff_op_class := op_class(pending_decoded_op);
        else
          eff_op_sel := op_sel_write_decoded;
          eff_op_class := op_class_write_decoded;
        end if;

        -- Set last_op_sel_reg, operands, cycle count.
        if cir_launch_alu = '1' or pending_launch_reg = '1' then
          last_op_sel_reg <= eff_op_sel;
          -- Capture destination register at launch time for writeback.
          -- Critical for 68882: cir_dst_reg_idx may be overwritten by pending
          -- instruction's command word before the active op completes.
          if pending_launch_reg = '1' then
            launch_dst_reg_idx_reg <= pending_dst_reg_idx_reg;
          else
            launch_dst_reg_idx_reg <= cir_dst_reg_idx;
          end if;
          was_pending_launch_reg <= pending_launch_reg;
          if eff_op_class = OP_CLASS_PROG_CTRL then
            -- CIR conditional: condition selector is loaded into operand_reg(0)
            -- by the bus_frame_proc CIR launch block (not here, to avoid
            -- multi-driver conflict on operand_reg).
            total_cycles := 0;
          else
            -- CIR cpGEN: existing cycle count.
            total_cycles := op_cycle_count(
              eff_op_sel,
              FPU_SRC_FPM,
              EA_MODE_DN_AN,
              EA_CYCLE_BEST,
              false,
              false,
              false
            );
            if eff_op_class /= OP_CLASS_MOVE then
              cir_arith_active_reg <= '1';
            end if;
          end if;
        else
          last_op_sel_reg <= eff_op_sel;
          total_cycles := op_cycle_count(
            eff_op_sel,
            src_kind_reg,
            ea_mode_reg,
            cycle_case_reg,
            mc68020_src_reg = '1',
            mc68020_dst_reg = '1',
            packed_dynamic_k_reg = '1'
          );
        end if;

        micro_total_reg <= std_logic_vector(to_unsigned(total_cycles, 32));
        if total_cycles = 0 then
          micro_remaining_reg <= 0;
        else
          micro_remaining_reg <= total_cycles - 1;
        end if;

        -- Dispatch uses operation classes to keep execution paths scalable.
        if (cir_launch_alu = '1' or pending_launch_reg = '1') and eff_op_class /= OP_CLASS_PROG_CTRL then
          -- CIR cpGEN path: MOVE or ARITH only.
          -- MOVE ops bypass the ALU; defer register file copy via flag.
          if eff_op_class = OP_CLASS_MOVE then
            cir_move_pending_reg <= '1';
          else
            op_start_reg <= '1';
          end if;
        else
        -- Both legacy and CIR conditional paths use unified class dispatch.
        case eff_op_class is
          when OP_CLASS_ARITH =>
            op_start_reg <= '1';
          when OP_CLASS_MOVE =>
            if eff_op_sel = FPU_OP_MOVE then
              move_cfg := move_cfg_decoded_reg;
              src_idx := move_cfg.src_idx;
              mem_fmt := move_cfg.mem_fmt;
              mode := move_cfg.mode;
              dst_idx := move_cfg.dst_idx;
              ctrl_sel := move_cfg.ctrl_sel;
              move_result := (others => '0');
              move_exc_result := (others => '0');
              move_exc_opa := (others => '0');
              move_exc_opb := FP80_CLASSIFY_ONE;
              move_exc_enable := '0';
              move_exc_force_overflow := '0';
              move_exc_force_underflow := '0';
              move_exc_force_inexact := '0';
              move_exc_force_invalid := '0';
              move_deferred := '0';

              if move_cfg.fmovecr_enable = '1' then
                move_result := fmovecr_constant(operand_reg(0)(6 downto 0));
                move_exc_enable := '1';
                move_exc_result := move_result;
                move_exc_opa := move_result;
                fp_reg_file_reg(dst_idx) <= move_result;
              else
                case mode is
                  when MOVE_CFG_MODE_REG_TO_REG =>
                    move_result := fp_reg_file_reg(src_idx);
                    move_exc_enable := '1';
                    move_exc_result := move_result;
                    move_exc_opa := move_result;
                    fp_reg_file_reg(dst_idx) <= move_result;
                  when MOVE_CFG_MODE_MEM_TO_REG =>
                    if move_cfg.mem_to_reg_integer = '1' then
                      case mem_fmt is
                        when "00" =>
                          int_value := signed8_to_integer(operand_reg(0)(7 downto 0));
                        when "01" =>
                          int_value := signed16_to_integer(operand_reg(0)(15 downto 0));
                        when others =>
                          int_value := signed32_to_integer(operand_reg(0)(31 downto 0));
                      end case;
                      move_result := fp80_from_int(int_value);
                      move_exc_enable := '1';
                      move_exc_result := move_result;
                      move_exc_opa := move_result;
                    else
                      case mem_fmt is
                        when "01" =>
                          move_result := fp80_from_single(operand_reg(0)(31 downto 0));
                          move_exc_enable := '1';
                          move_exc_result := move_result;
                          move_exc_opa := move_result;
                        when "10" =>
                          move_result := fp80_from_double(operand_reg(0)(63 downto 0));
                          move_exc_enable := '1';
                          move_exc_result := move_result;
                          move_exc_opa := move_result;
                        when "11" =>
                          -- Both packed engines (full sequential unit and the
                          -- packed_decimal_full_g=false fast unit) complete
                          -- through the deferred packed_result_valid_reg path.
                          packed_word := operand_hi16_reg(0) & operand_reg(0);
                          packed_req_mode_reg <= PACKED_REQ_DECODE;
                          packed_req_word_reg <= packed_word;
                          packed_req_fallback_reg <= operand_reg(0);
                          packed_req_dst_idx_reg <= dst_idx;
                          packed_req_start_reg <= '1';
                          packed_pending_reg <= '1';
                          move_deferred := '1';
                        when others =>
                          move_result := operand_reg(0);
                          move_exc_enable := '1';
                          move_exc_result := move_result;
                          move_exc_opa := move_result;
                      end case;
                    end if;
                    if move_deferred = '0' then
                      fp_reg_file_reg(dst_idx) <= move_result;
                    end if;
                  when MOVE_CFG_MODE_REG_TO_MEM =>
                    move_result := fp_reg_file_reg(src_idx);
                    move_exc_opa := move_result;
                    if move_cfg.reg_to_mem_packed = '1' then
                      -- Deferred for both packed engines; see the decode case.
                      if move_cfg.packed_k_from_opa = '1' then
                        packed_k := signed8_to_integer(operand_reg(0)(7 downto 0));
                      else
                        packed_k := signed8_to_integer(operand_reg(1)(7 downto 0));
                      end if;
                      packed_req_mode_reg <= PACKED_REQ_ENCODE;
                      packed_req_fp_reg <= move_result;
                      packed_req_k_reg <= clamp_integer(packed_k, -64, 17);
                      packed_req_start_reg <= '1';
                      packed_pending_reg <= '1';
                      move_deferred := '1';
                    else
                      case mem_fmt is
                        when "01" =>
                          single_bits := conv_single_out;
                          move_exc_enable := '1';
                          move_exc_result := fp80_from_single(single_bits);
                          if not fp80_is_nan(move_result) and not fp80_is_inf(move_result) and not fp80_is_zero(move_result) then
                            if move_exc_result /= move_result then
                              move_exc_force_inexact := '1';
                            end if;
                            if single_bits(30 downto 23) = x"00" then
                              move_exc_force_underflow := '1';
                            end if;
                            move_src_abs := move_result;
                            move_src_abs(FP_WIDTH-1) := '0';
                            single_max_abs := fp80_from_single(x"7F7FFFFF");
                            if compare_fp80_ordered(move_src_abs, single_max_abs) > 0 then
                              move_exc_force_overflow := '1';
                            end if;
                          end if;
                          result_lo_reg <= single_bits;
                          result_hi_reg <= (others => '0');
                          result_ex_reg <= (others => '0');
                          result_ex_hi_reg <= (others => '0');
                        when "10" =>
                          double_bits := conv_double_out;
                          move_exc_enable := '1';
                          move_exc_result := fp80_from_double(double_bits);
                          if not fp80_is_nan(move_result) and not fp80_is_inf(move_result) and not fp80_is_zero(move_result) then
                            if move_exc_result /= move_result then
                              move_exc_force_inexact := '1';
                            end if;
                            if double_bits(62 downto 52) = std_logic_vector(to_unsigned(0, 11)) then
                              move_exc_force_underflow := '1';
                            end if;
                            move_src_abs := move_result;
                            move_src_abs(FP_WIDTH-1) := '0';
                            double_max_abs := fp80_from_double(x"7FEFFFFFFFFFFFFF");
                            if compare_fp80_ordered(move_src_abs, double_max_abs) > 0 then
                              move_exc_force_overflow := '1';
                            end if;
                          end if;
                          result_lo_reg <= double_bits(31 downto 0);
                          result_hi_reg <= double_bits(63 downto 32);
                          result_ex_reg <= (others => '0');
                          result_ex_hi_reg <= (others => '0');
                        when others =>
                          result_lo_reg <= move_result(FP80_RESULT_LO_WIDTH-1 downto 0);
                          result_hi_reg <= move_result(FP80_RESULT_LO_WIDTH+FP80_RESULT_HI_WIDTH-1 downto FP80_RESULT_LO_WIDTH);
                          result_ex_reg <= move_result(FP_WIDTH-1 downto FP_WIDTH-FP80_RESULT_EX_WIDTH);
                          result_ex_hi_reg <= (others => '0');
                      end case;
                    end if;
                  when MOVE_CFG_MODE_CONTROL =>
                    if move_cfg.ctrl_to_reg = '1' then
                      case ctrl_sel is
                        when "00" => ctrl_value := fpcr_reg;
                        when "01" => ctrl_value := fpsr_reg;
                        when others => ctrl_value := fpiar_reg;
                      end case;
                      move_result := (others => '0');
                      move_result(31 downto 0) := ctrl_value;
                      fp_reg_file_reg(dst_idx) <= move_result;
                    else
                      ctrl_move_write_req_reg <= '1';
                      ctrl_move_sel_reg <= ctrl_sel;
                      ctrl_move_data_reg <= fp_reg_file_reg(src_idx)(31 downto 0);
                      move_result := fp_reg_file_reg(src_idx);
                    end if;
                end case;
              end if;

              if mode /= MOVE_CFG_MODE_REG_TO_MEM and move_deferred = '0' then
                result_lo_reg <= move_result(FP80_RESULT_LO_WIDTH-1 downto 0);
                result_hi_reg <= move_result(FP80_RESULT_LO_WIDTH+FP80_RESULT_HI_WIDTH-1 downto FP80_RESULT_LO_WIDTH);
                result_ex_reg <= move_result(FP_WIDTH-1 downto FP_WIDTH-FP80_RESULT_EX_WIDTH);
              end if;
              if move_exc_enable = '1' then
                exc_event_valid_reg <= '1';
                exc_event_result_reg <= move_exc_result;
                exc_event_opa_reg <= move_exc_opa;
                exc_event_opb_reg <= move_exc_opb;
                exc_event_force_overflow_reg <= move_exc_force_overflow;
                exc_event_force_underflow_reg <= move_exc_force_underflow;
                exc_event_force_inexact_reg <= move_exc_force_inexact;
                exc_event_force_invalid_reg <= move_exc_force_invalid;
              end if;
              if move_deferred = '0' then
                result_ready_reg <= '1';
              end if;
            elsif eff_op_sel = FPU_OP_MOVEM then
              move_cfg := move_cfg_decoded_reg;
              if move_cfg.movem_mask_from_dn = '1' then
                mask := operand_reg(0)(7 downto 0);
              else
                mask := move_cfg.movem_mask;
              end if;
              first_idx := -1;
              for idx in 0 to 7 loop
                if move_cfg.movem_predec_order = '1' then
                  mask_bit_idx := idx;
                else
                  mask_bit_idx := 7 - idx;
                end if;
                if mask(mask_bit_idx) = '1' then
                  if first_idx = -1 then
                    first_idx := idx;
                  end if;
                  if move_cfg.movem_dir_to_reg = '1' then
                    fp_reg_file_reg(idx) <= fp_movem_shadow_reg(idx);
                  else
                    fp_movem_shadow_reg(idx) <= fp_reg_file_reg(idx);
                  end if;
                end if;
              end loop;

              move_result := (others => '0');
              if first_idx >= 0 then
                if move_cfg.movem_dir_to_reg = '1' then
                  move_result := fp_movem_shadow_reg(first_idx);
                else
                  move_result := fp_reg_file_reg(first_idx);
                end if;
              end if;
              result_lo_reg <= move_result(FP80_RESULT_LO_WIDTH-1 downto 0);
              result_hi_reg <= move_result(FP80_RESULT_LO_WIDTH+FP80_RESULT_HI_WIDTH-1 downto FP80_RESULT_LO_WIDTH);
              result_ex_reg <= move_result(FP_WIDTH-1 downto FP_WIDTH-FP80_RESULT_EX_WIDTH);
              result_ready_reg <= '1';
            else
              result_ready_reg <= '1';
            end if;
          when OP_CLASS_PROG_CTRL =>
            -- Program-control opcodes complete without ALU launch. The
            -- condition dialog response is published through CIR_RESPONSE.
            result_lo_reg <= (others => '0');
            result_hi_reg <= (others => '0');
            result_ex_reg <= (others => '0');
            prog_result := (others => '0');
            cir_response_word := (others => '0');
            bsun_event := '0';
            trap_requested := '0';
            branch_taken := '0';
            decrement_taken := '0';
            counter_expired := '0';

            -- CIR conditional path: read condition from cir_condition_reg
            -- (already stable). Legacy path: read from operand_reg(0).
            -- This avoids a signal scheduling issue where bus_frame_proc
            -- assigns operand_reg(0) on this same rising_edge, but the
            -- new value is not visible until the next delta cycle (so
            -- alu_control_proc would read the stale pre-assignment value).
            if cir_launch_alu = '1' or pending_launch_reg = '1' then
              cond_selector := cir_condition_reg;
            else
              cond_selector := operand_reg(0)(5 downto 0);
            end if;

            if eff_op_sel = FPU_OP_FSCC then
              cc_field := fpsr_reg(FPSR_CC_NEG downto FPSR_CC_NAN);
              signaling_cond := is_signaling_fcc_condition(cond_selector);
              cond_true := eval_fcc_condition(cond_selector, cc_field);
              if signaling_cond and cc_field(0) = '1' then
                bsun_event := '1';
                cond_true := '0';
              end if;
              if cond_true = '1' and bsun_event = '0' then
                prog_result(7 downto 0) := x"FF";
              end if;
              cir_response_word(0) := cond_true;
              cir_response_word(4) := bsun_event;
            elsif eff_op_sel = FPU_OP_FBCC then
              cc_field := fpsr_reg(FPSR_CC_NEG downto FPSR_CC_NAN);
              signaling_cond := is_signaling_fcc_condition(cond_selector);
              cond_true := eval_fcc_condition(cond_selector, cc_field);
              if signaling_cond and cc_field(0) = '1' then
                bsun_event := '1';
                cond_true := '0';
              end if;
              branch_taken := cond_true;
              cir_response_word(0) := cond_true;
              cir_response_word(1) := branch_taken;
              cir_response_word(4) := bsun_event;
              prog_result := cir_response_word;
            elsif eff_op_sel = FPU_OP_FDBCC then
              cc_field := fpsr_reg(FPSR_CC_NEG downto FPSR_CC_NAN);
              signaling_cond := is_signaling_fcc_condition(cond_selector);
              cond_true := eval_fcc_condition(cond_selector, cc_field);
              if signaling_cond and cc_field(0) = '1' then
                bsun_event := '1';
                cond_true := '0';
              end if;
              fdb_count_before := unsigned(operand_reg(1)(15 downto 0));
              fdb_count_after := fdb_count_before;

              if cond_true = '0' and bsun_event = '0' then
                decrement_taken := '1';
                fdb_count_after := fdb_count_before - 1;
                if fdb_count_after /= to_unsigned(16#FFFF#, 16) then
                  branch_taken := '1';
                else
                  branch_taken := '0';
                  counter_expired := '1';
                end if;
              end if;

              cir_response_word(0) := cond_true;
              cir_response_word(1) := branch_taken;
              cir_response_word(2) := decrement_taken;
              cir_response_word(3) := counter_expired;
              cir_response_word(4) := bsun_event;
              cir_response_word(31 downto 16) := std_logic_vector(fdb_count_after);
              prog_result := cir_response_word;
            elsif eff_op_sel = FPU_OP_FTRAPCC then
              cc_field := fpsr_reg(FPSR_CC_NEG downto FPSR_CC_NAN);
              signaling_cond := is_signaling_fcc_condition(cond_selector);
              cond_true := eval_fcc_condition(cond_selector, cc_field);
              if signaling_cond and cc_field(0) = '1' then
                bsun_event := '1';
                cond_true := '0';
              end if;
              -- FTRAPcc: trap when condition is true (primary action)
              if cond_true = '1' then
                trap_requested := '1';
              end if;
              cir_response_word(0) := cond_true;
              cir_response_word(4) := bsun_event;
            end if;

            if eff_op_sel = FPU_OP_FSCC or
               eff_op_sel = FPU_OP_FBCC or
               eff_op_sel = FPU_OP_FDBCC or
               eff_op_sel = FPU_OP_FTRAPCC then
              if bsun_event = '1' and fpcr_reg(FPCR_EXC_EN_BSUN) = '1' then
                trap_requested := '1';
              end if;
              cir_response_word(5) := trap_requested;
              if eff_op_sel /= FPU_OP_FSCC then
                prog_result := cir_response_word;
              end if;

              -- Route conditional-dialog exceptions through the shared FPSR/FPIAR
              -- classification path (BSUN for signaling conditions on unordered CC).
              exc_event_valid_reg <= '1';
              exc_event_result_reg <= (others => '0');
              exc_event_opa_reg <= (others => '0');
              exc_event_opb_reg <= FP80_CLASSIFY_ONE;
              exc_event_force_bsun_reg <= bsun_event;
              cir_response_pending_reg <= '1';
              cir_trap_pending_reg <= trap_requested;
              cir_protocol_violation_reg <= '0';
              cir_response_reg <= cir_response_word;
            end if;

            result_lo_reg <= prog_result;
            result_ready_reg <= '1';
          when OP_CLASS_SYS_CTRL =>
            if eff_op_sel = FPU_OP_FSAVE then
              sys_ctrl_save_req_reg <= '1';
              frame_op_waiting_reg <= '1';
            elsif eff_op_sel = FPU_OP_FRESTORE then
              sys_ctrl_restore_req_reg <= '1';
              frame_op_waiting_reg <= '1';
            else
              result_ready_reg <= '1';
            end if;
          when others =>
            result_ready_reg <= '1';
        end case;
        end if;  -- cir_launch_alu / unified dispatch
      end if;

      if valid = '1' then
        result_lo_reg <= result(FP80_RESULT_LO_WIDTH-1 downto 0);
        result_hi_reg <= result(FP80_RESULT_LO_WIDTH+FP80_RESULT_HI_WIDTH-1 downto FP80_RESULT_LO_WIDTH);
        result_ex_reg <= result(FP_WIDTH-1 downto FP_WIDTH-FP80_RESULT_EX_WIDTH);
        -- CIR: write ALU result to destination FP register.
        -- Gate writeback for compare/test ops that only update condition codes.
        if cir_arith_active_reg = '1' then
          if last_op_sel_reg /= FPU_OP_CMP and last_op_sel_reg /= FPU_OP_TST then
            -- Always use captured dst index (safe against pending overwrite of cir_dst_reg_idx).
            fp_reg_file_reg(launch_dst_reg_idx_reg) <= result;
          end if;
          -- Don't clear if pending launch is simultaneously re-setting it (68882 pipeline overlap).
          if pending_launch_reg = '0' then
            cir_arith_active_reg <= '0';
          end if;
          -- No exc_event needed: the ALU valid path in bus_frame_proc
          -- already runs exc_classification with the correct operands
          -- (operand_reg(0/1)) and result on this same clock edge.
        end if;
        if aux_valid = '1' then
          aux_result_lo_reg <= aux_result(FP80_RESULT_LO_WIDTH-1 downto 0);
          aux_result_hi_reg <= aux_result(FP80_RESULT_LO_WIDTH+FP80_RESULT_HI_WIDTH-1 downto FP80_RESULT_LO_WIDTH);
          aux_result_ex_reg <= aux_result(FP_WIDTH-1 downto FP_WIDTH-FP80_RESULT_EX_WIDTH);
        end if;
        -- Don't set result_ready when pending_launch is simultaneously starting a new op
        -- (the dispatch block's result_ready_reg <= '0' must take precedence).
        if pending_launch_reg = '0' then
          result_ready_reg <= '1';
        end if;
      end if;

      -- CIR FMOVE deferred copy: operand_reg(1) now holds the converted
      -- source value (set by bus_frame_proc on the previous edge).  Copy it
      -- to the destination FP register and mark result ready.
      if cir_move_pending_reg = '1' then
        fp_reg_file_reg(cir_dst_reg_idx) <= operand_reg(1);
        result_lo_reg <= operand_reg(1)(FP80_RESULT_LO_WIDTH-1 downto 0);
        result_hi_reg <= operand_reg(1)(FP80_RESULT_LO_WIDTH+FP80_RESULT_HI_WIDTH-1
                                        downto FP80_RESULT_LO_WIDTH);
        result_ex_reg <= operand_reg(1)(FP_WIDTH-1 downto FP_WIDTH-FP80_RESULT_EX_WIDTH);
        result_ready_reg <= '1';
        -- Trigger exception classification for the moved value.
        exc_event_valid_reg <= '1';
        exc_event_result_reg <= operand_reg(1);
        exc_event_opa_reg <= operand_reg(1);
        exc_event_opb_reg <= FP80_CLASSIFY_ONE;
        cir_move_pending_reg <= '0';
      end if;

      -- Frame-op completion: wait for frame_busy to go high then return low.
      -- The sys_ctrl_*_req guard prevents false completion before bus_frame_proc
      -- has started the frame op (see timing proof in plan).
      if frame_op_waiting_reg = '1'
         and frame_busy_reg = '0'
         and sys_ctrl_save_req_reg = '0'
         and sys_ctrl_restore_req_reg = '0' then
        result_ready_reg <= '1';
        frame_op_waiting_reg <= '0';
      end if;

      if micro_active_reg = '1' then
        if micro_remaining_reg = 0 then
          if result_ready_reg = '1' then
            micro_active_reg <= '0';
          end if;
        else
          micro_remaining_reg <= micro_remaining_reg - 1;
        end if;
      end if;
    end if;
  end process;

  -- STATUS register mirrors completion/busy state for host polling.
  status_proc : process(clk, reset_n)
  begin
    if reset_n = '0' then
      status_valid_reg <= '0';
      status_busy_reg <= '0';
      status_frame_valid_reg <= '0';
      status_frame_busy_reg <= '0';
    elsif rising_edge(clk) then
      if op_issue_pulse = '1' or cir_state_reg = CIR_DECODE then
        status_valid_reg <= '0';
      elsif micro_active_reg = '1' and micro_remaining_reg = 0 and result_ready_reg = '1' then
        status_valid_reg <= '1';
      end if;

      status_busy_reg <= micro_active_reg or frame_busy_reg;
      status_frame_valid_reg <= frame_valid_reg;
      status_frame_busy_reg <= frame_busy_reg;
    end if;
  end process;

  -- Read-data mux for memory-mapped register space.
  process(
    addr,
    bus_read_pin,
    result_lo_reg,
    result_hi_reg,
    result_ex_reg,
    result_ex_hi_reg,
    aux_result_lo_reg,
    aux_result_hi_reg,
    aux_result_ex_reg,
    aux_result_ex_hi_reg,
    status_valid_reg,
    status_busy_reg,
    status_frame_valid_reg,
    status_frame_busy_reg,
    fpcr_reg,
    fpsr_reg,
    fpiar_reg,
    move_cfg_reg,
    src_kind_reg,
    ea_mode_reg,
    cycle_case_reg,
    mc68020_src_reg,
    mc68020_dst_reg,
    packed_dynamic_k_reg,
    frame_mem_reg,
    micro_total_reg,
    cir_response_reg,
    cir_response_pending_reg,
    cir_trap_pending_reg,
    cir_protocol_violation_reg,
    cir_state_reg,
    cir_xfer_word_idx,
    cir_operand_staging,
    frame_format_word_reg,
    cir_save_word_idx,
    op_sel_reg,
    operand_reg,
    alu_save_data,
    packed_save_data,
    pending_valid_reg, pending_opword_reg, pending_command_reg,
    pending_instr_type, pending_src_fmt_reg, pending_dst_reg_idx_reg,
    pending_src_reg_idx_reg, pending_reg_to_reg, pending_direction,
    pending_decoded_op, pending_operand_staging, pending_xfer_word_count,
    pending_xfer_word_idx, pending_instaddr_reg
  )
    variable cfg0 : std_logic_vector(31 downto 0);
    variable cfg1 : std_logic_vector(31 downto 0);
  begin
    cfg0 := (others => '0');
    cfg1 := (others => '0');
    cfg0(2 downto 0) := std_logic_vector(to_unsigned(fpu_src_kind_t'pos(src_kind_reg), 3));
    cfg0(7 downto 3) := std_logic_vector(to_unsigned(ea_mode_t'pos(ea_mode_reg), 5));
    cfg1(1 downto 0) := std_logic_vector(to_unsigned(ea_cycle_case_t'pos(cycle_case_reg), 2));
    cfg1(2) := mc68020_src_reg;
    cfg1(3) := mc68020_dst_reg;
    cfg1(4) := packed_dynamic_k_reg;

    d_out_comb <= (others => '0');
    if bus_read_pin = '1' then
      case addr is
        when ADDR_RES_L => d_out_comb <= result_lo_reg;
        when ADDR_RES_H =>
          if cir_state_reg = CIR_XFER_DST or cir_state_reg = CIR_XFER_DST_WAIT then
            -- CIR Operand read: return current word from staging.
            case cir_xfer_word_idx is
              when 0 => d_out_comb <= cir_operand_staging(31 downto 0);
              when 1 => d_out_comb <= cir_operand_staging(63 downto 32);
              when 2 => d_out_comb <= cir_operand_staging(95 downto 64);
              when others => d_out_comb <= (others => '0');
            end case;
          elsif cir_state_reg = CIR_SAVE_FRAME then
            -- FSAVE frame data read: return idle frame word by index.
            case cir_save_word_idx is
              when 0 =>
                -- Frame version tag (upper 16) + internal flags (lower 16).
                d_out_comb <= x"0001" & x"0000";  -- Version 1, no flags
              when 1 =>
                -- Last operation selector + class encoding.
                d_out_comb(15 downto 0) <= std_logic_vector(to_unsigned(
                  fpu_op_t'pos(op_sel_reg), 16));
                d_out_comb(31 downto 16) <= std_logic_vector(to_unsigned(
                  fpu_op_class_t'pos(op_class(op_sel_reg)), 16));
              when 2 =>
                -- Exception event state (packed FPSR EXC + AEXC).
                d_out_comb <= fpsr_reg;
              when 3 =>
                -- Microsequencer state (cycle counter).
                d_out_comb <= micro_total_reg;
              when 4 =>
                -- CIR dialog flags.
                d_out_comb <= (others => '0');
              when 5 =>
                -- Reserved.
                d_out_comb <= (others => '0');
              -- Busy frame words 6-44 (only present for Busy format).
              when 6 =>
                if is_valid_idle_fw(frame_format_word_reg) then
                  -- MC68882 idle frame word 6: pending valid + opword.
                  d_out_comb <= pending_valid_reg & "000000000000000" & pending_opword_reg;
                else
                  -- Busy frame: Operand A lower 32 bits.
                  d_out_comb <= std_logic_vector(operand_reg(0)(31 downto 0));
                end if;
              when 7 =>
                if is_valid_idle_fw(frame_format_word_reg) then
                  d_out_comb <= pending_command_reg & "00000000" &
                                pending_src_fmt_reg & pending_instr_type & pending_direction & pending_reg_to_reg;
                else
                  -- Busy frame: Operand A upper 48 bits.
                  d_out_comb <= std_logic_vector(operand_reg(0)(79 downto 64)) &
                                std_logic_vector(operand_reg(0)(63 downto 48));
                end if;
              when 8 =>
                if is_valid_idle_fw(frame_format_word_reg) then
                  d_out_comb <= pending_operand_staging(31 downto 0);
                else
                  d_out_comb <= std_logic_vector(operand_reg(1)(31 downto 0));
                end if;
              when 9 =>
                if is_valid_idle_fw(frame_format_word_reg) then
                  d_out_comb <= pending_operand_staging(63 downto 32);
                else
                  d_out_comb <= std_logic_vector(operand_reg(1)(79 downto 64)) &
                                std_logic_vector(operand_reg(1)(63 downto 48));
                end if;
              when 10 =>
                if is_valid_idle_fw(frame_format_word_reg) then
                  d_out_comb <= pending_operand_staging(95 downto 64);
                else
                  d_out_comb <= std_logic_vector(operand_reg(0)(63 downto 32));
                end if;
              when 11 =>
                if is_valid_idle_fw(frame_format_word_reg) then
                  d_out_comb <= pending_instaddr_reg;
                else
                  d_out_comb <= std_logic_vector(operand_reg(1)(63 downto 32));
                end if;
              when 12 to 13 =>
                if is_valid_idle_fw(frame_format_word_reg) then
                  -- MC68882 idle frame words 12-13: pending metadata + reserved.
                  if cir_save_word_idx = 12 then
                    d_out_comb <= std_logic_vector(to_unsigned(pending_dst_reg_idx_reg, 4)) &
                                  std_logic_vector(to_unsigned(pending_src_reg_idx_reg, 4)) &
                                  std_logic_vector(to_unsigned(fpu_op_t'pos(pending_decoded_op), 8)) &
                                  std_logic_vector(to_unsigned(pending_xfer_word_count, 4)) &
                                  std_logic_vector(to_unsigned(pending_xfer_word_idx, 4)) &
                                  x"00";
                  else
                    d_out_comb <= (others => '0');  -- Word 13: reserved.
                  end if;
                else
                  -- Busy frame words 12-13: part of ALU sub-unit save range.
                  d_out_comb <= alu_save_data;
                end if;
              when 14 to 37 =>
                -- ALU + sub-unit save data (words 14-37 always ALU; 12-13 handled above).
                d_out_comb <= alu_save_data;
              when 38 to 40 =>
                -- Packed decimal save data (words 0..2).
                d_out_comb <= packed_save_data;
              when 41 to 44 =>
                -- Padding.
                d_out_comb <= (others => '0');
              -- MC68882 extended frame words (idle 6-13, busy 45-52).
              -- Saves pending instruction pipeline state.
              -- Unreachable in FPU_68881 mode (word count < 45/6); optimized away.
              when 45 =>
                d_out_comb <= pending_valid_reg & "000000000000000" & pending_opword_reg;
              when 46 =>
                d_out_comb <= pending_command_reg & "00000000" &
                              pending_src_fmt_reg & pending_instr_type & pending_direction & pending_reg_to_reg;
              when 47 =>
                d_out_comb <= pending_operand_staging(31 downto 0);
              when 48 =>
                d_out_comb <= pending_operand_staging(63 downto 32);
              when 49 =>
                d_out_comb <= pending_operand_staging(95 downto 64);
              when 50 =>
                d_out_comb <= pending_instaddr_reg;
              when 51 =>
                d_out_comb <= std_logic_vector(to_unsigned(pending_dst_reg_idx_reg, 4)) &
                              std_logic_vector(to_unsigned(pending_src_reg_idx_reg, 4)) &
                              std_logic_vector(to_unsigned(fpu_op_t'pos(pending_decoded_op), 8)) &
                              std_logic_vector(to_unsigned(pending_xfer_word_count, 4)) &
                              std_logic_vector(to_unsigned(pending_xfer_word_idx, 4)) &
                              x"00";
              when others =>
                -- Word 52 (reserved) and any out-of-range.
                d_out_comb <= (others => '0');
            end case;
          else
            d_out_comb <= result_hi_reg;
          end if;
        when ADDR_RES_E =>
          d_out_comb(FP80_RESULT_EX_WIDTH-1 downto 0) <= result_ex_reg;
          d_out_comb(31 downto 16) <= result_ex_hi_reg;
        when ADDR_AUX_RES_L => d_out_comb <= aux_result_lo_reg;
        when ADDR_AUX_RES_H => d_out_comb <= aux_result_hi_reg;
        when ADDR_AUX_RES_E =>
          d_out_comb(FP80_RESULT_EX_WIDTH-1 downto 0) <= aux_result_ex_reg;
          d_out_comb(31 downto 16) <= aux_result_ex_hi_reg;
        when ADDR_STATUS =>
          -- STATUS register layout:
          --   Bit 0: valid (result ready)
          --   Bit 1: busy (engine active)
          --   Bit 2: frame_valid (save frame ready)
          --   Bit 3: frame_busy (save/restore in progress)
          --   Bit 4: cir_response_pending
          --   Bit 5: cir_protocol_violation
          --   Bit 6: cir_trap_pending
          d_out_comb(0) <= status_valid_reg;
          d_out_comb(1) <= status_busy_reg;
          d_out_comb(2) <= status_frame_valid_reg;
          d_out_comb(3) <= status_frame_busy_reg;
          d_out_comb(4) <= cir_response_pending_reg;
          d_out_comb(5) <= cir_protocol_violation_reg;
          d_out_comb(6) <= cir_trap_pending_reg;
        when ADDR_CIR_SAVE =>
          -- FSAVE format word (16-bit in lower half).
          d_out_comb <= x"0000" & frame_format_word_reg;
        when ADDR_CIR_RESPONSE =>
          d_out_comb <= cir_response_reg;
        when ADDR_INT_REGSELECT =>
          -- Table 9-1 Register Select (datasheet decode only).
          if ds_decode = '1' then
            d_out_comb <= x"0000" & cir_regselect_word;
          end if;
        when ADDR_INT_OPADDR =>
          -- Table 9-1 Operand Address (datasheet decode only).
          if ds_decode = '1' then
            d_out_comb <= cir_opaddr_reg;
          end if;
        when ADDR_FPCR =>
          d_out_comb <= fpcr_reg;
        when ADDR_FPSR =>
          d_out_comb <= fpsr_reg;
        when ADDR_FPIAR =>
          d_out_comb <= fpiar_reg;
        when ADDR_MOVE_CFG =>
          d_out_comb <= move_cfg_reg;
        when ADDR_CYCLE_CFG0 =>
          d_out_comb <= cfg0;
        when ADDR_CYCLE_CFG1 =>
          d_out_comb <= cfg1;
        when ADDR_CYCLE_TOTAL =>
          d_out_comb <= micro_total_reg;
        when ADDR_FRAME_W0 =>
          d_out_comb <= frame_mem_reg(0);
        when ADDR_FRAME_W1 =>
          d_out_comb <= frame_mem_reg(1);
        when ADDR_FRAME_W2 =>
          d_out_comb <= frame_mem_reg(2);
        when ADDR_FRAME_W3 =>
          d_out_comb <= frame_mem_reg(3);
        when others => d_out_comb <= (others => '0');
      end case;
    end if;
  end process;

  -- DSACK timing/handshake state machine.
  process(clk, reset_n)
    variable size_code : std_logic_vector(1 downto 0);
    variable assert_cycles : natural;
  begin
    if reset_n = '0' then
      dsack_state  <= DSACK_IDLE;
      dsack_count  <= 0;
      dsack_active <= '0';
      latched_size <= (others => '0');
      latched_a4   <= '0';
      d_out_reg    <= (others => '0');
      sync_read_latched <= '0';
    elsif rising_edge(clk) then
      if sync_read = '1' and start_access = '1' and dsack_state = DSACK_IDLE then
        d_out_reg <= d_out_comb;
        sync_read_latched <= '1';
      elsif start_access = '0' then
        sync_read_latched <= '0';
      end if;

      case dsack_state is
        when DSACK_IDLE =>
          dsack_active <= '0';
          if start_access = '1' then
            -- Port size per Table 9-2: SIZE low -> 8-bit; SIZE high with
            -- A0 low -> 16-bit; SIZE high with A0 high -> 32-bit.
            if size_n = '0' then
              size_code := "10";
            elsif a0_in = '0' then
              size_code := "01";
            else
              size_code := "00";
            end if;
            latched_size <= size_code;
            -- A4 selects the 16/32-bit DSACK encoding (Table 9-3).  In CIR
            -- mode the register code is A4..A1, so real A4 is a_in(3); the
            -- legacy-only codes 16..23 keep their historical a_in(4) meaning.
            -- With datasheet_cir_map_g the CIR address is A4..A1 only, so
            -- a_in(4) (A5) plays no part.
            if datasheet_cir_map_g and cir_mode_reg = '1' then
              latched_a4 <= a_in(3);
            elsif cir_mode_reg = '1' then
              latched_a4 <= a_in(3) or a_in(4);
            else
              latched_a4 <= a_in(4);
            end if;
            if bus_read_pin = '1' then
              assert_cycles := DSACK_ASSERT_CYCLES_READ;
            else
              assert_cycles := DSACK_ASSERT_CYCLES_WRITE;
            end if;
            if assert_cycles = 0 then
              dsack_active <= '1';
              dsack_state <= DSACK_ASSERTED;
            else
              dsack_count <= assert_cycles - 1;
              dsack_state <= DSACK_WAIT_ASSERT;
            end if;
          end if;
        when DSACK_WAIT_ASSERT =>
          if start_access = '0' then
            dsack_state <= DSACK_IDLE;
            dsack_active <= '0';
          elsif dsack_count = 0 then
            dsack_active <= '1';
            dsack_state <= DSACK_ASSERTED;
          else
            dsack_count <= dsack_count - 1;
          end if;
        when DSACK_ASSERTED =>
          dsack_active <= '1';
          if start_access = '0' then
            dsack_active <= '0';
            dsack_state <= DSACK_IDLE;
          end if;
      end case;
    end if;
  end process;

  -- DSACK line encoding from transfer size (and A4 for longword lane select).
  process(latched_size, latched_a4, dsack_active)
  begin
    dsack0_i <= '1';
    dsack1_i <= '1';
    if dsack_active = '1' then
      case latched_size is
        when "00" =>
          if latched_a4 = '1' then
            dsack1_i <= '0';
            dsack0_i <= '0';
          else
            dsack1_i <= '0';
            dsack0_i <= '1';
          end if;
        when "01" =>
          dsack1_i <= '0';
          dsack0_i <= '1';
        when "10" =>
          dsack1_i <= '1';
          dsack0_i <= '0';
        when others =>
          dsack1_i <= '1';
          dsack0_i <= '1';
      end case;
    end if;
  end process;

  -- =====================================================================
  -- CIR Coprocessor Interface Dialog Processes
  -- =====================================================================

  -- CIR register write handler — latches OpWord, Command, Condition, etc.
  cir_write_proc : process(clk, reset_n)
  begin
    if reset_n = '0' then
      cir_opword_reg <= (others => '0');
      cir_command_reg <= (others => '0');
      cir_condition_reg <= (others => '0');
      cir_instr_type <= (others => '0');
      cir_src_fmt <= (others => '0');
      cir_dst_reg_idx <= 0;
      cir_src_reg_idx <= 0;
      cir_reg_to_reg <= '0';
      cir_direction <= '0';
      cir_opword_written <= '0';
      cir_command_written <= '0';
      cir_condition_written <= '0';
      cir_control_ack <= '0';
      cir_abort_req <= '0';
      cir_operand_staging <= (others => '0');
      cir_operand_word_arrived <= '0';
      cir_operand_read_done <= '0';
      cir_operand_read_prev <= '0';
      cir_operand_write_prev <= '0';
      cir_save_read_done <= '0';
      cir_save_read_prev <= '0';
      cir_instaddr_reg <= (others => '0');
      cir_opaddr_reg <= (others => '0');
      cir_frame_data_reg <= (others => (others => '0'));
      cir_mode_reg <= '1';  -- Default CIR mode on (real MC68881 protocol)
    elsif rising_edge(clk) then
      -- Clear one-shot flags
      cir_control_ack <= '0';
      cir_abort_req <= '0';
      cir_operand_word_arrived <= '0';
      cir_operand_read_done <= '0';
      cir_save_read_done <= '0';

      -- CIR mode: controlled only by explicit writes to ADDR_CIR_RESPONSE.
      -- No auto-clear: CIR mode persists across dialogs (matches real 68881).
      if bus_write = '1' and addr = ADDR_CIR_RESPONSE then
        cir_mode_reg <= d_in_i(0);
      end if;

      -- Clear written flags when FSM consumes them (BEFORE bus_write handling
      -- so a fresh write in the same cycle takes priority over the clear).
      if cir_state_reg /= CIR_IDLE or cir_flags_consumed = '1' then
        cir_opword_written <= '0';
        cir_command_written <= '0';
        cir_condition_written <= '0';
      end if;
      -- 68882: clear pending seen flags only when the pending instruction is
      -- consumed (transition to CIR_PENDING_DECODE) or the FSM returns to IDLE.
      -- Previously this cleared on any exit from CIR_EXECUTE, which dropped a
      -- partially received pending instruction if the OpWord arrived before
      -- the Command and the ALU finished in between (DEF-CIR-001).
      if fpu_version_g = FPU_68882 then
        if cir_state_reg = CIR_PENDING_DECODE or cir_state_reg = CIR_IDLE then
          pending_opword_seen_reg <= '0';
          pending_cmd_seen_reg <= '0';
        end if;
      end if;

      -- Edge-detect register for operand writes (prevents multi-pulse from
      -- a single bus transaction that holds strobes active across clocks).
      if bus_write = '1' and addr = CIR_ADDR_OPERAND then
        cir_operand_write_prev <= '1';
      else
        cir_operand_write_prev <= '0';
      end if;

      -- Edge-detect for Save CIR reads (format word read during cpSAVE).
      if bus_read = '1' and addr = ADDR_CIR_SAVE then
        cir_save_read_prev <= '1';
      else
        cir_save_read_prev <= '0';
      end if;

      -- Detect host read of Save CIR during FSAVE format-word phase.
      if bus_read = '1' and addr = ADDR_CIR_SAVE
         and cir_save_read_prev = '0'
         and cir_state_reg = CIR_SAVE_FORMAT then
        cir_save_read_done <= '1';
      end if;

      -- Edge-detect for Operand CIR reads (prevents multi-pulse from sustained bus strobe).
      if bus_read = '1' and addr = CIR_ADDR_OPERAND then
        cir_operand_read_prev <= '1';
      else
        cir_operand_read_prev <= '0';
      end if;

      -- Detect host read of Operand CIR during destination transfer or FSAVE frame.
      if bus_read = '1' and addr = CIR_ADDR_OPERAND
         and cir_operand_read_prev = '0'
         and (cir_state_reg = CIR_XFER_DST or cir_state_reg = CIR_SAVE_FRAME) then
        cir_operand_read_done <= '1';
      end if;

      if bus_write = '1' then
        case addr is
          when CIR_ADDR_OPWORD =>
            -- Gate on cir_mode_reg: addr 4 overlaps ADDR_OPB_L in peripheral mode.
            if cir_mode_reg = '1' then
              cir_opword_reg <= d_in_i(15 downto 0);
              cir_instr_type <= d_in_i(8 downto 6);
              cir_opword_written <= '1';
              -- 68882: latch opword arrival during CIR_EXECUTE for pending pipeline.
              if fpu_version_g = FPU_68882 and cir_state_reg = CIR_EXECUTE then
                pending_opword_seen_reg <= '1';
              end if;
            end if;

          when CIR_ADDR_COMMAND =>
            -- Gate on cir_mode_reg: addr 5 overlaps ADDR_OPB_H in peripheral mode.
            if cir_mode_reg = '1' then
              cir_command_reg <= d_in_i(15 downto 0);
              cir_src_fmt <= d_in_i(12 downto 10);
              cir_dst_reg_idx <= to_integer(unsigned(d_in_i(9 downto 7)));
              cir_src_reg_idx <= to_integer(unsigned(d_in_i(12 downto 10)));
              cir_reg_to_reg <= not d_in_i(14);  -- MC68881: R/M=0=register, R/M=1=EA/memory
              cir_direction <= d_in_i(13);
              cir_command_written <= '1';
              -- 68882: latch command arrival during CIR_EXECUTE for pending pipeline.
              if fpu_version_g = FPU_68882 and cir_state_reg = CIR_EXECUTE then
                pending_cmd_seen_reg <= '1';
              end if;
            end if;

          when CIR_ADDR_CONDITION =>
            -- Gate on cir_mode_reg: addr 7 overlaps ADDR_RES_L in peripheral mode.
            if cir_mode_reg = '1' then
              cir_condition_reg <= d_in_i(5 downto 0);
              cir_condition_written <= '1';
            end if;

          when CIR_ADDR_OPERAND =>
            -- Store operand word during source transfer.
            -- Edge-detect: only pulse on rising edge of bus_write to this addr
            -- to prevent multi-pulse from a sustained bus strobe.
            if cir_state_reg = CIR_XFER_SRC and cir_operand_write_prev = '0' then
              case cir_xfer_word_idx is
                when 0 => cir_operand_staging(31 downto 0) <= d_in_i;
                when 1 => cir_operand_staging(63 downto 32) <= d_in_i;
                when 2 => cir_operand_staging(95 downto 64) <= d_in_i;
                when others => null;
              end case;
              cir_operand_word_arrived <= '1';
            end if;
            -- 68882: store operand word during pending source transfer.
            if cir_state_reg = CIR_PENDING_XFER_SRC and cir_operand_write_prev = '0' then
              cir_operand_word_arrived <= '1';
            end if;
            -- Store frame data word during FRESTORE frame transfer.
            if cir_state_reg = CIR_RESTORE_FRAME and cir_operand_write_prev = '0' then
              if cir_restore_word_idx < CIR_FRAME_BUSY_HDR then
                cir_frame_data_reg(cir_restore_word_idx) <= d_in_i;
              end if;
              -- Capture incoming word for sub-unit restore routing.
              cir_restore_word_data <= d_in_i;
              cir_operand_word_arrived <= '1';
            end if;

          when CIR_ADDR_INSTADDR =>
            -- Capture CPU's instruction PC for FPIAR.
            cir_instaddr_reg <= d_in_i;

          when ADDR_INT_OPADDR =>
            -- Table 9-1 Operand Address (datasheet decode only).
            if ds_decode = '1' then
              cir_opaddr_reg <= d_in_i;
            end if;

          when CIR_ADDR_CONTROL =>
            -- Gate on cir_mode_reg: addr 1 overlaps ADDR_OPA_L in peripheral mode.
            if cir_mode_reg = '1' then
              cir_control_ack <= d_in_i(0);
              cir_abort_req <= '1';
            end if;

          when others =>
            null;
        end case;
      end if;

      -- (Flag clearing moved above bus_write handling for cpSAVE preemption.)

      -- Fill operand staging for reg→mem transfer when FSM enters CIR_XFER_DST.
      -- The dialog proc transitions to CIR_XFER_DST from CIR_DECODE; we detect
      -- that transition on the next edge (CIR_XFER_DST with word_idx=0).
      if cir_state_reg = CIR_XFER_DST and cir_xfer_word_idx = 0
         and cir_operand_read_done = '0' then
        -- Convert FP register to destination format and pack into staging.
        -- cir_dst_reg_idx = source FP register (bits[9:7] of command word).
        -- cir_src_fmt = destination memory format (bits[12:10]).
        case cir_src_fmt is
          when CIR_SRC_SINGLE =>
            cir_operand_staging(31 downto 0) <= conv_single_out;
          when CIR_SRC_LONG =>
            cir_operand_staging(31 downto 0) <=
              std_logic_vector(to_signed(
                fp80_to_int_trunc(fp_reg_file_reg(cir_dst_reg_idx)), 32));
          when CIR_SRC_WORD =>
            cir_operand_staging(31 downto 0) <= x"0000" &
              std_logic_vector(to_signed(
                fp80_to_int_trunc(fp_reg_file_reg(cir_dst_reg_idx)), 16));
          when CIR_SRC_BYTE =>
            cir_operand_staging(31 downto 0) <= x"000000" &
              std_logic_vector(to_signed(
                fp80_to_int_trunc(fp_reg_file_reg(cir_dst_reg_idx)), 8));
          when CIR_SRC_DOUBLE =>
            -- Double: word 0 = upper 32, word 1 = lower 32
            cir_operand_staging(63 downto 0) <= conv_double_out;
          when CIR_SRC_EXTENDED =>
            -- Extended: word 0 = sign+exp (bits 31-16 in the datasheet map,
            -- low half zero; bits 15-0 in the legacy map), word 1 = mant_hi,
            -- word 2 = mant_lo.
            if datasheet_cir_map_g then
              cir_operand_staging(31 downto 0) <=
                fp_reg_file_reg(cir_dst_reg_idx)(79 downto 64) & x"0000";
            else
              cir_operand_staging(15 downto 0) <=
                fp_reg_file_reg(cir_dst_reg_idx)(79 downto 64);
            end if;
            cir_operand_staging(63 downto 32) <=
              fp_reg_file_reg(cir_dst_reg_idx)(63 downto 32);
            cir_operand_staging(95 downto 64) <=
              fp_reg_file_reg(cir_dst_reg_idx)(31 downto 0);
          when others =>
            cir_operand_staging <= (others => '0');
        end case;
      end if;
    end if;
  end process;

  -- CIR dialog state machine — drives FSM state transitions.
  cir_dialog_proc : process(clk, reset_n)
  begin
    if reset_n = '0' then
      cir_state_reg <= CIR_IDLE;
      cir_xfer_word_idx <= 0;
      cir_xfer_word_count <= 0;
      cir_launch_alu <= '0';
      cir_flags_consumed <= '0';
      cir_restore_null_req <= '0';
      cir_restore_commit_req <= '0';
      alu_save_req_reg <= '0';
      alu_restore_req_reg <= '0';
      alu_restore_wr_reg <= '0';
      packed_restore_wr <= '0';
      cir_exc_vector <= (others => '0');
      pending_valid_reg <= '0';
      pending_launch_reg <= '0';
      pending_skip_valid_reg <= 0;
    elsif rising_edge(clk) then
      cir_launch_alu <= '0';  -- default: clear one-shot pulse
      cir_flags_consumed <= '0';
      cir_restore_null_req <= '0';
      cir_restore_commit_req <= '0';
      alu_save_req_reg <= '0';
      alu_restore_wr_reg <= '0';
      packed_restore_wr <= '0';
      pending_launch_reg <= '0';  -- default: clear one-shot pulse

      case cir_state_reg is

        when CIR_IDLE =>
          -- cpGEN: standard protocol (both OpWord + Command written)
          if cir_opword_written = '1' and cir_command_written = '1' and
             (cir_instr_type = CIR_TYPE_CPGEN) then
            cir_state_reg <= CIR_DECODE;
          -- cpGEN: SFP004 command-only (no OpWord written).
          -- When no OpWord is present, the instruction is always cpGEN:
          -- cpBcc/cpScc require a Condition write, cpSAVE/cpRESTORE require
          -- an OpWord with their type bits.  No cir_instr_type check needed.
          -- Supports Atari SFP004/Mega STE peripheral protocol where the
          -- 68000 writes only the Command register to start a dialog.
          elsif cir_command_written = '1' and cir_opword_written = '0' then
            cir_state_reg <= CIR_DECODE;
          end if;
          -- cpBcc/cpScc: wait for OpWord + Condition write
          if cir_opword_written = '1' and cir_condition_written = '1' and
             (cir_instr_type = CIR_TYPE_CPCOND or
              cir_instr_type = CIR_TYPE_CPBCC_W or
              cir_instr_type = CIR_TYPE_CPBCC_L) then
            cir_state_reg <= CIR_COND_EVAL;
          end if;
          -- cpSAVE: trigger frame capture via handshake
          if cir_opword_written = '1' and cir_instr_type = CIR_TYPE_CPSAVE then
            cir_save_req <= '1';
            cir_state_reg <= CIR_SAVE_WAIT;
          end if;
          -- cpRESTORE: request format word from CPU
          if cir_opword_written = '1' and cir_instr_type = CIR_TYPE_CPRESTORE then
            cir_restore_word_idx <= 0;
            cir_state_reg <= CIR_RESTORE_FORMAT;
          end if;
          -- Catch-all: clear stale flags for undefined instruction types
          -- ("110"/"111") to prevent them from blocking future operations.
          if cir_opword_written = '1' and
             cir_instr_type /= CIR_TYPE_CPGEN and
             cir_instr_type /= CIR_TYPE_CPCOND and
             cir_instr_type /= CIR_TYPE_CPBCC_W and
             cir_instr_type /= CIR_TYPE_CPBCC_L and
             cir_instr_type /= CIR_TYPE_CPSAVE and
             cir_instr_type /= CIR_TYPE_CPRESTORE then
            cir_flags_consumed <= '1';
          end if;

        when CIR_DECODE =>
          if cir_reg_to_reg = '1' then
            -- Register-to-register (R/M=0 in Motorola convention): launch ALU.
            -- MOVE ops bypass the ALU, so go directly to IDLE.
            -- Note: FMOVECR is not supported through CIR (only peripheral mode).
            cir_launch_alu <= '1';
            if op_class(cir_decoded_op) = OP_CLASS_MOVE then
              cir_state_reg <= CIR_IDLE;
            else
              cir_state_reg <= CIR_EXECUTE;
            end if;
          elsif cir_direction = '1' then
            -- Register→memory (FMOVE FPn,<ea>): convert and present data.
            -- cir_dst_reg_idx holds the source FP register (bits[9:7]).
            -- cir_src_fmt holds the destination memory format (bits[12:10]).
            cir_xfer_word_count <= cir_src_word_count(cir_src_fmt);
            cir_xfer_word_idx <= 0;
            cir_state_reg <= CIR_XFER_DST;
          else
            -- Memory→register: request operand transfer from host.
            cir_xfer_word_count <= cir_src_word_count(cir_src_fmt);
            cir_xfer_word_idx <= 0;
            cir_state_reg <= CIR_XFER_SRC;
          end if;

        when CIR_XFER_SRC =>
          -- Wait for host to write operand words via Operand CIR.
          -- cir_operand_word_arrived is pulsed by the bus write process.
          -- The host may instead cut the dialog short (bus error on the
          -- operand transfer): a Control CIR write abandons the instruction,
          -- and the handler's FSAVE / FRESTORE must be honoured here too.
          if cir_abort_req = '1' then
            cir_xfer_word_idx <= 0;
            cir_state_reg <= CIR_IDLE;
          elsif cir_opword_written = '1' and cir_instr_type = CIR_TYPE_CPSAVE then
            cir_xfer_word_idx <= 0;
            cir_save_req <= '1';
            cir_state_reg <= CIR_SAVE_WAIT;
          elsif cir_opword_written = '1' and cir_instr_type = CIR_TYPE_CPRESTORE then
            cir_xfer_word_idx <= 0;
            cir_restore_word_idx <= 0;
            cir_state_reg <= CIR_RESTORE_FORMAT;
          elsif cir_operand_word_arrived = '1' then
            if cir_xfer_word_idx + 1 >= cir_xfer_word_count then
              -- All words received.  Transition to CIR_XFER_SRC_WAIT
              -- for two hold cycles so the format conversion path
              -- (cir_operand_staging -> operand_reg) has 4 clock periods
              -- to settle at 33 MHz (MCP=4, 121.2ns budget).
              cir_xfer_word_idx <= cir_xfer_word_idx + 1;
              cir_state_reg <= CIR_XFER_SRC_WAIT;
            else
              cir_xfer_word_idx <= cir_xfer_word_idx + 1;
            end if;
          end if;

        when CIR_XFER_SRC_WAIT =>
          -- First hold state: format conversion path settles (MCP=4, 4-cycle
          -- separation from last cir_operand_staging write).
          cir_state_reg <= CIR_XFER_SRC_WAIT2;

        when CIR_XFER_SRC_WAIT2 =>
          -- Second hold state: launch ALU.
          cir_launch_alu <= '1';
          if op_class(cir_decoded_op) = OP_CLASS_MOVE then
            cir_state_reg <= CIR_IDLE;
          else
            cir_state_reg <= CIR_EXECUTE;
          end if;

        when CIR_EXECUTE =>
          -- Wait for ALU completion. Go to CIR_EXECUTE_DONE so that
          -- bus_frame_proc has time to update fpsr_reg with exception flags
          -- (VHDL signal semantics: same-edge write not visible until next cycle).
          -- pending_skip_valid_reg: after pending auto-launch, skip 2 cycles of
          -- stale valid (ALU needs 1 cycle to see start, 1 more to clear valid).
          if pending_skip_valid_reg > 0 then
            pending_skip_valid_reg <= pending_skip_valid_reg - 1;
          elsif valid = '1' then
            cir_state_reg <= CIR_EXECUTE_DONE;
          -- MC68882 pending instruction pipeline: accept new cpGEN while ALU busy.
          -- Use latched seen flags (opword/command may arrive on separate bus cycles;
          -- cir_opword_written/cir_command_written are cleared each cycle in non-IDLE states).
          elsif fpu_version_g = FPU_68882
                and pending_opword_seen_reg = '1' and pending_cmd_seen_reg = '1'
                and pending_valid_reg = '0'
                and cir_instr_type = CIR_TYPE_CPGEN then
            pending_opword_reg <= cir_opword_reg;
            pending_command_reg <= cir_command_reg;
            pending_instr_type <= cir_instr_type;
            pending_src_fmt_reg <= cir_src_fmt;
            pending_dst_reg_idx_reg <= to_integer(unsigned(cir_command_reg(9 downto 7)));
            pending_src_reg_idx_reg <= to_integer(unsigned(cir_command_reg(12 downto 10)));
            pending_decoded_op <= cir_decode_cpgen_opcode(cir_command_reg);
            pending_reg_to_reg <= not cir_command_reg(14);  -- MC68881: R/M=0=register
            pending_direction <= cir_command_reg(13);
            pending_instaddr_reg <= cir_instaddr_reg;
            -- Note: cir_opword_written/cir_command_written are driven by the bus write
            -- process and will be auto-cleared on next cycle when cir_state /= CIR_IDLE.
            cir_state_reg <= CIR_PENDING_DECODE;
          end if;
          -- cpSAVE preemption: allow FSAVE to suspend an in-progress computation.
          if cir_opword_written = '1' and cir_instr_type = CIR_TYPE_CPSAVE then
            cir_save_req <= '1';
            cir_state_reg <= CIR_SAVE_WAIT;
          end if;

        when CIR_EXECUTE_DONE =>
          -- FPSR EXC byte is now stable. Check FPCR exception enables.
          -- MC68881 post-instruction priority (highest first): SNAN > OPERR > OVFL > UNFL > DZ > INEX2 > INEX1.
          -- (BSUN is handled separately in CIR_COND_CHECK for conditional instructions.)
          if fpsr_reg(FPSR_EXC_LSB + FPSR_EXC_SNAN) = '1' and
             fpcr_reg(FPCR_EXC_EN_SNAN) = '1' then
            cir_exc_vector <= CIR_VEC_SNAN;
            cir_state_reg <= CIR_EXCEPT_POST;
          elsif fpsr_reg(FPSR_EXC_LSB + FPSR_EXC_OPERR) = '1' and
                fpcr_reg(FPCR_EXC_EN_OPERR) = '1' then
            cir_exc_vector <= CIR_VEC_OPERR;
            cir_state_reg <= CIR_EXCEPT_POST;
          elsif fpsr_reg(FPSR_EXC_LSB + FPSR_EXC_OVFL) = '1' and
                fpcr_reg(FPCR_EXC_EN_OVFL) = '1' then
            cir_exc_vector <= CIR_VEC_OVERFL;
            cir_state_reg <= CIR_EXCEPT_POST;
          elsif fpsr_reg(FPSR_EXC_LSB + FPSR_EXC_UNFL) = '1' and
                fpcr_reg(FPCR_EXC_EN_UNFL) = '1' then
            cir_exc_vector <= CIR_VEC_UNDERFL;
            cir_state_reg <= CIR_EXCEPT_POST;
          elsif fpsr_reg(FPSR_EXC_LSB + FPSR_EXC_DZ) = '1' and
                fpcr_reg(FPCR_EXC_EN_DZ) = '1' then
            cir_exc_vector <= CIR_VEC_DIVZERO;
            cir_state_reg <= CIR_EXCEPT_POST;
          elsif fpsr_reg(FPSR_EXC_LSB + FPSR_EXC_INEX2) = '1' and
                fpcr_reg(FPCR_EXC_EN_INEX2) = '1' then
            cir_exc_vector <= CIR_VEC_INEXACT;
            cir_state_reg <= CIR_EXCEPT_POST;
          elsif fpsr_reg(FPSR_EXC_LSB + FPSR_EXC_INEX1) = '1' and
                fpcr_reg(FPCR_EXC_EN_INEX1) = '1' then
            cir_exc_vector <= CIR_VEC_INEXACT;
            cir_state_reg <= CIR_EXCEPT_POST;
          else
            -- No enabled exception. Check for pending instruction (68882).
            if fpu_version_g = FPU_68882 and pending_valid_reg = '1' then
              -- Auto-launch pending instruction.
              -- Cannot write to cir_command_reg etc. (driven by bus write process).
              -- Use pending_launch_reg pulse → handled by bus_frame_proc/alu_control_proc.
              pending_valid_reg <= '0';
              pending_launch_reg <= '1';
              pending_skip_valid_reg <= 2;  -- Guard: skip 2 cycles of stale ALU valid
              if pending_reg_to_reg = '1' then
                if op_class(pending_decoded_op) = OP_CLASS_MOVE then
                  cir_state_reg <= CIR_IDLE;
                else
                  cir_state_reg <= CIR_EXECUTE;
                end if;
              elsif pending_direction = '1' then
                cir_xfer_word_count <= cir_src_word_count(pending_src_fmt_reg);
                cir_xfer_word_idx <= 0;
                cir_state_reg <= CIR_XFER_DST;
              else
                -- Mem-to-reg: operands in pending_operand_staging, need format conversion.
                -- pending_launch_reg will trigger conversion + launch in bus_frame_proc.
                cir_state_reg <= CIR_EXECUTE;
              end if;
            else
              cir_state_reg <= CIR_IDLE;
            end if;
          end if;

        when CIR_XFER_DST =>
          -- Host reads operand words via CIR_ADDR_OPERAND, or cuts the
          -- dialog short (see CIR_XFER_SRC).
          if cir_abort_req = '1' then
            cir_xfer_word_idx <= 0;
            cir_state_reg <= CIR_IDLE;
          elsif cir_opword_written = '1' and cir_instr_type = CIR_TYPE_CPSAVE then
            cir_xfer_word_idx <= 0;
            cir_save_req <= '1';
            cir_state_reg <= CIR_SAVE_WAIT;
          elsif cir_opword_written = '1' and cir_instr_type = CIR_TYPE_CPRESTORE then
            cir_xfer_word_idx <= 0;
            cir_restore_word_idx <= 0;
            cir_state_reg <= CIR_RESTORE_FORMAT;
          elsif cir_operand_read_done = '1' then
            if cir_xfer_word_idx + 1 >= cir_xfer_word_count then
              -- Hold state one extra cycle so d_out_comb returns staging
              -- data through the dsack assertion window.  Don't increment
              -- word_idx so the mux continues returning the correct word.
              cir_state_reg <= CIR_XFER_DST_WAIT;
            else
              cir_xfer_word_idx <= cir_xfer_word_idx + 1;
            end if;
          end if;

        when CIR_XFER_DST_WAIT =>
          cir_state_reg <= CIR_IDLE;

        when CIR_COND_EVAL =>
          -- Launch condition evaluation through alu_control_proc.
          -- PROG_CTRL ops complete combinationally within op_issue_pulse.
          -- Go to CIR_COND_WAIT so cir_trap_pending_reg (set by alu_control_proc
          -- on this same edge) is visible on the next cycle.
          cir_launch_alu <= '1';
          cir_state_reg <= CIR_COND_WAIT;

        when CIR_COND_WAIT =>
          -- alu_control_proc processes the launch on this cycle and sets
          -- cir_trap_pending_reg. The new value isn't visible until next cycle.
          cir_state_reg <= CIR_COND_CHECK;

        when CIR_COND_CHECK =>
          -- Now cir_trap_pending_reg from alu_control_proc is stable.
          -- FTRAPcc traps are handled by the CPU in CIR mode — the FPU just
          -- reports cond_true in the response word.
          if cir_trap_pending_reg = '1' then
            cir_exc_vector <= CIR_VEC_BSUN;
            cir_state_reg <= CIR_EXCEPT_PRE;
          else
            cir_state_reg <= CIR_IDLE;
          end if;

        when CIR_EXCEPT_PRE =>
          if cir_control_ack = '1' then
            cir_state_reg <= CIR_IDLE;
          end if;

        when CIR_EXCEPT_MID =>
          if cir_control_ack = '1' then
            cir_state_reg <= CIR_IDLE;
          end if;

        when CIR_EXCEPT_POST =>
          if cir_control_ack = '1' then
            cir_state_reg <= CIR_IDLE;
          end if;

        when CIR_SAVE_WAIT =>
          -- Wait one cycle for frame type determination, then present format word.
          -- Determine frame type from fpu_initialized_reg and ALU busy state.
          if fpu_initialized_reg = '0' then
            frame_format_word_reg <= CIR_FRAME_NULL_FW;
            cir_save_word_idx <= 0;
            cir_xfer_word_count <= 0;  -- Null: 0 data words
          elsif busy = '1' then
            frame_format_word_reg <= VER_FRAME_BUSY_FW;
            cir_save_word_idx <= 0;
            cir_xfer_word_count <= VER_FRAME_BUSY_WORDS;  -- Busy: 45/53 data words
            alu_save_req_reg <= '1';  -- Trigger sub-unit state snapshot
          else
            frame_format_word_reg <= VER_FRAME_IDLE_FW;
            cir_save_word_idx <= 0;
            cir_xfer_word_count <= VER_FRAME_IDLE_WORDS;  -- Idle: 6/14 data words
          end if;
          cir_save_req <= '0';
          cir_state_reg <= CIR_SAVE_FORMAT;

        when CIR_SAVE_FORMAT =>
          -- Format word ready in frame_format_word_reg. Wait for host to read
          -- Save CIR (ADDR_CIR_SAVE). On read: advance to frame or complete.
          if cir_save_read_done = '1' then
            if cir_xfer_word_count = 0 then
              -- Null frame: no data words to transfer.
              cir_state_reg <= CIR_IDLE;
            else
              cir_state_reg <= CIR_SAVE_FRAME;
            end if;
          end if;

        when CIR_SAVE_FRAME =>
          -- Host reads Operand CIR (ADDR_RES_H / CIR_ADDR_OPERAND) word by word.
          -- cir_operand_read_done pulses on each read.
          if cir_operand_read_done = '1' then
            if cir_save_word_idx + 1 >= cir_xfer_word_count then
              -- All frame words transferred. Hold one extra cycle for read window.
              cir_state_reg <= CIR_XFER_DST_WAIT;
            else
              cir_save_word_idx <= cir_save_word_idx + 1;
            end if;
          end if;

        when CIR_RESTORE_FORMAT =>
          -- Wait for host to write format word to Restore CIR (ADDR_CIR_RESTORE).
          -- cir_restore_trigger pulses on write.
          if cir_restore_trigger = '1' then
            if cir_restore_fw_reg = CIR_FRAME_NULL_FW then
              -- Null frame: reset FPU to power-on state, no data follows.
              cir_restore_null_req <= '1';
              pending_valid_reg <= '0';  -- Clear 68882 pending queue on null restore.
              cir_state_reg <= CIR_IDLE;
            elsif is_valid_idle_fw(cir_restore_fw_reg) then
              -- Idle frame: expect 6 (68881) or 14 (68882) data words.
              -- Clear pending queue: 68881 frames lack pending state words,
              -- so stale pending_valid_reg from a prior context must not survive.
              pending_valid_reg <= '0';
              cir_restore_word_idx <= 0;
              cir_xfer_word_count <= idle_words_for_fw(cir_restore_fw_reg);
              cir_state_reg <= CIR_RESTORE_FRAME;
            elsif is_valid_busy_fw(cir_restore_fw_reg) then
              -- Busy frame: expect 45 (68881) or 53 (68882) data words.
              -- Clear pending queue: 68881 frames lack pending state words.
              -- 68882 frames will re-set pending_valid_reg from word 45/0.
              pending_valid_reg <= '0';
              cir_restore_word_idx <= 0;
              cir_xfer_word_count <= busy_words_for_fw(cir_restore_fw_reg);
              alu_restore_req_reg <= '1';  -- Hold high for sub-unit restore gating
              cir_state_reg <= CIR_RESTORE_FRAME;
            else
              -- Invalid format word: Pre-Instruction Exception.
              cir_exc_vector <= CIR_VEC_FORMAT;  -- Format error vector ($0E = 14)
              cir_state_reg <= CIR_EXCEPT_PRE;
            end if;
          end if;

        when CIR_RESTORE_FRAME =>
          -- Host writes frame data words to Operand CIR.
          if cir_operand_word_arrived = '1' then
            -- Route incoming word to appropriate sub-unit restore port.
            if cir_restore_word_idx >= 12 and cir_restore_word_idx <= 37 then
              alu_restore_wr_reg <= '1';  -- ALU + trig + divrem + modrem_post (26 words)
            elsif cir_restore_word_idx >= 38 and cir_restore_word_idx <= 40 then
              packed_restore_wr <= '1';   -- Packed decimal (3 words)
            end if;
            -- MC68882 pending instruction restore from extra frame words.
            -- Idle frame: pending state in words 6-13 (overlaps header staging buffer).
            -- Busy frame: pending state in words 45-52.
            -- Determine the base offset for pending data based on frame type.
            if is_valid_idle_fw(cir_restore_fw_reg)
               and cir_restore_word_idx >= 6 and cir_restore_word_idx <= 13 then
              case cir_restore_word_idx - 6 is
                when 0 =>
                  pending_valid_reg <= d_in_i(31);
                  pending_opword_reg <= d_in_i(15 downto 0);
                when 1 =>
                  pending_command_reg <= d_in_i(31 downto 16);
                  pending_src_fmt_reg <= d_in_i(7 downto 5);
                  pending_instr_type <= d_in_i(4 downto 2);
                  pending_direction <= d_in_i(1);
                  pending_reg_to_reg <= d_in_i(0);
                when 2 =>
                  pending_operand_staging(31 downto 0) <= d_in_i;
                when 3 =>
                  pending_operand_staging(63 downto 32) <= d_in_i;
                when 4 =>
                  pending_operand_staging(95 downto 64) <= d_in_i;
                when 5 =>
                  pending_instaddr_reg <= d_in_i;
                when 6 =>
                  pending_dst_reg_idx_reg <= to_integer(unsigned(d_in_i(31 downto 28)));
                  pending_src_reg_idx_reg <= to_integer(unsigned(d_in_i(27 downto 24)));
                  pending_decoded_op <= fpu_op_t'val(to_integer(unsigned(d_in_i(23 downto 16))));
                  pending_xfer_word_count <= to_integer(unsigned(d_in_i(15 downto 12)));
                  pending_xfer_word_idx <= to_integer(unsigned(d_in_i(11 downto 8)));
                when others =>
                  null;  -- Word 13 (7): reserved
              end case;
            elsif is_valid_busy_fw(cir_restore_fw_reg)
                  and cir_restore_word_idx >= 45 and cir_restore_word_idx <= 52 then
              case cir_restore_word_idx - 45 is
                when 0 =>
                  pending_valid_reg <= d_in_i(31);
                  pending_opword_reg <= d_in_i(15 downto 0);
                when 1 =>
                  pending_command_reg <= d_in_i(31 downto 16);
                  pending_src_fmt_reg <= d_in_i(7 downto 5);
                  pending_instr_type <= d_in_i(4 downto 2);
                  pending_direction <= d_in_i(1);
                  pending_reg_to_reg <= d_in_i(0);
                when 2 =>
                  pending_operand_staging(31 downto 0) <= d_in_i;
                when 3 =>
                  pending_operand_staging(63 downto 32) <= d_in_i;
                when 4 =>
                  pending_operand_staging(95 downto 64) <= d_in_i;
                when 5 =>
                  pending_instaddr_reg <= d_in_i;
                when 6 =>
                  pending_dst_reg_idx_reg <= to_integer(unsigned(d_in_i(31 downto 28)));
                  pending_src_reg_idx_reg <= to_integer(unsigned(d_in_i(27 downto 24)));
                  pending_decoded_op <= fpu_op_t'val(to_integer(unsigned(d_in_i(23 downto 16))));
                  pending_xfer_word_count <= to_integer(unsigned(d_in_i(15 downto 12)));
                  pending_xfer_word_idx <= to_integer(unsigned(d_in_i(11 downto 8)));
                when others =>
                  null;  -- Word 52 (7): reserved
              end case;
            end if;
            if cir_restore_word_idx + 1 >= cir_xfer_word_count then
              -- All frame words received. Request commit via bus_frame_proc.
              cir_restore_commit_req <= '1';
              alu_restore_req_reg <= '0';
              cir_state_reg <= CIR_IDLE;
            else
              cir_restore_word_idx <= cir_restore_word_idx + 1;
            end if;
          end if;

        -- MC68882 pending instruction pipeline states.
        when CIR_PENDING_DECODE =>
          -- Mirrors CIR_DECODE but for the pending instruction.
          -- ALU completion takes priority in all pending states.
          if valid = '1' then
            cir_state_reg <= CIR_EXECUTE_DONE;
          elsif pending_reg_to_reg = '1' then
            -- Reg-to-reg: no operand transfer needed.
            pending_valid_reg <= '1';
            cir_state_reg <= CIR_EXECUTE;  -- Return to waiting for ALU
          elsif pending_direction = '0' then
            -- Mem-to-reg: need operand data from CPU.
            pending_xfer_word_count <= cir_src_word_count(pending_src_fmt_reg);
            pending_xfer_word_idx <= 0;
            cir_state_reg <= CIR_PENDING_XFER_SRC;
          else
            -- Reg-to-mem: no operand fetch needed (output after execution).
            pending_valid_reg <= '1';
            cir_state_reg <= CIR_EXECUTE;
          end if;

        when CIR_PENDING_XFER_SRC =>
          -- Accept operand words into pending staging buffer.
          if valid = '1' then
            cir_state_reg <= CIR_EXECUTE_DONE;
          elsif cir_operand_word_arrived = '1' then
            case pending_xfer_word_idx is
              when 0 => pending_operand_staging(31 downto 0) <= d_in_i;
              when 1 => pending_operand_staging(63 downto 32) <= d_in_i;
              when 2 => pending_operand_staging(95 downto 64) <= d_in_i;
              when others => null;
            end case;
            if pending_xfer_word_idx + 1 >= pending_xfer_word_count then
              cir_state_reg <= CIR_PENDING_XFER_SRC_WAIT;
            else
              pending_xfer_word_idx <= pending_xfer_word_idx + 1;
            end if;
          end if;

        when CIR_PENDING_XFER_SRC_WAIT =>
          -- Hold cycle 1 (mirrors CIR_XFER_SRC_WAIT).
          -- Do NOT shortcut to CIR_EXECUTE_DONE on valid here — must
          -- always pass through WAIT2/WAIT3 to guarantee 5-cycle MCP from
          -- pending_operand_staging write to operand_reg load.
          cir_state_reg <= CIR_PENDING_XFER_SRC_WAIT2;

        when CIR_PENDING_XFER_SRC_WAIT2 =>
          -- Hold cycle 2.
          cir_state_reg <= CIR_PENDING_XFER_SRC_WAIT3;

        when CIR_PENDING_XFER_SRC_WAIT3 =>
          -- Hold cycle 3.  Format conversion path has now had 4 cycles
          -- to settle (write @ T0, WAIT @ T1, WAIT2 @ T2, WAIT3 @ T3).
          -- pending_launch_reg fires earliest at CIR_EXECUTE_DONE (T4+),
          -- bus_frame_proc samples one cycle later (T5+) = 5-cycle MCP.
          pending_valid_reg <= '1';
          if valid = '1' then
            cir_state_reg <= CIR_EXECUTE_DONE;
          else
            cir_state_reg <= CIR_EXECUTE;  -- Return to waiting for ALU
          end if;

      end case;
    end if;
  end process;

  -- Combinational response primitive generation from FSM state.
  cir_response_gen : process(all)
    variable xfer_len : natural range 0 to 255;
  begin
    -- Evaluate-and-transfer length in bytes.  The legacy map always counts
    -- 32-bit words; the datasheet map gives byte/word operands their size.
    xfer_len := cir_xfer_word_count * 4;
    if datasheet_cir_map_g and cir_command_reg(15 downto 14) = "01" then
      if cir_src_fmt = CIR_SRC_BYTE then
        xfer_len := 1;
      elsif cir_src_fmt = CIR_SRC_WORD then
        xfer_len := 2;
      end if;
    end if;
    case cir_state_reg is
      when CIR_IDLE =>
        cir_response_prim <= CIR_PRIM_NULL;
      when CIR_DECODE =>
        cir_response_prim <= CIR_PRIM_BUSY;
      when CIR_EXECUTE =>
        if fpu_version_g = FPU_68882 and pending_valid_reg = '0' then
          cir_response_prim <= CIR_PRIM_NULL;  -- Ready to accept pending instruction
        else
          cir_response_prim <= CIR_PRIM_BUSY;
        end if;
      when CIR_EXECUTE_DONE =>
        cir_response_prim <= CIR_PRIM_BUSY;
      when CIR_XFER_SRC =>
        -- AN-947: Evaluate EA + Transfer Data, CPU→FPU (CA=1, DR=0, len=bytes)
        cir_response_prim <= "1001" & "0110" &
          std_logic_vector(to_unsigned(xfer_len, 8));
      when CIR_XFER_SRC_WAIT =>
        cir_response_prim <= CIR_PRIM_BUSY;
      when CIR_XFER_SRC_WAIT2 =>
        cir_response_prim <= CIR_PRIM_BUSY;
      when CIR_XFER_DST =>
        -- AN-947: Evaluate EA + Transfer Data, FPU→CPU (CA=1, DR=1, len=bytes)
        cir_response_prim <= "1011" & "0010" &
          std_logic_vector(to_unsigned(xfer_len, 8));
      when CIR_XFER_DST_WAIT =>
        cir_response_prim <= CIR_PRIM_BUSY;
      when CIR_COND_EVAL =>
        cir_response_prim <= CIR_PRIM_BUSY;
      when CIR_COND_WAIT =>
        cir_response_prim <= CIR_PRIM_BUSY;
      when CIR_COND_CHECK =>
        cir_response_prim <= CIR_PRIM_BUSY;
      when CIR_EXCEPT_PRE =>
        cir_response_prim <= CIR_RESP_EXCEPT_PRE & "0" & "00" & cir_exc_vector;
      when CIR_EXCEPT_MID =>
        cir_response_prim <= CIR_RESP_EXCEPT_MID & "0" & "00" & cir_exc_vector;
      when CIR_EXCEPT_POST =>
        cir_response_prim <= CIR_RESP_EXCEPT_POST & "0" & "00" & cir_exc_vector;
      when CIR_SAVE_WAIT =>
        cir_response_prim <= CIR_PRIM_BUSY;
      when CIR_SAVE_FORMAT | CIR_SAVE_FRAME =>
        cir_response_prim <= CIR_PRIM_BUSY;
      when CIR_RESTORE_FORMAT | CIR_RESTORE_FRAME =>
        cir_response_prim <= CIR_PRIM_BUSY;
      -- MC68882 pending instruction pipeline states.
      when CIR_PENDING_DECODE =>
        cir_response_prim <= CIR_PRIM_BUSY;
      when CIR_PENDING_XFER_SRC =>
        -- AN-947: Pending transfer to-CP (same encoding as CIR_XFER_SRC).
        cir_response_prim <= "1001" & "0110" &
          std_logic_vector(to_unsigned(pending_xfer_word_count * 4, 8));
      when CIR_PENDING_XFER_SRC_WAIT | CIR_PENDING_XFER_SRC_WAIT2
         | CIR_PENDING_XFER_SRC_WAIT3 =>
        cir_response_prim <= CIR_PRIM_BUSY;
    end case;
  end process;

  -- CIR reads use a registered data path; other reads are combinational.
  -- sync_read_latched holds the registered path active through the full bus
  -- access even if the FSM state changes mid-cycle (e.g. CIR_XFER_DST → IDLE).
  d_out_core <= d_out_reg when (sync_read = '1' or sync_read_latched = '1') else d_out_comb;
  dsack0_n <= dsack0_i;
  dsack1_n <= dsack1_i;
  -- SENSE is a presence-detect strap grounded on-die on real MC6888x parts
  -- (host pulls it up to detect a populated coprocessor); it does not
  -- reflect busy/idle status, so drive it constant low.
  sense_n  <= '0';
  status_valid <= status_valid_reg;
end architecture rtl;
