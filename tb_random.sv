// =============================================================================
// tb_random.sv
// Self-checking constrained-random test that runs on Icarus Verilog.
//
// Reference model (tag-exact, ROB-aware):
//   input accept : in program order, compute the expected result on a
//                  SPECULATIVE register file and queue it (program-order FIFO).
//                  TRAPs are queued too (no result, exception expected).
//   ROB allocate : pop the oldest expectation, bind it to the ROB tag, and
//                  remember the tag in allocation (= commit) order.
//   writeback    : tag must be bound and not yet complete; dest AND result must
//                  match. (Out of order is fine here.)
//   commit       : must be the oldest allocated tag (in-order), must have
//                  written back, and dest/value/exception must match. Updates
//                  the COMMITTED register file — the only architectural state.
//   flush        : only together with a TRAP commit. Everything still bound or
//                  queued is younger -> dropped; speculative RF := committed RF.
//   end of test  : nothing bound or queued, the DUT ARF equals the committed
//                  model, and no register is still pending.
// Phase D drives dependent MUL bursts with no gaps to force backpressure.
// Per-cycle checks: one-hot issue, no ALU issue while alu_block, no writeback
// port collision, flush <=> TRAP commit.
//
// Run from the ooo_engine folder:
//   iverilog -g2012 -I rtl -o simr tb_random.sv && vvp simr +SEED=1 +N=3000
//   (other sizes: add -DOOO_RS_SIZE=16 -DOOO_ROB_SIZE=32 to the iverilog line)
// =============================================================================
`timescale 1ns/1ps
`include "ooo_issue_engine_top.sv"

