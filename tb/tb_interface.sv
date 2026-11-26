// =============================================================================
// tb_interface.sv
// Interface connecting the class-based testbench to the DUT.
// Types come from common_defs_pkg.sv, compiled into the same compilation unit
// (see tb_top.sv) — no package import needed.
// =============================================================================

`ifndef TB_INTERFACE_SV
`define TB_INTERFACE_SV

`include "common_defs_pkg.sv"

interface ooo_if (input logic clk, input logic rst_n);

  // Instruction input port (driven by the driver)
  micro_op_t                instr_in;
  logic                     instr_valid;
  logic                     instr_ready;

  // Low-power control
  logic                     low_power_mode;

  // Observation ports (driven by the DUT)
  writeback_t               wb_out;
  commit_t                  commit_out;
  logic                     flush_out;
  logic [`OOO_OCC_W-1:0]    rs_occupancy;
  logic [`OOO_ROB_OCC_W-1:0] rob_occupancy;
  logic                     issue_fired;

  // Activity counters
  logic [31:0]              active_cycles;
  logic [31:0]              idle_cycles;
  logic [31:0]              issue_count;
  logic [31:0]              dp_load_count;

  // White-box probes (assigned in tb_top from the DUT hierarchy)
  logic                     rob_alloc_fire;   // dispatch: ROB entry allocated this cycle
  logic [`OOO_TAG_W-1:0]    rob_alloc_tag;    // ROB tag allocated by that dispatch
  logic                     rs_disp_fire;     // dispatch into the RS this cycle (not TRAP)
  opcode_t                  rs_disp_opcode;
  logic [1:0]               rs_disp_pending;  // operands still waiting on a tag
  opcode_t                  issue_opcode;     // opcode issued this cycle
  logic                     mul_in_flight;    // a MUL is in M1 or M2
  logic                     rs_full;          // RS has no free slot
  logic                     rob_full;         // ROB has no free entry

endinterface

`endif // TB_INTERFACE_SV
