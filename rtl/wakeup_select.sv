// =============================================================================
// wakeup_select.sv
// Oldest-first single-issue select (purely combinational).
//
// Candidates are ready entries, except ALU ops are masked when alu_block is
// high (a MUL would claim the single writeback port in the same cycle).
// An entry is selected iff it is a candidate and no OLDER candidate exists.
// Since the age matrix is a total order over allocated slots, the result is
// one-hot (or zero).
// =============================================================================

`ifndef WAKEUP_SELECT_SV
`define WAKEUP_SELECT_SV

`include "common_defs_pkg.sv"

module wakeup_select (
  input  logic [`OOO_RS_SIZE-1:0]               entry_ready,
  input  logic [`OOO_RS_SIZE-1:0]               entry_is_mul,
  input  logic [`OOO_RS_SIZE*`OOO_RS_SIZE-1:0]  age_older,   // [j*RS+i]: j older than i
  input  logic                                  alu_block,
  output logic [`OOO_RS_SIZE-1:0]               issue_sel,
  output logic                                  issue_valid
);
  localparam int RS = `OOO_RS_SIZE;
  integer i, j;

  reg [RS-1:0] cand;
  reg          older_cand;

  always @(*) begin
    cand = entry_ready & (entry_is_mul | {RS{~alu_block}});
    for (i = 0; i < RS; i = i+1) begin
      older_cand = 1'b0;
      for (j = 0; j < RS; j = j+1)
        if (j != i && cand[j] && age_older[j*RS+i]) older_cand = 1'b1;
      issue_sel[i] = cand[i] & ~older_cand;
    end
    issue_valid = |issue_sel;
  end
endmodule

`endif // WAKEUP_SELECT_SV
