// =============================================================================
// reservation_station.sv
// Holds up to OOO_RS_SIZE instructions waiting to issue.
//
// Tags         : each entry carries the ROB tag of its instruction (unique
//                while in flight); operands wait on producer ROB tags.
// Slot lifetime: allocated at dispatch, freed at issue. Operands are
//                captured by then, and the ROB tracks the rest of the
//                instruction's life, so the slot is not needed after issue.
// Flush        : clears every entry (all of them are younger than the TRAP).
// Same-cycle   : an operand whose producer broadcasts THIS cycle counts as
//   wakeup       ready now, and its value is bypassed straight into the issue
//                mux — a dependent instruction can issue the cycle its
//                producer writes back.
// Same-cycle   : the slot issuing this cycle can be re-allocated by a
//   reuse         dispatch in the same cycle (no extra stall when full).
// Age matrix   : age_row[j][i] = 1 means slot j is older than slot i. Exported
//                to wakeup_select for oldest-first issue.
//
// Iverilog compatible — flattened storage (no packed-struct arrays).
// =============================================================================

`ifndef RESERVATION_STATION_SV
`define RESERVATION_STATION_SV

`include "common_defs_pkg.sv"

module reservation_station (
  input  logic                         clk,
  input  logic                         rst_n,
  input  logic                         flush,
  // Dispatch
  input  logic                         disp_valid,
  /* verilator lint_off UNUSEDSIGNAL */   // valid field: disp_valid is the strobe
  input  rs_entry_t                    disp_entry,
  /* verilator lint_on UNUSEDSIGNAL */
  output logic                         disp_ready,
  // Writeback broadcast
  /* verilator lint_off UNUSEDSIGNAL */   // dest_reg is only used by the RRT
  input  writeback_t                   wb,
  /* verilator lint_on UNUSEDSIGNAL */
  // Issue
  input  logic [`OOO_RS_SIZE-1:0]      issue_sel,
  output rs_entry_t                    issue_entry,
  // To wakeup/select
  output logic [`OOO_RS_SIZE-1:0]      entry_ready,
  output logic [`OOO_RS_SIZE-1:0]      entry_is_mul,
  output logic [`OOO_RS_SIZE*`OOO_RS_SIZE-1:0] age_older,  // [j*RS+i]: j older than i
  // Status
  output logic [`OOO_OCC_W-1:0]        occupancy
);
  localparam int RS = `OOO_RS_SIZE;
  localparam int TW = `OOO_TAG_W;
  localparam int IW = `OOO_RS_IDX_W;
  localparam int DW = `OOO_DATA_W;
  integer i, j;

  // ── Storage ────────────────────────────────────────────────────────────────
  reg            e_valid      [0:RS-1];   // slot holds an instruction waiting to issue
  reg [TW-1:0]   e_tag        [0:RS-1];   // its ROB tag
  reg [3:0]      e_opcode     [0:RS-1];
  reg            e_src1_ready [0:RS-1];
  reg [DW-1:0]   e_src1_val   [0:RS-1];
  reg [TW-1:0]   e_src1_tag   [0:RS-1];
  reg            e_src2_ready [0:RS-1];
  reg [DW-1:0]   e_src2_val   [0:RS-1];
  reg [TW-1:0]   e_src2_tag   [0:RS-1];
  reg [3:0]      e_dest_reg   [0:RS-1];
  reg [DW-1:0]   e_imm        [0:RS-1];
  reg [RS-1:0]   age_row      [0:RS-1];

  // ── Same-cycle wakeup + operand bypass ─────────────────────────────────────
  reg            s1_rdy [0:RS-1];
  reg            s2_rdy [0:RS-1];
  reg [DW-1:0]   s1_val [0:RS-1];
  reg [DW-1:0]   s2_val [0:RS-1];
  reg [RS-1:0]   free_mask;

  always @(*) begin
    occupancy = '0;
    for (i = 0; i < RS; i = i+1) begin
      s1_rdy[i] = e_src1_ready[i] | (wb.valid && e_src1_tag[i] == wb.tag);
      s2_rdy[i] = e_src2_ready[i] | (wb.valid && e_src2_tag[i] == wb.tag);
      s1_val[i] = e_src1_ready[i] ? e_src1_val[i] : wb.result;
      s2_val[i] = e_src2_ready[i] ? e_src2_val[i] : wb.result;

      entry_ready[i]  = e_valid[i] & s1_rdy[i] & s2_rdy[i];
      entry_is_mul[i] = (e_opcode[i] == OP_MUL);
      // free now, or freed by this cycle's issue
      free_mask[i]    = ~e_valid[i] | issue_sel[i];
      if (e_valid[i]) occupancy = occupancy + 1'b1;
      for (j = 0; j < RS; j = j+1)
        age_older[j*RS+i] = age_row[j][i];
    end
  end

  // ── Allocation: lowest free slot ──────────────────────────────────────────
  reg [IW-1:0] free_idx;
  reg          any_free;
  always @(*) begin
    free_idx = '0;
    any_free = 1'b0;
    for (i = RS-1; i >= 0; i = i-1)
      if (free_mask[i]) begin
        free_idx = i[IW-1:0];
        any_free = 1'b1;
      end
  end
  assign disp_ready = any_free;

  // ── Issue mux (operands include the same-cycle bypass) ─────────────────────
  always @(*) begin
    issue_entry = '0;
    for (i = 0; i < RS; i = i+1)
      if (issue_sel[i]) begin
        issue_entry.valid      = 1'b1;
        issue_entry.opcode     = opcode_t'(e_opcode[i]);
        issue_entry.src1_ready = 1'b1;
        issue_entry.src1_val   = s1_val[i];
        issue_entry.src2_ready = 1'b1;
        issue_entry.src2_val   = s2_val[i];
        issue_entry.dest_reg   = e_dest_reg[i];
        issue_entry.tag        = e_tag[i];
        issue_entry.imm        = e_imm[i];
      end
  end

  // ── State update ───────────────────────────────────────────────────────────
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (i = 0; i < RS; i = i+1) begin
        e_valid[i]      <= 1'b0;
        e_src1_ready[i] <= 1'b0;
        e_src2_ready[i] <= 1'b0;
        age_row[i]      <= '0;
      end
    end else if (flush) begin
      for (i = 0; i < RS; i = i+1) e_valid[i] <= 1'b0;
    end else begin
      if (wb.valid) begin
        // 1. Waiting entries capture the broadcast operand
        for (i = 0; i < RS; i = i+1)
          if (e_valid[i]) begin
            if (!e_src1_ready[i] && e_src1_tag[i] == wb.tag) begin
              e_src1_ready[i] <= 1'b1;
              e_src1_val[i]   <= wb.result;
            end
            if (!e_src2_ready[i] && e_src2_tag[i] == wb.tag) begin
              e_src2_ready[i] <= 1'b1;
              e_src2_val[i]   <= wb.result;
            end
          end
      end

      // 2. Issue frees the slot
      for (i = 0; i < RS; i = i+1)
        if (issue_sel[i]) e_valid[i] <= 1'b0;

      // 3. Dispatch (after issue, so a same-cycle reuse of the slot wins)
      if (disp_valid && any_free) begin
        e_valid     [free_idx] <= 1'b1;
        e_tag       [free_idx] <= disp_entry.tag;
        e_opcode    [free_idx] <= disp_entry.opcode;
        e_src1_ready[free_idx] <= disp_entry.src1_ready;
        e_src1_val  [free_idx] <= disp_entry.src1_val;
        e_src1_tag  [free_idx] <= disp_entry.src1_tag;
        e_src2_ready[free_idx] <= disp_entry.src2_ready;
        e_src2_val  [free_idx] <= disp_entry.src2_val;
        e_src2_tag  [free_idx] <= disp_entry.src2_tag;
        e_dest_reg  [free_idx] <= disp_entry.dest_reg;
        e_imm       [free_idx] <= disp_entry.imm;
        // New entry is the youngest: older than nobody, everyone older than it
        age_row[free_idx] <= '0;
        for (j = 0; j < RS; j = j+1)
          if (j[IW-1:0] != free_idx) age_row[j][free_idx] <= 1'b1;
      end
    end
  end
endmodule

`endif // RESERVATION_STATION_SV
