// =============================================================================
// reorder_buffer.sv
// Circular buffer of in-flight instructions in program order. Index == tag.
//
//   Allocate : at dispatch, at the tail. TRAP entries are allocated already
//              complete (done=1, exc=1): they need no execution.
//   Complete : a writeback marks its entry done and stores the result.
//   Commit   : the head retires when done, one per cycle, in program order.
//              Only commit updates architectural state (via the RAT/ARF).
//   Flush    : when the head is a TRAP, it commits as an exception and the
//              whole engine is flushed. Everything still in the ROB is younger
//              than the TRAP, so all of it is squashed; everything older has
//              already committed -> the register file is precise.
//
//   Operand lookup (dispatch): a source whose producer is still in the ROB
//   can be read from here once it is done, including a same-cycle writeback
//   bypass. This is what lets a consumer pick up a value that was broadcast
//   before it was dispatched but has not committed yet.
//
// Size must be a power of two (pointers wrap naturally).
// =============================================================================

`ifndef REORDER_BUFFER_SV
`define REORDER_BUFFER_SV

`include "common_defs_pkg.sv"

module reorder_buffer (
  input  logic                        clk,
  input  logic                        rst_n,
  // Allocate (dispatch)
  input  logic                        alloc_valid,
  input  logic [`OOO_REG_W-1:0]       alloc_dest,
  input  logic                        alloc_trap,
  output logic                        alloc_ready,
  output logic [`OOO_TAG_W-1:0]       alloc_tag,
  // Complete (writeback broadcast)
  /* verilator lint_off UNUSEDSIGNAL */   // dest_reg: the ROB already knows it
  input  writeback_t                  wb,
  /* verilator lint_on UNUSEDSIGNAL */
  // Operand lookup for dispatch (combinational)
  input  logic [`OOO_TAG_W-1:0]       rd1_tag,
  output logic                        rd1_done,
  output logic [`OOO_DATA_W-1:0]      rd1_val,
  input  logic [`OOO_TAG_W-1:0]       rd2_tag,
  output logic                        rd2_done,
  output logic [`OOO_DATA_W-1:0]      rd2_val,
  // Commit (head)
  output commit_t                     commit,
  output logic                        flush,
  // Status
  output logic [`OOO_ROB_OCC_W-1:0]   occupancy
);
  localparam int N  = `OOO_ROB_SIZE;
  localparam int TW = `OOO_TAG_W;
  localparam int DW = `OOO_DATA_W;
  integer i;

  reg            r_done [0:N-1];
  reg            r_exc  [0:N-1];
  reg [3:0]      r_dest [0:N-1];
  reg [DW-1:0]   r_val  [0:N-1];

  reg [TW-1:0]             head, tail;
  reg [`OOO_ROB_OCC_W-1:0] count;

  wire empty = (count == '0);
  wire full  = (count == N[`OOO_ROB_OCC_W-1:0]);

  // ── Commit (head) ─────────────────────────────────────────────────────────
  wire commit_fire = !empty && r_done[head];
  assign commit.valid     = commit_fire;
  assign commit.tag       = head;
  assign commit.dest_reg  = r_dest[head];
  assign commit.value     = r_val[head];
  assign commit.exception = r_exc[head];
  assign flush            = commit_fire && r_exc[head];

  // A slot freed by this cycle's commit can be re-allocated in the same cycle.
  // No allocation during a flush (the top level also blocks dispatch).
  assign alloc_ready = (!full || commit_fire) && !flush;
  assign alloc_tag   = tail;
  assign occupancy   = count;

  // ── Operand lookup with same-cycle writeback bypass ───────────────────────
  wire wb_hit1 = wb.valid && (wb.tag == rd1_tag);
  wire wb_hit2 = wb.valid && (wb.tag == rd2_tag);
  assign rd1_done = r_done[rd1_tag] || wb_hit1;
  assign rd1_val  = r_done[rd1_tag] ? r_val[rd1_tag] : wb.result;
  assign rd2_done = r_done[rd2_tag] || wb_hit2;
  assign rd2_val  = r_done[rd2_tag] ? r_val[rd2_tag] : wb.result;

  wire do_alloc = alloc_valid && alloc_ready;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      head  <= '0;
      tail  <= '0;
      count <= '0;
      for (i = 0; i < N; i = i+1) begin
        r_done[i] <= 1'b0;
        r_exc[i]  <= 1'b0;
        r_dest[i] <= '0;
        r_val[i]  <= '0;
      end
    end else if (flush) begin
      // Precise exception: squash every entry (all younger than the TRAP)
      head  <= '0;
      tail  <= '0;
      count <= '0;
      for (i = 0; i < N; i = i+1) r_done[i] <= 1'b0;
    end else begin
      // Complete
      if (wb.valid) begin
        r_done[wb.tag] <= 1'b1;
        r_val [wb.tag] <= wb.result;
      end
      // Commit
      if (commit_fire) begin
        r_done[head] <= 1'b0;
        head         <= head + 1'b1;
      end
      // Allocate (after commit, so a same-cycle reuse of the head slot wins)
      if (do_alloc) begin
        r_done[tail] <= alloc_trap;
        r_exc [tail] <= alloc_trap;
        r_dest[tail] <= alloc_trap ? 4'd0 : alloc_dest;
        r_val [tail] <= '0;
        tail         <= tail + 1'b1;
      end
      count <= count + {{(`OOO_ROB_OCC_W-1){1'b0}}, do_alloc}
                     - {{(`OOO_ROB_OCC_W-1){1'b0}}, commit_fire};
    end
  end
endmodule

`endif // REORDER_BUFFER_SV
