// =============================================================================
// tb_top.sv
// Top-level class-based testbench (Questa / VCS).
//
// Everything is compiled as ONE compilation unit: this file `includes the DUT
// and every TB class, and each file has an include guard. That is why no file
// imports a package — the shared types from common_defs_pkg.sv are visible to
// all of them directly.
//
// Phases:
//   1. Directed sanity (RAW chain, MUL latency, overtake, WAW, NOP, r0,
//      precise exception)
//   2. Constrained-random, normal mode
//   3. Dependency stress (every instruction depends on the previous one)
//   4. Gap-free dependent MUL bursts (backpressure: RS full, IQ full)
//   5. Constrained-random with low-power mode toggling
//   6. MUL bursts again with low-power on (RS high/full while in LP mode)
//   7. Constrained-random with ~5% TRAPs (precise flushes with work in flight)
//   8. ROB fill, low-power off then on (ROB full, deep flushes)
// =============================================================================

`timescale 1ns/1ps

`include "ooo_issue_engine_top.sv"
`include "tb_interface.sv"
`include "tb_transaction.sv"
`include "tb_generator.sv"
`include "tb_driver.sv"
`include "tb_monitor.sv"
`include "tb_scoreboard.sv"
`include "tb_coverage.sv"

module tb_top;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;   // 100 MHz

  ooo_if dut_if (.clk(clk), .rst_n(rst_n));

  ooo_issue_engine_top #(.ENABLE_LOW_POWER(1), .IQ_DEPTH(8)) u_dut (
    .clk           (clk),
    .rst_n         (rst_n),
    .instr_in      (dut_if.instr_in),
    .instr_valid   (dut_if.instr_valid),
    .instr_ready   (dut_if.instr_ready),
    .low_power_mode(dut_if.low_power_mode),
    .wb_out        (dut_if.wb_out),
    .commit_out    (dut_if.commit_out),
    .flush_out     (dut_if.flush_out),
    .active_cycles (dut_if.active_cycles),
    .idle_cycles   (dut_if.idle_cycles),
    .issue_count   (dut_if.issue_count),
    .dp_load_count (dut_if.dp_load_count),
    .rs_occupancy  (dut_if.rs_occupancy),
    .rob_occupancy (dut_if.rob_occupancy),
    .issue_fired   (dut_if.issue_fired)
  );

  // White-box probes
  assign dut_if.rob_alloc_fire  = u_dut.disp_fire;
  assign dut_if.rob_alloc_tag   = u_dut.rob_alloc_tag;
  assign dut_if.rs_disp_fire    = u_dut.rs_disp_valid;
  assign dut_if.rs_disp_opcode  = u_dut.rs_disp_entry.opcode;
  assign dut_if.rs_disp_pending = {1'b0, ~u_dut.rs_disp_entry.src1_ready}
                                + {1'b0, ~u_dut.rs_disp_entry.src2_ready};
  assign dut_if.issue_opcode    = u_dut.eu_req.opcode;
  assign dut_if.mul_in_flight   = u_dut.mul_in_flight;
  assign dut_if.rs_full         = (u_dut.rs_occupancy  == `OOO_RS_SIZE);
  assign dut_if.rob_full        = (u_dut.rob_occupancy == `OOO_ROB_SIZE);

  // ── Assertions (simulation only, so the RTL stays iverilog-clean) ─────────
  a_single_issue: assert property (@(posedge clk) disable iff (!rst_n)
                    $onehot0(u_dut.issue_sel))
                  else $error("[SVA] more than one instruction issued in a cycle");

  a_issue_is_ready: assert property (@(posedge clk) disable iff (!rst_n)
                    u_dut.issue_fired |-> |(u_dut.issue_sel & u_dut.rs_entry_ready))
                  else $error("[SVA] issued an entry that was not ready");

  a_wb_port_reserved: assert property (@(posedge clk) disable iff (!rst_n)
                    (u_dut.issue_fired && u_dut.alu_block) |-> u_dut.eu_req.opcode == OP_MUL)
                  else $error("[SVA] ALU op issued while MUL owns next writeback slot");

  a_no_wb_collision: assert property (@(posedge clk) disable iff (!rst_n)
                    !(u_dut.u_eu.a_valid && u_dut.u_eu.w_valid))
                  else $error("[SVA] ALU and MUL writeback in the same cycle");

  a_occ_bound: assert property (@(posedge clk) disable iff (!rst_n)
                    u_dut.rs_occupancy <= `OOO_RS_SIZE)
                  else $error("[SVA] RS occupancy exceeded OOO_RS_SIZE");

  // Invariant behind the RAT commit logic: a register being committed is
  // always still pending (its producer set it, and nothing older can clear it)
  a_commit_dest_pending: assert property (@(posedge clk) disable iff (!rst_n)
                    (u_dut.commit.valid && !u_dut.commit.exception &&
                     u_dut.commit.dest_reg != '0) |-> u_dut.u_rrt.pend[u_dut.commit.dest_reg])
                  else $error("[SVA] committing a register that is not pending");

  a_r0_zero: assert property (@(posedge clk) disable iff (!rst_n)
                    u_dut.u_rrt.rfile[0] == '0 && !u_dut.u_rrt.pend[0])
                  else $error("[SVA] r0 written or marked pending");

  a_rob_bound: assert property (@(posedge clk) disable iff (!rst_n)
                    u_dut.rob_occupancy <= `OOO_ROB_SIZE)
                  else $error("[SVA] ROB occupancy exceeded OOO_ROB_SIZE");

  // Flush happens only when a TRAP commits, and the cycle after a flush the
  // whole engine is empty
  a_flush_on_trap: assert property (@(posedge clk) disable iff (!rst_n)
                    u_dut.flush |-> (u_dut.commit.valid && u_dut.commit.exception))
                  else $error("[SVA] flush without a TRAP at the ROB head");

  a_flush_empties: assert property (@(posedge clk) disable iff (!rst_n)
                    u_dut.flush |=> (u_dut.rob_occupancy == 0 && u_dut.rs_occupancy == 0 &&
                                     !u_dut.iq_deq_valid && !u_dut.pipeline_active))
                  else $error("[SVA] state survived a flush");

  // Nothing enters the engine during a flush
  a_no_alloc_in_flush: assert property (@(posedge clk) disable iff (!rst_n)
                    u_dut.flush |-> !u_dut.disp_fire && !dut_if.instr_ready)
                  else $error("[SVA] instruction accepted during a flush");

  c_rob_full:       cover property (@(posedge clk) u_dut.rob_occupancy == `OOO_ROB_SIZE);
  c_deep_flush:     cover property (@(posedge clk) disable iff (!rst_n)
                      u_dut.flush && u_dut.rob_occupancy > `OOO_ROB_SIZE/2);
  c_rs_full:        cover property (@(posedge clk) u_dut.rs_occupancy == `OOO_RS_SIZE);
  c_back_to_back:   cover property (@(posedge clk) disable iff (!rst_n)
                      u_dut.issue_fired ##1 u_dut.issue_fired);
  // Something issues while a MUL issued 1-2 cycles earlier is still in M1/M2
  c_mul_overlap:    cover property (@(posedge clk) disable iff (!rst_n)
                      (u_dut.issue_fired && u_dut.eu_req.opcode == OP_MUL)
                      ##[1:2] u_dut.issue_fired);
  c_alu_blocked:    cover property (@(posedge clk) disable iff (!rst_n)
                      u_dut.alu_block && |u_dut.rs_entry_ready && !u_dut.issue_fired);

  // ── TB components ─────────────────────────────────────────────────────────
  mailbox #(ooo_transaction) gen2drv_mb;
  mailbox #(ooo_mon_event)   mon2scb_mb;
  ooo_generator  gen;
  ooo_driver     drv;
  ooo_monitor    mon;
  ooo_scoreboard scb;
  ooo_coverage   cov;

  task automatic run_phase(string name, gen_mode_e mode, int n, int dep, int trap_w = 0);
    $display("\n==== %s ====", name);
    gen.mode             = mode;
    gen.num_transactions = n;
    gen.dep_probability  = dep;
    gen.trap_weight      = trap_w;
    fork
      gen.run();
      drv.run();
    join
    drain();
  endtask

  // Wait until the DUT is empty (IQ, RS, EU) instead of a fixed cycle count.
  // A fixed 40 was too short after dependent-MUL bursts: up to RS+IQ serial
  // MULs at 3 cycles each are still in flight when the last input lands.
  task automatic drain(int max_cycles = 5000);
    int n = 0;
    do begin
      @(posedge clk);
      n++;
    end while ((u_dut.iq_deq_valid || dut_if.rs_occupancy != 0 ||
                dut_if.rob_occupancy != 0 || u_dut.pipeline_active) && n < max_cycles);
    if (n >= max_cycles) scb.fail("drain timeout: DUT never went idle");
    repeat (5) @(posedge clk);
  endtask

  task automatic toggle_low_power(int times);
    repeat (times) begin
      repeat ($urandom_range(5, 25)) @(posedge clk);
      dut_if.low_power_mode <= ~dut_if.low_power_mode;
    end
  endtask

  initial begin
    logic [31:0] dut_rf  [16];
    logic        dut_pend [16];

    gen2drv_mb = new();
    mon2scb_mb = new();
    gen = new(gen2drv_mb);
    drv = new(dut_if, gen2drv_mb);
    mon = new(dut_if, mon2scb_mb);
    scb = new(mon2scb_mb);
    cov = new(dut_if);

    dut_if.low_power_mode = 1'b0;
    drv.reset_signals();
    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    @(posedge clk);

    fork
      mon.run();
      scb.run();
      forever begin
        @(posedge clk);
        if (rst_n) cov.sample_cycle();
      end
    join_none

    run_phase("PHASE 1: Directed sanity",       GEN_DIRECTED,    0,  0);
    run_phase("PHASE 2: Constrained-random",     GEN_RANDOM,    500, 40);
    run_phase("PHASE 3: Dependency stress",      GEN_DEP_STRESS, 200, 0);
    run_phase("PHASE 4: Dependent MUL bursts",   GEN_MUL_BURST,  150, 0);

    $display("\n==== PHASE 5: Low-power toggling ====");
    gen.mode             = GEN_RANDOM;
    gen.num_transactions = 300;
    gen.dep_probability  = 60;
    gen.trap_weight      = 1;
    fork
      gen.run();
      drv.run();
      toggle_low_power(20);
    join
    dut_if.low_power_mode <= 1'b0;
    drain();

    // Phase 4 fills the RS with LP off; repeat it with LP on so the
    // high/full occupancy bins are also hit in low-power mode.
    dut_if.low_power_mode <= 1'b1;
    run_phase("PHASE 6: MUL bursts, low-power on", GEN_MUL_BURST, 100, 0);
    dut_if.low_power_mode <= 1'b0;

    run_phase("PHASE 7: Random with TRAPs (precise exceptions)", GEN_RANDOM, 400, 50, 5);

    run_phase("PHASE 8a: ROB fill, low-power off", GEN_ROB_FILL, 12, 0);
    dut_if.low_power_mode <= 1'b1;
    run_phase("PHASE 8b: ROB fill, low-power on",  GEN_ROB_FILL, 12, 0);
    dut_if.low_power_mode <= 1'b0;

    // Let the scoreboard consume everything, then compare final state
    drain();
    while (mon2scb_mb.num() != 0) @(posedge clk);   // scoreboard caught up
    mon2scb_mb.put(null);
    #100;
    foreach (dut_rf[i]) begin
      dut_rf[i]  = u_dut.u_rrt.rfile[i];
      dut_pend[i] = u_dut.u_rrt.pend[i];
    end
    scb.final_check(dut_rf, dut_pend);

    $display("\n==== ACTIVITY COUNTERS ====");
    $display("  active_cycles = %0d", dut_if.active_cycles);
    $display("  idle_cycles   = %0d", dut_if.idle_cycles);
    $display("  issue_count   = %0d", dut_if.issue_count);
    $display("  EU bank loads = %0d", dut_if.dp_load_count);
    $display("  driver stalls = %0d", drv.stall_cycles);
    mon.report();
    scb.report();
    cov.report();

    if (scb.errors == 0) $display("\n[TOP] SIMULATION PASSED");
    else                 $display("\n[TOP] SIMULATION FAILED (%0d errors)", scb.errors);
    $finish;
  end

  initial begin
    #5_000_000;
    $fatal(1, "[TOP] simulation timeout");
  end

  initial begin
    if ($test$plusargs("WAVES")) begin
      $dumpfile("ooo_engine.vcd");
      $dumpvars(0, tb_top);
    end
  end

endmodule
