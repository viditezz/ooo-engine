// =============================================================================
// tb_simple.v
// Directed test with waveform dump (iverilog / GTKWave, or SimVision).
//
// Part 1 — out-of-order execution, in-order commit
//   r1 = r0 + 5        ADDI
//   r2 = r0 + 7        ADDI
//   r3 = r1 * r2       MUL   (3 cycles)       = 35
//   r4 = r3 * r2       MUL   waits on r3      = 245
//   r5 = r2 - r1       SUB   independent      = 2   -> WRITES BACK before r4,
//   r6 = r0 + 42       ADDI  independent      = 42     but COMMITS after it
//
// Part 2 — precise exception
//   r7 = r4 * r2       MUL   waits on r4      = 1715
//   TRAP                                             exception at commit
//   r8 = r0 + 99       ADDI  younger than TRAP: executes and writes back
//                            before r7 commits, then gets squashed -> r8 stays 0
//   (wait for the flush)
//   r10 = r6 + 1       ADDI  after the flush: engine restarts from the
//                            committed state                         = 43
//
// Checks: every writeback value, commit order, the flush, and the final
// architectural register file.
//
// Inputs are driven with non-blocking assignments right after a clock edge,
// and the handshake completes on the first edge where instr_ready is high, so
// instructions can enter back-to-back with no idle bubble.
//
// Run from the ooo_engine folder:
//   iverilog -g2012 -I rtl -o simv tb_simple.v && vvp simv && gtkwave waves.vcd
// =============================================================================
`timescale 1ns/1ps
`include "ooo_issue_engine_top.sv"