module tb_random;
  localparam int RS  = `OOO_RS_SIZE;
  localparam int ROB = `OOO_ROB_SIZE;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;

  micro_op_t                   instr_in;
  logic                        instr_valid = 0;
  logic                        instr_ready;
  logic                        low_power_mode = 0;
  writeback_t                  wb_out;
  commit_t                     commit_out;
  logic                        flush_out;
  logic [31:0]                 active_cycles, idle_cycles, issue_count, dp_load_count;
  logic [`OOO_OCC_W-1:0]       rs_occupancy;
  logic [`OOO_ROB_OCC_W-1:0]   rob_occupancy;
  logic                        issue_fired;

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

  // ── Reference model ────────────────────────────────────────────────────────
  localparam int QD = 64;
  logic [31:0] spec_rf  [0:15];       // in program order, at input time
  logic [31:0] com_rf   [0:15];       // committed (architectural)
  // program-order FIFO: accepted, not yet in the ROB
  logic [31:0] q_exp    [0:QD-1];
  logic [3:0]  q_dest   [0:QD-1];
  logic        q_trap   [0:QD-1];
  int          q_head = 0, q_count = 0;
  // bound to a ROB tag
  logic        b_live   [0:ROB-1];
  logic        b_done   [0:ROB-1];
  logic [31:0] b_exp    [0:ROB-1];
  logic [3:0]  b_dest   [0:ROB-1];
  logic        b_trap   [0:ROB-1];
  // allocation (= commit) order of tags
  int          c_tag    [0:ROB-1];
  int          c_head = 0, c_count = 0;

  int n_in = 0, n_nop = 0, n_wb = 0, n_commit = 0, n_err = 0;
  int n_trap = 0, n_flush = 0, n_squash = 0, n_wb_ahead = 0;
  int n_b2b = 0, n_mul_overlap = 0, n_stall = 0, max_occ = 0, max_rob = 0, n_rob_full = 0;
  int op_hist [0:7];
  logic prev_issue = 0;

  function automatic logic [31:0] golden(input opcode_t op, input logic [31:0] a, b, imm);
    case (op)
      OP_ADD : golden = a + b;
      OP_SUB : golden = a - b;
      OP_AND : golden = a & b;
      OP_OR  : golden = a | b;
      OP_XOR : golden = a ^ b;
      OP_ADDI: golden = a + imm;
      OP_MUL : golden = a * b;
      default: golden = 32'b0;
    endcase
  endfunction

  task automatic err(input string msg);
    if (n_err < 10) $display("[TB] ERROR @%0t: %s", $time, msg);
    n_err++;
  endtask

  // One process, fixed order per edge: writeback, commit (+flush), input,
  // allocate. Commit before allocate because the slot committing this cycle
  // may be re-allocated (same tag) in the same cycle.
  always @(posedge clk) begin
    if (rst_n) begin
      logic [31:0] e;
      int t, slot, k, younger_done;
      // 1. Writeback (completion, any order)
      if (wb_out.valid) begin
        t = wb_out.tag;
        n_wb++;
        if (!b_live[t] || b_done[t] || b_trap[t])
          err($sformatf("writeback for tag %0d that is not in flight (double/phantom)", t));
        else begin
          if (wb_out.dest_reg !== b_dest[t])
            err($sformatf("tag %0d wrote r%0d, expected r%0d", t, wb_out.dest_reg, b_dest[t]));
          if (wb_out.result !== b_exp[t])
            err($sformatf("tag %0d r%0d = 0x%08h, expected 0x%08h",
                          t, wb_out.dest_reg, wb_out.result, b_exp[t]));
          b_done[t] = 1'b1;
        end
      end
      // 2. Commit (in order) and flush
      if (flush_out && !(commit_out.valid && commit_out.exception))
        err("flush without a TRAP commit");
      if (commit_out.valid) begin
        n_commit++;
        if (c_count == 0) err("commit with nothing allocated");
        else begin
          t = c_tag[c_head];
          if (commit_out.tag !== t[`OOO_TAG_W-1:0])
            err($sformatf("commit tag %0d out of order, expected %0d", commit_out.tag, t));
          else if (!b_trap[t] && !b_done[t])
            err($sformatf("tag %0d committed before it wrote back", t));
          else if (commit_out.exception !== b_trap[t])
            err($sformatf("tag %0d exception=%b, expected %b", t, commit_out.exception, b_trap[t]));
          else if (!b_trap[t] && (commit_out.dest_reg !== b_dest[t] || commit_out.value !== b_exp[t]))
            err($sformatf("tag %0d committed r%0d=0x%08h, expected r%0d=0x%08h",
                          t, commit_out.dest_reg, commit_out.value, b_dest[t], b_exp[t]));
          // stat: a younger instruction finished before this one retired
          younger_done = 0;
          for (k = 1; k < c_count; k++)
            if (b_done[c_tag[(c_head + k) % ROB]]) younger_done = 1;
          if (younger_done) n_wb_ahead++;
          if (!b_trap[t] && b_dest[t] != 0) com_rf[b_dest[t]] = b_exp[t];
          b_live[t] = 1'b0;
          c_head = (c_head + 1) % ROB;
          c_count--;
          if (b_trap[t]) begin
            if (!flush_out) err($sformatf("TRAP tag %0d committed without a flush", t));
            // Precise exception: drop everything younger
            n_flush++;
            n_squash += c_count + q_count;
            for (k = 0; k < ROB; k++) b_live[k] = 1'b0;
            c_count = 0; c_head = 0;
            q_count = 0; q_head = 0;
            for (k = 0; k < 16; k++) spec_rf[k] = com_rf[k];
          end
        end
      end
      // 3. Input accepted (program order)
      if (instr_valid && instr_ready) begin
        if (instr_in.valid && is_rob_op(instr_in.opcode)) begin
          slot = (q_head + q_count) % QD;
          if (instr_in.opcode == OP_TRAP) begin
            q_exp[slot] = 0; q_dest[slot] = 0; q_trap[slot] = 1'b1;
            n_trap++;
          end else begin
            e = golden(instr_in.opcode, spec_rf[instr_in.src1], spec_rf[instr_in.src2], instr_in.imm);
            if (instr_in.dest != 0) spec_rf[instr_in.dest] = e;
            q_exp[slot] = e; q_dest[slot] = instr_in.dest; q_trap[slot] = 1'b0;
          end
          q_count++;
          op_hist[instr_in.opcode]++;
          n_in++;
        end else n_nop++;
      end
      // 4. ROB allocation: bind the oldest expectation to the ROB tag
      if (dut.disp_fire) begin
        t = dut.rob_alloc_tag;
        if (q_count == 0) err("ROB allocate with no pending instruction");
        else begin
          if (b_live[t]) err($sformatf("tag %0d re-allocated while still in flight", t));
          b_live[t] = 1'b1;
          b_done[t] = 1'b0;
          b_exp[t]  = q_exp[q_head];
          b_dest[t] = q_dest[q_head];
          b_trap[t] = q_trap[q_head];
          q_head    = (q_head + 1) % QD;
          q_count--;
          c_tag[(c_head + c_count) % ROB] = t;
          c_count++;
        end
      end
      // 5. Structural checks + stats
      if (commit_out.valid && !commit_out.exception && commit_out.dest_reg != 0 &&
          !dut.u_rrt.pend[commit_out.dest_reg])
        err($sformatf("commit to r%0d which is not pending", commit_out.dest_reg));
      if (dut.issue_sel & (dut.issue_sel - 1'b1)) err("issue_sel not one-hot");
      if (issue_fired && dut.alu_block && dut.eu_req.opcode != OP_MUL)
        err("ALU op issued while writeback port reserved by MUL");
      if (dut.u_eu.a_valid && dut.u_eu.w_valid) err("ALU/MUL writeback collision");
      if (issue_fired && prev_issue) n_b2b++;
      if (issue_fired && dut.mul_in_flight) n_mul_overlap++;
      prev_issue = issue_fired;
      if (instr_valid && !instr_ready) n_stall++;
      if (rs_occupancy  > max_occ) max_occ = rs_occupancy;
      if (rob_occupancy > max_rob) max_rob = rob_occupancy;
      if (rob_occupancy == ROB && dut.iq_deq_valid && !dut.disp_fire && !flush_out) n_rob_full++;
    end
  end

  // ── Stimulus ───────────────────────────────────────────────────────────────
  int N = 3000, seed = 1, seed_arg = 1;
  logic [3:0] recent [0:3];

  function automatic opcode_t pick_op();
    int r;
    r = $urandom_range(0, 99);
    if      (r < 20) pick_op = OP_ADD;
    else if (r < 33) pick_op = OP_SUB;
    else if (r < 43) pick_op = OP_AND;
    else if (r < 53) pick_op = OP_OR;
    else if (r < 63) pick_op = OP_XOR;
    else if (r < 80) pick_op = OP_ADDI;
    else             pick_op = OP_MUL;
  endfunction

  // trap_pm: TRAP probability in per-mille
  task automatic send(input int dep_pct, input int nop_pct, input int trap_pm = 0,
                      input int mul_pct = -1, input bit burst = 0);
    micro_op_t m;
    m.valid  = 1'b1;
    m.opcode = pick_op();
    if (mul_pct >= 0) m.opcode = ($urandom_range(0, 99) < mul_pct) ? OP_MUL : OP_ADD;
    m.src1   = $urandom_range(0, 15);
    m.src2   = $urandom_range(0, 15);
    m.dest   = ($urandom_range(0, 99) < 5) ? 4'd0 : 4'($urandom_range(1, 15));
    m.imm    = ($urandom_range(0, 99) < 20) ? $urandom : $urandom_range(0, 255);
    if ($urandom_range(0, 99) < dep_pct) m.src1 = recent[$urandom_range(0, 3)];
    if ($urandom_range(0, 99) < dep_pct) m.src2 = recent[$urandom_range(0, 3)];
    if ($urandom_range(0, 99) < nop_pct) begin
      if ($urandom_range(0, 1)) m.opcode = OP_NOP; else m.valid = 1'b0;
    end
    if ($urandom_range(0, 999) < trap_pm) begin
      m.valid  = 1'b1;
      m.opcode = OP_TRAP;
    end
    recent[3] = recent[2]; recent[2] = recent[1]; recent[1] = recent[0]; recent[0] = m.dest;

    instr_in    <= m;
    instr_valid <= 1'b1;
    do @(posedge clk); while (!instr_ready);       // transfer happens on this edge
    instr_valid <= 1'b0;
    if (!burst && $urandom_range(0, 99) >= 75) repeat ($urandom_range(1, 4)) @(posedge clk);
  endtask

  // Directed micro-op, back to back (no gap)
  task automatic send_op(input opcode_t op, input int s1, s2, d, imm);
    micro_op_t m;
    m.valid = 1'b1; m.opcode = op;
    m.src1 = s1[3:0]; m.src2 = s2[3:0]; m.dest = d[3:0]; m.imm = imm;
    instr_in    <= m;
    instr_valid <= 1'b1;
    do @(posedge clk); while (!instr_ready);
    instr_valid <= 1'b0;
  endtask

  int c0, l0, c_off, l_off, c_on, l_on;

  initial begin
    int i, r, pending;
    if ($value$plusargs("N=%d", N)) ;
    if ($value$plusargs("SEED=%d", seed)) ;
    seed_arg = seed;
    void'($urandom(seed));
    for (i = 0; i < 16;  i++) begin spec_rf[i] = 0; com_rf[i] = 0; end
    for (i = 0; i < ROB; i++) begin b_live[i] = 0; b_done[i] = 0; b_trap[i] = 0; end
    for (i = 0; i < 8;   i++) op_hist[i] = 0;
    for (i = 0; i < 4;   i++) recent[i] = i[3:0] + 1;
    if ($test$plusargs("WAVES")) begin
      $dumpfile("waves_random.vcd");
      $dumpvars(0, tb_random);
    end

    instr_in = '0;
    repeat (4) @(posedge clk);
    rst_n = 1;
    @(posedge clk);

    // Phase A: low-power OFF, moderate dependencies, no traps
    c0 = $time / 10; l0 = dp_load_count;
    for (i = 0; i < N/4; i++) send(35, 0);
    repeat (30) @(posedge clk);
    c_off = $time / 10 - c0; l_off = dp_load_count - l0;

    // Phase B: low-power ON, same traffic profile
    low_power_mode <= 1;
    c0 = $time / 10; l0 = dp_load_count;
    for (i = 0; i < N/4; i++) send(35, 0);
    repeat (30) @(posedge clk);
    c_on = $time / 10 - c0; l_on = dp_load_count - l0;

    // Phase C: heavy dependencies, NOPs, low-power toggling, ~1% traps
    for (i = 0; i < N/4; i++) begin
      if (i % 29 == 0) low_power_mode <= ~low_power_mode;
      send(80, 4, 10);
    end
    low_power_mode <= 0;

    // Phase D: back-to-back dependent MUL bursts -> RS fills, IQ fills, input
    // stalls; occasional TRAP lands while long MUL chains are in flight
    for (i = 0; i < 200; i++) send(100, 0, 15, 75, 1);

    // Phase E: trap-heavy mixed traffic (~5%): flushes with lots in flight
    for (i = 0; i < N/4; i++) send(50, 2, 50, -1, $urandom_range(0, 1));

    // Phase F: fill the ROB. A dependent MUL chain holds the head for ~24
    // cycles while independent ADDIs behind it execute and wait to commit;
    // the ROB (not the RS) becomes the stall. Every 3rd round ends in a TRAP
    // with the ROB full of completed-but-uncommitted work.
    for (i = 0; i < 40; i++) begin
      send_op(OP_ADDI, 0, 0, 1, $urandom_range(1, 9));
      for (r = 0; r < 8; r++) send_op(OP_MUL, 1, 1, 1, 0);
      for (r = 0; r < ROB + 2; r++) send_op(OP_ADDI, 0, 0, 2 + (r % 13), r);
      if (i % 3 == 2) send_op(OP_TRAP, 0, 0, 0, 0);
    end
    repeat (200) @(posedge clk);

    // End-of-test checks
    pending = q_count;
    for (i = 0; i < ROB; i++) pending += b_live[i];
    if (pending != 0) err($sformatf("%0d instructions never committed", pending));
    for (r = 0; r < 16; r++)
      if (dut.u_rrt.rfile[r] !== com_rf[r] || dut.u_rrt.pend[r] !== 1'b0)
        err($sformatf("final r%0d DUT=0x%08h ref=0x%08h pending=%b",
                      r, dut.u_rrt.rfile[r], com_rf[r], dut.u_rrt.pend[r]));

    $display("=================================================");
    $display(" RS=%0d ROB=%0d seed=%0d  instrs=%0d nops=%0d writebacks=%0d commits=%0d issued=%0d",
             RS, ROB, seed_arg, n_in, n_nop, n_wb, n_commit, issue_count);
    $display(" opcodes  ADD=%0d SUB=%0d AND=%0d OR=%0d XOR=%0d ADDI=%0d MUL=%0d TRAP=%0d",
             op_hist[0], op_hist[1], op_hist[2], op_hist[3], op_hist[4], op_hist[5],
             op_hist[6], op_hist[7]);
    $display(" back-to-back issues=%0d  issues during MUL=%0d  input stalls=%0d",
             n_b2b, n_mul_overlap, n_stall);
    $display(" max RS occ=%0d  max ROB occ=%0d  dispatch stalls on full ROB=%0d",
             max_occ, max_rob, n_rob_full);
    $display(" precise exceptions: flushes=%0d  squashed=%0d  commits with a younger instr already done=%0d",
             n_flush, n_squash, n_wb_ahead);
    $display(" EU bank loads/cycle: LP off=%0.2f  LP on=%0.2f",
             real'(l_off) / c_off, real'(l_on) / c_on);
    if (n_err == 0) $display(" RESULT: PASS (0 errors)");
    else            $display(" RESULT: FAIL (%0d errors)", n_err);
    $display("=================================================");
    $finish;
  end

  // Watchdog: work pending but no writeback/commit for 1000 cycles = deadlock
  int quiet = 0;
  always @(posedge clk) begin
    int busy, k;
    busy = q_count;
    for (k = 0; k < ROB; k++) busy += b_live[k];
    quiet = (wb_out.valid || commit_out.valid || busy == 0) ? 0 : quiet + 1;
    if (quiet == 1000) begin
      $display("[TB] DEADLOCK @%0t: %0d instructions pending, no progress for 1000 cycles", $time, busy);
      $display(" RESULT: FAIL (deadlock, %0d errors before it)", n_err);
      $finish;
    end
  end

  initial begin
    #50_000_000;
    $display("[TB] TIMEOUT");
    $display(" RESULT: FAIL (timeout, %0d errors)", n_err);
    $finish;
  end
endmodule
