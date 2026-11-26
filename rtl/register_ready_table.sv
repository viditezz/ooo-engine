// =============================================================================
// register_ready_table.sv
// Rename table (RAT) + architectural register file (ARF).
//
// Per register: committed value, a "pending" bit and the ROB tag of the
// NEWEST in-flight producer.
//
//   Dispatch : the destination is marked pending with the new ROB tag
//              (r0 is hardwired to zero: never pending, never written).
//   Lookup   : not pending      -> value from the ARF, ready
//              pending, tag t   -> ask the ROB: if entry t is done (or writes
//                                  back this cycle) take its value, ready;
//                                  otherwise wait on tag t in the RS.
//   Commit   : the ARF is written ONLY here, in program order, so it always
//              holds a precise state. The pending bit clears only if the
//              committing tag is still the newest producer (WAW safe); an
//              older producer's commit leaves the newer one pending.
//   Flush    : every pending bit clears. After a flush the ROB is empty and
//              every older instruction has committed, so the ARF is the truth.
// =============================================================================

`ifndef REGISTER_READY_TABLE_SV
`define REGISTER_READY_TABLE_SV

`include "common_defs_pkg.sv"

module register_ready_table (
  input  logic                     clk,
  input  logic                     rst_n,
  // Source lookup (combinational, used at dispatch)
  input  logic [`OOO_REG_W-1:0]    rd_src1_idx,
  output logic                     rd_src1_ready,
  output logic [`OOO_DATA_W-1:0]   rd_src1_val,
  output logic [`OOO_TAG_W-1:0]    rd_src1_tag,
  input  logic [`OOO_REG_W-1:0]    rd_src2_idx,
  output logic                     rd_src2_ready,
  output logic [`OOO_DATA_W-1:0]   rd_src2_val,
  output logic [`OOO_TAG_W-1:0]    rd_src2_tag,
  // ROB lookup for pending sources (tag out = rd_srcN_tag)
  input  logic                     rob1_done,
  input  logic [`OOO_DATA_W-1:0]   rob1_val,
  input  logic                     rob2_done,
  input  logic [`OOO_DATA_W-1:0]   rob2_val,
  // Dispatch write port
  input  logic                     disp_valid,
  input  logic [`OOO_REG_W-1:0]    disp_dest,
  input  logic [`OOO_TAG_W-1:0]    disp_tag,
  // In-order commit from the ROB head
  /* verilator lint_off UNUSEDSIGNAL */   // exception: handled via flush
  input  commit_t                  commit,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                     flush
);
  localparam int NR = `OOO_REGS;
  integer i;

  reg                     pend  [0:NR-1];
  reg [`OOO_DATA_W-1:0]   rfile [0:NR-1];   // architectural (committed) state
  reg [`OOO_TAG_W-1:0]    rtag  [0:NR-1];

  always @(*) begin
    rd_src1_tag = rtag[rd_src1_idx];
    if (!pend[rd_src1_idx]) begin
      rd_src1_ready = 1'b1;
      rd_src1_val   = rfile[rd_src1_idx];
    end else begin
      rd_src1_ready = rob1_done;
      rd_src1_val   = rob1_val;
    end

    rd_src2_tag = rtag[rd_src2_idx];
    if (!pend[rd_src2_idx]) begin
      rd_src2_ready = 1'b1;
      rd_src2_val   = rfile[rd_src2_idx];
    end else begin
      rd_src2_ready = rob2_done;
      rd_src2_val   = rob2_val;
    end
  end

  wire commit_writes = commit.valid && !commit.exception && (commit.dest_reg != '0);

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (i = 0; i < NR; i = i+1) begin
        pend[i]  <= 1'b0;
        rfile[i] <= '0;
        rtag[i]  <= '0;
      end
    end else begin
      if (commit_writes) begin
        rfile[commit.dest_reg] <= commit.value;
        // The committing register is always pending here: dispatch set it,
        // and only this tag's own commit (or a flush, which would have
        // squashed this instruction) can clear it. So the tag compare alone
        // decides; the invariant is checked by a_commit_dest_pending in tb_top.
        if (rtag[commit.dest_reg] == commit.tag)
          pend[commit.dest_reg] <= 1'b0;
      end
      if (flush) begin
        for (i = 0; i < NR; i = i+1) pend[i] <= 1'b0;
      end else if (disp_valid && disp_dest != '0) begin
        // Dispatch marks the destination pending (wins over a same-cycle commit)
        pend[disp_dest] <= 1'b1;
        rtag[disp_dest] <= disp_tag;
      end
    end
  end
endmodule

`endif // REGISTER_READY_TABLE_SV