module tb_simple;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;  // 100 MHz

  micro_op_t                   instr_in;
  logic                        instr_valid    = 0;
  logic                        instr_ready;
  logic                        low_power_mode = 0;
  writeback_t                  wb_out;
  commit_t                     commit_out;
  logic                        flush_out;
  logic [31:0]                 active_cycles, idle_cycles, issue_count, dp_load_count;
  logic [`OOO_OCC_W-1:0]       rs_occupancy;
  logic [`OOO_ROB_OCC_W-1:0]   rob_occupancy;
  logic                        issue_fired;

  // Flat probes so the waveform viewer shows them as plain signals
  wire        wb_valid      = wb_out.valid;
  wire [3:0]  wb_dest       = wb_out.dest_reg;
  wire [31:0] wb_result     = wb_out.result;
  wire        commit_valid  = commit_out.valid;
  wire [3:0]  commit_dest   = commit_out.dest_reg;
  wire [31:0] commit_value  = commit_out.value;
  wire        commit_exc    = commit_out.exception;
  wire        alu_wb        = dut.u_eu.a_valid;
  wire        mul_m1        = dut.u_eu.m1_valid;
  wire        mul_m2        = dut.u_eu.m2_valid;
  wire        mul_wb        = dut.u_eu.w_valid;
  wire        alu_block     = dut.alu_block;
  wire [3:0]  issue_opcode  = dut.eu_req.opcode;

  ooo_issue_engine_top #(.ENABLE_LOW_POWER(1), .IQ_DEPTH(8)) dut (
    .clk(clk), .rst_n(rst_n),
    .instr_in(instr_in), .instr_valid(instr_valid), .instr_ready(instr_ready),
    .low_power_mode(low_power_mode), .wb_out(wb_out),
    .commit_out(commit_out), .flush_out(flush_out),
    .active_cycles(active_cycles), .idle_cycles(idle_cycles),
    .issue_count(issue_count), .dp_load_count(dp_load_count),
    .rs_occupancy(rs_occupancy), .rob_occupancy(rob_occupancy),
    .issue_fired(issue_fired)
  );

  task automatic send_instr(input opcode_t op, input int s1, s2, d, input int imm);
    micro_op_t m;
    m.valid  = 1'b1;
    m.opcode = op;
    m.src1   = s1[3:0];
    m.src2   = s2[3:0];
    m.dest   = d[3:0];
    m.imm    = imm;
    instr_in    <= m;
    instr_valid <= 1'b1;
    do @(posedge clk); while (!instr_ready);
    instr_valid <= 1'b0;
  endtask

  // Expected writeback value per destination register (r8's is speculative)
  logic [31:0] expected [0:15];
  // Expected commit sequence: dest register, 0xF = TRAP
  int          exp_commit [0:8];
  int          n_wb = 0, n_err = 0, n_commit = 0, n_flush = 0;

  always @(posedge clk) begin
    if (rst_n && wb_out.valid) begin
      n_wb++;
      if (wb_out.result === expected[wb_out.dest_reg])
        $display("t=%0t  WB:     r%0d = %0d  (tag %0d)", $time, wb_out.dest_reg, wb_out.result, wb_out.tag);
      else begin
        $display("t=%0t  WB:     r%0d = %0d  (tag %0d)  <-- WRONG, expected %0d", $time,
                 wb_out.dest_reg, wb_out.result, wb_out.tag, expected[wb_out.dest_reg]);
        n_err++;
      end
    end
    if (rst_n && commit_out.valid) begin
      if (commit_out.exception) begin
        $display("t=%0t  COMMIT: TRAP (tag %0d) -> FLUSH", $time, commit_out.tag);
        if (exp_commit[n_commit] != 15 || !flush_out) n_err++;
      end else begin
        $display("t=%0t  COMMIT: r%0d = %0d  (tag %0d)", $time,
                 commit_out.dest_reg, commit_out.value, commit_out.tag);
        if (exp_commit[n_commit] != commit_out.dest_reg ||
            commit_out.value !== expected[commit_out.dest_reg]) begin
          $display("          <-- WRONG, expected r%0d next", exp_commit[n_commit]);
          n_err++;
        end
      end
      n_commit++;
    end
    if (rst_n && flush_out) n_flush++;
  end

  int r;
  logic [31:0] final_rf [0:15];

  initial begin
    $dumpfile("waves.vcd");
    $dumpvars(0, tb_simple);

    for (r = 0; r < 16; r++) begin expected[r] = 0; final_rf[r] = 0; end
    expected[1] = 5;    expected[2] = 7;  expected[3] = 35;
    expected[4] = 245;  expected[5] = 2;  expected[6] = 42;
    expected[7] = 1715; expected[8] = 99; expected[10] = 43;
    exp_commit[0] = 1; exp_commit[1] = 2; exp_commit[2] = 3; exp_commit[3] = 4;
    exp_commit[4] = 5; exp_commit[5] = 6; exp_commit[6] = 7; exp_commit[7] = 15;
    exp_commit[8] = 10;
    final_rf[1] = 5;    final_rf[2] = 7;  final_rf[3] = 35;  final_rf[4] = 245;
    final_rf[5] = 2;    final_rf[6] = 42; final_rf[7] = 1715; final_rf[10] = 43;
    // final_rf[8] stays 0: the speculative write to r8 was squashed

    instr_in = '0;
    repeat (4) @(posedge clk);
    rst_n <= 1'b1;
    @(posedge clk);

    // Part 1
    send_instr(OP_ADDI, 0, 0, 1, 5);
    send_instr(OP_ADDI, 0, 0, 2, 7);
    send_instr(OP_MUL,  1, 2, 3, 0);
    send_instr(OP_MUL,  3, 2, 4, 0);
    send_instr(OP_SUB,  2, 1, 5, 0);
    send_instr(OP_ADDI, 0, 0, 6, 42);
    // Part 2
    send_instr(OP_MUL,  4, 2, 7, 0);
    send_instr(OP_TRAP, 0, 0, 0, 0);
    send_instr(OP_ADDI, 0, 0, 8, 99);
    do @(posedge clk); while (!flush_out);
    @(posedge clk);
    send_instr(OP_ADDI, 6, 0, 10, 1);

    repeat (12) @(posedge clk);

    for (r = 0; r < 16; r++)
      if (dut.u_rrt.rfile[r] !== final_rf[r]) begin
        $display("final r%0d = %0d, expected %0d", r, dut.u_rrt.rfile[r], final_rf[r]);
        n_err++;
      end
    $display("final ARF: r7=%0d r8=%0d (squashed) r10=%0d", dut.u_rrt.rfile[7],
             dut.u_rrt.rfile[8], dut.u_rrt.rfile[10]);
    $display("active=%0d idle=%0d issued=%0d", active_cycles, idle_cycles, issue_count);
    if (n_wb == 9 && n_commit == 9 && n_flush == 1 && n_err == 0)
      $display("PASS: 9/9 writebacks, 9/9 commits in order, 1 precise flush");
    else
      $display("FAIL: %0d writebacks, %0d commits, %0d flushes, %0d errors",
               n_wb, n_commit, n_flush, n_err);
    $finish;
  end
endmodule
