// =============================================================================
// tb_coverage.sv
// Functional coverage, sampled once per clock from the interface.
//   cg_rs_occupancy : RS fill level x low-power mode
//   cg_opcode       : opcode mix at input
//   cg_dependency   : operands still pending at RS dispatch x opcode class
//   cg_issue_gap    : cycles between consecutive issues
//   cg_low_power    : LP on/off and entry/exit transitions x RS busy
//   cg_backpressure : input stalled x cause (RS full / ROB full / flush)
//   cg_mul_overlap  : instruction issued while a MUL is still in M1/M2
//   cg_rob          : ROB fill level, and commits while younger work is done
//   cg_flush        : how much in-flight work a precise flush squashes
// (Bin names avoid Questa 10.6 keywords such as "medium". Occupancy bins
//  assume OOO_RS_SIZE >= 4.)
// =============================================================================

`ifndef TB_COVERAGE_SV
`define TB_COVERAGE_SV

`include "common_defs_pkg.sv"

class ooo_coverage;
  virtual ooo_if vif;

  // Sampled values
  int unsigned occ;
  bit          lp;
  bit          bp;
  opcode_t     in_op;
  opcode_t     disp_op;
  int unsigned disp_pending;
  int unsigned issue_gap;
  bit          mul_busy;
  opcode_t     iss_op;
  int unsigned rob_occ;
  int          bp_cause;          // 0 none, 1 RS full, 2 ROB full, 3 flush
  int unsigned flush_depth;       // ROB entries at flush, TRAP included

  // Tracking state
  int unsigned cycles_since_issue = 0;
  bit          seen_issue         = 0;
  localparam int RS  = `OOO_RS_SIZE;
  localparam int ROB = `OOO_ROB_SIZE;

  covergroup cg_rs_occupancy;
    cp_occ: coverpoint occ {
      bins empty  = {0};
      bins low    = {[1:RS/2]};
      bins high   = {[RS/2+1:RS-1]};
      bins full   = {RS};
    }
    cp_lp: coverpoint lp;
    cx_occ_lp: cross cp_occ, cp_lp;
  endgroup

  covergroup cg_opcode;
    cp_op: coverpoint in_op {
      bins add_op  = {OP_ADD};
      bins sub_op  = {OP_SUB};
      bins and_op  = {OP_AND};
      bins or_op   = {OP_OR};
      bins xor_op  = {OP_XOR};
      bins addi_op = {OP_ADDI};
      bins mul_op  = {OP_MUL};
      bins trap_op = {OP_TRAP};      // precise exception at commit
      bins nop_op  = {OP_NOP};       // dropped at dispatch
    }
  endgroup

  covergroup cg_dependency;
    cp_pending: coverpoint disp_pending {
      bins none = {0};
      bins one  = {1};
      bins both = {2};
    }
    cp_class: coverpoint disp_op {
      bins alu = {OP_ADD, OP_SUB, OP_AND, OP_OR, OP_XOR, OP_ADDI};
      bins mul = {OP_MUL};
    }
    cx_dep_class: cross cp_pending, cp_class;
  endgroup

  covergroup cg_issue_gap;
    cp_gap: coverpoint issue_gap {
      bins back_to_back = {1};
      bins short_gap    = {[2:4]};
      bins mid_gap      = {[5:10]};
      bins long_gap     = {[11:$]};
    }
  endgroup

  covergroup cg_low_power;
    cp_lp_state: coverpoint lp {
      bins lp_off = {0};
      bins lp_on  = {1};
    }
    cp_lp_trans: coverpoint lp {
      bins lp_entry = (0 => 1);
      bins lp_exit  = (1 => 0);
    }
    cp_busy: coverpoint occ {
      bins idle = {0};
      bins busy = {[1:RS]};
    }
    cx_lp_busy: cross cp_lp_state, cp_busy;
  endgroup

  covergroup cg_backpressure;
    cp_bp: coverpoint bp {
      bins flowing  = {0};
      bins stalled  = {1};
    }
    cp_cause: coverpoint bp_cause {
      bins none     = {0};
      bins rs_full  = {1};
      bins rob_full = {2};
      bins flush    = {3};
    }
    cx_bp_cause: cross cp_bp, cp_cause {
      // The IQ drains one entry per cycle whenever dispatch can go (an RS slot
      // or ROB entry freed in the same cycle counts), and a flush empties it.
      // So the input can only stall while the RS or ROB is full, or during
      // the flush cycle itself.
      ignore_bins stall_nothing_full = binsof(cp_bp.stalled) && binsof(cp_cause.none);
    }
  endgroup

  covergroup cg_rob;
    cp_rob_occ: coverpoint rob_occ {
      bins empty = {0};
      bins low   = {[1:ROB/2]};
      bins high  = {[ROB/2+1:ROB-1]};
      bins full  = {ROB};
    }
    cp_lp: coverpoint lp;
    cx_rob_lp: cross cp_rob_occ, cp_lp;
  endgroup

  covergroup cg_flush;
    cp_depth: coverpoint flush_depth {
      bins only_trap = {1};                 // nothing younger in flight
      bins some      = {[2:ROB/2]};
      bins many      = {[ROB/2+1:ROB]};
    }
  endgroup

  covergroup cg_mul_overlap;
    cp_mul_busy: coverpoint mul_busy;
    cp_issued: coverpoint iss_op {
      bins alu = {OP_ADD, OP_SUB, OP_AND, OP_OR, OP_XOR, OP_ADDI};
      bins mul = {OP_MUL};
    }
    cx_overlap: cross cp_mul_busy, cp_issued;
  endgroup

  function new(virtual ooo_if v);
    vif = v;
    cg_rs_occupancy = new();
    cg_opcode       = new();
    cg_dependency   = new();
    cg_issue_gap    = new();
    cg_low_power    = new();
    cg_backpressure = new();
    cg_mul_overlap  = new();
    cg_rob          = new();
    cg_flush        = new();
  endfunction

  // Call once per posedge while out of reset
  function void sample_cycle();
    occ = vif.rs_occupancy;
    lp  = vif.low_power_mode;
    bp  = vif.instr_valid && !vif.instr_ready;
    rob_occ  = vif.rob_occupancy;
    bp_cause = vif.flush_out ? 3 : vif.rob_full ? 2 : vif.rs_full ? 1 : 0;
    cg_rs_occupancy.sample();
    cg_low_power.sample();
    cg_backpressure.sample();
    cg_rob.sample();
    if (vif.flush_out) begin
      flush_depth = vif.rob_occupancy;
      cg_flush.sample();
    end

    if (vif.instr_valid && vif.instr_ready) begin
      in_op = vif.instr_in.opcode;
      cg_opcode.sample();
    end

    if (vif.rs_disp_fire) begin
      disp_op      = vif.rs_disp_opcode;
      disp_pending = vif.rs_disp_pending;
      cg_dependency.sample();
    end

    cycles_since_issue++;
    if (vif.issue_fired) begin
      iss_op   = vif.issue_opcode;
      mul_busy = vif.mul_in_flight;
      cg_mul_overlap.sample();
      if (seen_issue) begin
        issue_gap = cycles_since_issue;
        cg_issue_gap.sample();
      end
      seen_issue         = 1;
      cycles_since_issue = 0;
    end

  endfunction

  function void report();
    $display("[COV] RS occupancy x LP : %6.2f%%", cg_rs_occupancy.get_inst_coverage());
    $display("[COV] Opcode mix         : %6.2f%%", cg_opcode.get_inst_coverage());
    $display("[COV] Dependency depth   : %6.2f%%", cg_dependency.get_inst_coverage());
    $display("[COV] Issue gap          : %6.2f%%", cg_issue_gap.get_inst_coverage());
    $display("[COV] Low-power mode     : %6.2f%%", cg_low_power.get_inst_coverage());
    $display("[COV] Backpressure       : %6.2f%%", cg_backpressure.get_inst_coverage());
    $display("[COV] MUL overlap        : %6.2f%%", cg_mul_overlap.get_inst_coverage());
    $display("[COV] ROB occupancy x LP : %6.2f%%", cg_rob.get_inst_coverage());
    $display("[COV] Flush depth        : %6.2f%%", cg_flush.get_inst_coverage());
  endfunction
endclass

`endif // TB_COVERAGE_SV
