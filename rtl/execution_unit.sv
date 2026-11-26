// =============================================================================
// execution_unit.sv
// Two paths sharing one writeback port. Never stalls issue as a whole.
//
//   ALU (ADD/SUB/AND/OR/XOR/ADDI): result registered at the issue edge,
//        broadcast the next cycle                      -> 1-cycle latency
//   MUL: fully pipelined, a new MUL can enter every cycle
//        issue edge : capture operands               (M1)
//        cycle +1   : three half-width products      (M1 -> M2)
//        cycle +2   : sum                            (M2 -> MW)
//        cycle +3   : broadcast                       -> 3-cycle latency
//        The full-width multiplier never sits on the select/issue path.
//
// Writeback-port conflict: a MUL in M2 broadcasts next cycle, exactly when an
// ALU op issued now would. alu_block (= M2 occupied) tells select to issue
// only MULs (or nothing) that cycle.
//
// Low power (ENABLE_LOW_POWER && low_power_mode): each data-register bank
// loads only when its stage receives a valid op (operand isolation). In
// normal mode the banks load every cycle. Valid bits always update.
// dp_loads reports how many banks loaded this cycle (0..4) for the counters.
//
// Flush: every stage's valid bit clears, so no squashed instruction writes
// back after the flush (and the op issued in the flush cycle is dropped).
// =============================================================================

`ifndef EXECUTION_UNIT_SV
`define EXECUTION_UNIT_SV

`include "common_defs_pkg.sv"

module execution_unit #(
  parameter bit ENABLE_LOW_POWER = 1'b1
)(
  input  logic        clk,
  input  logic        rst_n,
  input  logic        flush,
  input  logic        low_power_mode,
  /* verilator lint_off UNUSEDSIGNAL */   // req.valid: req_valid is the strobe
  input  ex_req_t     req,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic        req_valid,
  output logic        alu_block,
  output writeback_t  wb,
  output logic        pipeline_active,
  output logic        mul_in_flight,
  output logic [2:0]  dp_loads
);
  localparam int DW = `OOO_DATA_W;
  localparam int HW = DW / 2;
  localparam int TW = `OOO_TAG_W;

  wire lp       = ENABLE_LOW_POWER && low_power_mode;
  wire alu_fire = req_valid && (req.opcode != OP_MUL);
  wire mul_fire = req_valid && (req.opcode == OP_MUL);

  // ── ALU (combinational from issued operands) ──────────────────────────────
  reg [DW-1:0] alu_result;
  always @(*) begin
    case (req.opcode)
      OP_ADD : alu_result = req.op1 + req.op2;
      OP_SUB : alu_result = req.op1 - req.op2;
      OP_AND : alu_result = req.op1 & req.op2;
      OP_OR  : alu_result = req.op1 | req.op2;
      OP_XOR : alu_result = req.op1 ^ req.op2;
      OP_ADDI: alu_result = req.op1 + req.imm;
      default: alu_result = '0;
    endcase
  end

  // ── Pipeline registers ────────────────────────────────────────────────────
  reg            a_valid;  reg [DW-1:0] a_result;  reg [TW-1:0] a_tag;  reg [3:0] a_dest;
  reg            m1_valid; reg [DW-1:0] m1_x, m1_y; reg [TW-1:0] m1_tag; reg [3:0] m1_dest;
  reg            m2_valid; reg [DW-1:0] m2_lo;      reg [HW-1:0] m2_cross;
                           reg [TW-1:0] m2_tag;     reg [3:0] m2_dest;
  reg            w_valid;  reg [DW-1:0] w_result;   reg [TW-1:0] w_tag;  reg [3:0] w_dest;

  // M1 combinational: low DW bits of x*y = xl*yl + ((xh*yl + xl*yh) << HW)
  wire [DW-1:0] pp_lo    = m1_x[HW-1:0]  * m1_y[HW-1:0];
  wire [HW-1:0] pp_hl    = m1_x[DW-1:HW] * m1_y[HW-1:0];   // only low HW bits needed
  wire [HW-1:0] pp_lh    = m1_x[HW-1:0]  * m1_y[DW-1:HW];
  // M2 combinational
  wire [DW-1:0] mul_sum  = m2_lo + {m2_cross, {HW{1'b0}}};

  // Bank enables
  wire en_a  = !lp || alu_fire;
  wire en_m1 = !lp || mul_fire;
  wire en_m2 = !lp || m1_valid;
  wire en_w  = !lp || m2_valid;
  assign dp_loads = {2'b0, en_a} + {2'b0, en_m1} + {2'b0, en_m2} + {2'b0, en_w};

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      a_valid  <= 1'b0;
      m1_valid <= 1'b0;
      m2_valid <= 1'b0;
      w_valid  <= 1'b0;
    end else if (flush) begin
      a_valid  <= 1'b0;
      m1_valid <= 1'b0;
      m2_valid <= 1'b0;
      w_valid  <= 1'b0;
    end else begin
      a_valid  <= alu_fire;
      m1_valid <= mul_fire;
      m2_valid <= m1_valid;
      w_valid  <= m2_valid;
    end
  end

  always @(posedge clk) begin
    if (en_a)  begin a_result <= alu_result; a_tag <= req.tag; a_dest <= req.dest_reg; end
    if (en_m1) begin m1_x <= req.op1; m1_y <= req.op2; m1_tag <= req.tag; m1_dest <= req.dest_reg; end
    if (en_m2) begin m2_lo <= pp_lo; m2_cross <= pp_hl + pp_lh; m2_tag <= m1_tag; m2_dest <= m1_dest; end
    if (en_w)  begin w_result <= mul_sum; w_tag <= m2_tag; w_dest <= m2_dest; end
  end

  // ── Writeback port (alu_block guarantees a_valid and w_valid never collide)
  assign wb.valid    = a_valid | w_valid;
  assign wb.result   = w_valid ? w_result : a_result;
  assign wb.tag      = w_valid ? w_tag    : a_tag;
  assign wb.dest_reg = w_valid ? w_dest   : a_dest;

  assign alu_block       = m2_valid;
  assign mul_in_flight   = m1_valid | m2_valid;
  assign pipeline_active = a_valid | m1_valid | m2_valid | w_valid;
endmodule

`endif // EXECUTION_UNIT_SV
