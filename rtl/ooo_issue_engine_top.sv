// =============================================================================
// ooo_issue_engine_top.sv
// Single-issue Tomasulo backend with a reorder buffer (in-order commit).
//
//   IQ (FIFO) -> dispatch (rename: RAT + ROB lookup) -> RS -> oldest-first
//   select -> EU -> writeback broadcast (RS wakeup, ROB complete)
//   ROB head -> in-order commit -> ARF        TRAP at head -> flush all
//
// Dispatch needs a free ROB entry, and an RS slot unless it is a TRAP.
// Anything that is not an executable op or TRAP (micro_op.valid == 0, OP_NOP,
// undefined opcode) is popped from the IQ without a ROB entry or RS slot.
//
// Flush (TRAP committing): IQ, RS, EU pipeline, ROB and rename state are
// cleared in one cycle, and no new instruction is accepted that cycle.
//
// Sizes come from common_defs_pkg.sv (`OOO_RS_SIZE, `OOO_ROB_SIZE etc.).
// =============================================================================

`ifndef OOO_ISSUE_ENGINE_TOP_SV
`define OOO_ISSUE_ENGINE_TOP_SV

`include "common_defs_pkg.sv"
`include "instruction_queue.sv"
`include "register_ready_table.sv"
`include "reservation_station.sv"
`include "wakeup_select.sv"
`include "execution_unit.sv"
`include "reorder_buffer.sv"

module ooo_issue_engine_top #(
  parameter bit ENABLE_LOW_POWER = 1'b1,
  parameter int IQ_DEPTH         = 8          // power of two
)(
  input  logic                    clk,
  input  logic                    rst_n,
  // Instruction input
  input  micro_op_t               instr_in,
  input  logic                    instr_valid,
  output logic                    instr_ready,
  // Low-power control
  input  logic                    low_power_mode,
  // Writeback / commit observation
  output writeback_t              wb_out,
  output commit_t                 commit_out,
  output logic                    flush_out,
  // Activity counters
  output logic [31:0]             active_cycles,
  output logic [31:0]             idle_cycles,
  output logic [31:0]             issue_count,
  output logic [31:0]             dp_load_count,   // EU data-register bank loads
  // Debug
  output logic [`OOO_OCC_W-1:0]   rs_occupancy,
  output logic [`OOO_ROB_OCC_W-1:0] rob_occupancy,
  output logic                    issue_fired
);
  localparam int RS = `OOO_RS_SIZE;

  // ── Wires ──────────────────────────────────────────────────────────────────
  micro_op_t                 iq_deq_data;
  logic                      iq_deq_valid, iq_deq_ready;

  logic                      rrt_src1_ready, rrt_src2_ready;
  logic [`OOO_DATA_W-1:0]    rrt_src1_val,   rrt_src2_val;
  logic [`OOO_TAG_W-1:0]     rrt_src1_tag,   rrt_src2_tag;

  logic                      rs_disp_valid, rs_disp_ready;
  rs_entry_t                 rs_disp_entry;

  logic                      rob_alloc_ready;
  logic [`OOO_TAG_W-1:0]     rob_alloc_tag;
  logic                      rob1_done, rob2_done;
  logic [`OOO_DATA_W-1:0]    rob1_val,  rob2_val;
  commit_t                   commit;
  logic                      flush;
  logic                      disp_fire;
  logic [RS-1:0]             rs_entry_ready, rs_entry_is_mul;
  logic [RS*RS-1:0]          rs_age_older;
  /* verilator lint_off UNUSEDSIGNAL */   // ready/tag fields of the issued copy are not needed
  rs_entry_t                 issued_entry;
  /* verilator lint_on UNUSEDSIGNAL */

  logic [RS-1:0]             issue_sel;
  logic                      issue_valid;

  ex_req_t                   eu_req;
  logic                      alu_block, pipeline_active;
  /* verilator lint_off UNUSEDSIGNAL */   // debug/coverage tap, probed by the testbenches
  logic                      mul_in_flight;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [2:0]                dp_loads;
  writeback_t                wb;

  // ── Instruction queue ─────────────────────────────────────────────────────
  /* verilator lint_off PINCONNECTEMPTY */   // IQ occupancy not used at top
  instruction_queue #(.DEPTH(IQ_DEPTH)) u_iq (
    .clk(clk), .rst_n(rst_n), .flush(flush),
    .enq_data(instr_in), .enq_valid(instr_valid), .enq_ready(instr_ready),
    .deq_data(iq_deq_data), .deq_valid(iq_deq_valid), .deq_ready(iq_deq_ready),
    .occupancy()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // ── Dispatch decode ───────────────────────────────────────────────────────
  wire disp_is_rob  = iq_deq_data.valid && is_rob_op (iq_deq_data.opcode);
  wire disp_is_exec = iq_deq_data.valid && is_exec_op(iq_deq_data.opcode);
  wire disp_is_trap = disp_is_rob && !disp_is_exec;
  wire disp_can_go  = rob_alloc_ready && (disp_is_trap || rs_disp_ready);

  // ── Rename table + architectural register file ────────────────────────────
  register_ready_table u_rrt (
    .clk(clk), .rst_n(rst_n),
    .rd_src1_idx(iq_deq_data.src1), .rd_src1_ready(rrt_src1_ready),
    .rd_src1_val(rrt_src1_val),     .rd_src1_tag(rrt_src1_tag),
    .rd_src2_idx(iq_deq_data.src2), .rd_src2_ready(rrt_src2_ready),
    .rd_src2_val(rrt_src2_val),     .rd_src2_tag(rrt_src2_tag),
    .rob1_done(rob1_done), .rob1_val(rob1_val),
    .rob2_done(rob2_done), .rob2_val(rob2_val),
    .disp_valid(disp_fire && !disp_is_trap), .disp_dest(iq_deq_data.dest),
    .disp_tag(rob_alloc_tag),
    .commit(commit), .flush(flush)
  );

  // ── Dispatch ──────────────────────────────────────────────────────────────

  assign disp_fire     = iq_deq_valid && disp_is_rob && disp_can_go && !flush;
  assign rs_disp_valid = disp_fire && disp_is_exec;
  // NOPs / invalid ops just pop; nothing leaves the IQ during a flush
  assign iq_deq_ready  = iq_deq_valid && !flush && (!disp_is_rob || disp_can_go);

  always @(*) begin
    rs_disp_entry            = '0;
    rs_disp_entry.valid      = 1'b1;
    rs_disp_entry.opcode     = iq_deq_data.opcode;
    rs_disp_entry.dest_reg   = iq_deq_data.dest;
    rs_disp_entry.tag        = rob_alloc_tag;
    rs_disp_entry.imm        = iq_deq_data.imm;
    rs_disp_entry.src1_ready = rrt_src1_ready;
    rs_disp_entry.src1_val   = rrt_src1_val;
    rs_disp_entry.src1_tag   = rrt_src1_tag;
    rs_disp_entry.src2_ready = rrt_src2_ready;
    rs_disp_entry.src2_val   = rrt_src2_val;
    rs_disp_entry.src2_tag   = rrt_src2_tag;
    if (iq_deq_data.opcode == OP_ADDI)        // ADDI uses imm, not src2
      rs_disp_entry.src2_ready = 1'b1;
  end

  // ── Reorder buffer ────────────────────────────────────────────────────────
  reorder_buffer u_rob (
    .clk(clk), .rst_n(rst_n),
    .alloc_valid(disp_fire), .alloc_dest(iq_deq_data.dest),
    .alloc_trap(disp_is_trap),
    .alloc_ready(rob_alloc_ready), .alloc_tag(rob_alloc_tag),
    .wb(wb),
    .rd1_tag(rrt_src1_tag), .rd1_done(rob1_done), .rd1_val(rob1_val),
    .rd2_tag(rrt_src2_tag), .rd2_done(rob2_done), .rd2_val(rob2_val),
    .commit(commit), .flush(flush),
    .occupancy(rob_occupancy)
  );
  assign commit_out = commit;
  assign flush_out  = flush;

  // ── Reservation station ───────────────────────────────────────────────────
  reservation_station u_rs (
    .clk(clk), .rst_n(rst_n), .flush(flush),
    .disp_valid(rs_disp_valid), .disp_entry(rs_disp_entry),
    .disp_ready(rs_disp_ready),
    .wb(wb),
    .issue_sel(issue_sel), .issue_entry(issued_entry),
    .entry_ready(rs_entry_ready), .entry_is_mul(rs_entry_is_mul),
    .age_older(rs_age_older),
    .occupancy(rs_occupancy)
  );

  // ── Select ────────────────────────────────────────────────────────────────
  wakeup_select u_ws (
    .entry_ready(rs_entry_ready), .entry_is_mul(rs_entry_is_mul),
    .age_older(rs_age_older), .alu_block(alu_block),
    .issue_sel(issue_sel), .issue_valid(issue_valid)
  );
  assign issue_fired = issue_valid;

  always @(*) begin
    eu_req.valid    = issue_valid;
    eu_req.opcode   = issued_entry.opcode;
    eu_req.op1      = issued_entry.src1_val;
    eu_req.op2      = issued_entry.src2_val;
    eu_req.imm      = issued_entry.imm;
    eu_req.tag      = issued_entry.tag;
    eu_req.dest_reg = issued_entry.dest_reg;
  end

  // ── Execution unit ────────────────────────────────────────────────────────
  execution_unit #(.ENABLE_LOW_POWER(ENABLE_LOW_POWER)) u_eu (
    .clk(clk), .rst_n(rst_n), .flush(flush), .low_power_mode(low_power_mode),
    .req(eu_req), .req_valid(issue_valid),
    .alu_block(alu_block), .wb(wb),
    .pipeline_active(pipeline_active), .mul_in_flight(mul_in_flight),
    .dp_loads(dp_loads)
  );
  assign wb_out = wb;

  // ── Activity counters ─────────────────────────────────────────────────────
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      active_cycles <= '0;
      idle_cycles   <= '0;
      issue_count   <= '0;
      dp_load_count <= '0;
    end else begin
      if (pipeline_active || issue_valid) active_cycles <= active_cycles + 1'b1;
      else                                idle_cycles   <= idle_cycles   + 1'b1;
      if (issue_valid) issue_count <= issue_count + 1'b1;
      dp_load_count <= dp_load_count + {29'b0, dp_loads};
    end
  end
endmodule

`endif // OOO_ISSUE_ENGINE_TOP_SV
