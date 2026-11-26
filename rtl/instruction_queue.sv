// =============================================================================
// instruction_queue.sv
// Synchronous FIFO buffering incoming micro-ops before dispatch.
// DEPTH must be a power of two (extra pointer bit distinguishes full/empty).
// Flush empties the queue: everything in it is younger than the TRAP.
// =============================================================================

`ifndef INSTRUCTION_QUEUE_SV
`define INSTRUCTION_QUEUE_SV

`include "common_defs_pkg.sv"

module instruction_queue #(
  parameter int DEPTH = 8
)(
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic                     flush,
  // Enqueue port
  input  micro_op_t                enq_data,
  input  logic                     enq_valid,
  output logic                     enq_ready,
  // Dequeue port
  output micro_op_t                deq_data,
  output logic                     deq_valid,
  input  logic                     deq_ready,
  // Status
  output logic [$clog2(DEPTH):0]   occupancy
);
  localparam int PTR_W = $clog2(DEPTH);

  micro_op_t      mem [0:DEPTH-1];
  reg [PTR_W:0]   wr_ptr, rd_ptr;

  wire [PTR_W-1:0] wr_idx = wr_ptr[PTR_W-1:0];
  wire [PTR_W-1:0] rd_idx = rd_ptr[PTR_W-1:0];
  wire full  = (wr_ptr[PTR_W] != rd_ptr[PTR_W]) && (wr_idx == rd_idx);
  wire empty = (wr_ptr == rd_ptr);

  assign enq_ready = ~full & ~flush;
  assign deq_valid = ~empty;
  assign deq_data  = mem[rd_idx];
  assign occupancy = wr_ptr - rd_ptr;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n)                       wr_ptr <= '0;
    else if (flush)                   wr_ptr <= '0;
    else if (enq_valid && enq_ready) begin
      mem[wr_idx] <= enq_data;
      wr_ptr      <= wr_ptr + 1'b1;
    end
  end

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n)                       rd_ptr <= '0;
    else if (flush)                   rd_ptr <= '0;
    else if (deq_valid && deq_ready)  rd_ptr <= rd_ptr + 1'b1;
  end
endmodule

`endif // INSTRUCTION_QUEUE_SV
