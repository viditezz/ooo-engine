// =============================================================================
// tb_scoreboard.sv
// Golden reference model, tag-exact and ROB-aware.
//
//   INPUT      : in program order, compute the expected result on a
//                SPECULATIVE register file (r0 stays 0) and queue it. TRAPs are
//                queued too. Non-ROB micro-ops (valid=0 / NOP) are dropped by
//                the DUT, so they are not queued.
//   ROB_ALLOC  : the IQ is in-order, so bind the oldest queued expectation to
//                the allocated ROB tag and append the tag to the commit order.
//                A tag that is still bound = tag reuse bug.
//   WRITEBACK  : any order. Tag must be bound and not yet complete; dest and
//                result must match that binding.
//   COMMIT     : must be the oldest allocated tag, must have written back,
//                dest/value/exception must match. Updates the COMMITTED
//                register file — the architectural state.
//   FLUSH      : only with a TRAP commit. Everything still bound or queued is
//                younger than the TRAP: dropped. Speculative RF := committed RF.
//   END OF TEST: nothing queued or bound (lost wakeup / lost commit), and the
//                DUT ARF matches the committed model with nothing pending.
// =============================================================================

`ifndef TB_SCOREBOARD_SV
`define TB_SCOREBOARD_SV

`include "tb_monitor.sv"

typedef struct {
  logic [3:0]  dest;
  logic [31:0] result;
  opcode_t     op;
  bit          trap;
  bit          done;
} exp_t;

class ooo_scoreboard;
  mailbox #(ooo_mon_event) mon2scb;

  logic [31:0] spec_rf [16];     // program order, at input time
  logic [31:0] com_rf  [16];     // committed (architectural)
  exp_t        prog_q[$];        // accepted, not yet in the ROB (program order)
  exp_t        in_flight[int];   // keyed by ROB tag
  int          commit_q[$];      // ROB tags in allocation (= commit) order

  int unsigned inputs   = 0;
  int unsigned checks   = 0;
  int unsigned commits  = 0;
  int unsigned flushes  = 0;
  int unsigned squashed = 0;
  int unsigned errors   = 0;

  function new(mailbox #(ooo_mon_event) mb);
    mon2scb = mb;
    foreach (spec_rf[i]) begin spec_rf[i] = '0; com_rf[i] = '0; end
  endfunction

  static function logic [31:0] golden(opcode_t op, logic [31:0] a, b, imm);
    case (op)
      OP_ADD : return a + b;
      OP_SUB : return a - b;
      OP_AND : return a & b;
      OP_OR  : return a | b;
      OP_XOR : return a ^ b;
      OP_ADDI: return a + imm;
      OP_MUL : return a * b;
      default: return '0;
    endcase
  endfunction

  function void fail(string msg);
    $error("[SCB] %0t %s", $time, msg);
    errors++;
  endfunction

  task run();
    ooo_mon_event ev;
    forever begin
      mon2scb.get(ev);
      if (ev == null) break;
      case (ev.etype)
        MON_WRITEBACK : on_writeback(ev.wb);
        MON_COMMIT    : on_commit(ev.cm, ev.flush);
        MON_INPUT     : on_input(ev.uop);
        MON_ROB_ALLOC : on_alloc(ev.tag);
        default       : ;
      endcase
    end
  endtask

  function void on_input(micro_op_t u);
    exp_t e;
    if (!(u.valid && is_rob_op(u.opcode))) return;   // DUT drops these
    e.op   = u.opcode;
    e.done = 0;
    if (u.opcode == OP_TRAP) begin
      e.trap   = 1;
      e.dest   = 0;
      e.result = '0;
    end else begin
      e.trap   = 0;
      e.dest   = u.dest;
      e.result = golden(u.opcode, spec_rf[u.src1], spec_rf[u.src2], u.imm);
      if (u.dest != 0) spec_rf[u.dest] = e.result;
    end
    prog_q.push_back(e);
    inputs++;
  endfunction

  function void on_alloc(logic [`OOO_TAG_W-1:0] tag);
    if (prog_q.size() == 0) begin
      fail("ROB allocate with no pending instruction");
      return;
    end
    if (in_flight.exists(tag))
      fail($sformatf("tag %0d re-allocated while still in flight", tag));
    in_flight[tag] = prog_q.pop_front();
    commit_q.push_back(tag);
  endfunction

  function void on_writeback(writeback_t w);
    checks++;
    if (!in_flight.exists(w.tag) || in_flight[w.tag].done || in_flight[w.tag].trap) begin
      fail($sformatf("writeback for tag %0d not in flight (double/phantom)", w.tag));
      return;
    end
    if (w.dest_reg !== in_flight[w.tag].dest)
      fail($sformatf("tag %0d wrote r%0d, expected r%0d", w.tag, w.dest_reg, in_flight[w.tag].dest));
    if (w.result !== in_flight[w.tag].result)
      fail($sformatf("tag %0d %s r%0d = 0x%08h, expected 0x%08h", w.tag,
                     in_flight[w.tag].op.name(), w.dest_reg, w.result, in_flight[w.tag].result));
    in_flight[w.tag].done = 1;
  endfunction

  function void on_commit(commit_t c, bit flush);
    int   t;
    exp_t e;
    if (flush && !(c.valid && c.exception)) fail("flush without a TRAP commit");
    if (!c.valid) return;
    commits++;
    if (commit_q.size() == 0) begin
      fail("commit with nothing allocated");
      return;
    end
    t = commit_q.pop_front();
    e = in_flight[t];
    in_flight.delete(t);
    if (c.tag !== t[`OOO_TAG_W-1:0])
      fail($sformatf("commit tag %0d out of program order, expected %0d", c.tag, t));
    else if (!e.trap && !e.done)
      fail($sformatf("tag %0d committed before it wrote back", t));
    else if (c.exception !== e.trap)
      fail($sformatf("tag %0d exception=%b, expected %b", t, c.exception, e.trap));
    else if (!e.trap && (c.dest_reg !== e.dest || c.value !== e.result))
      fail($sformatf("tag %0d committed r%0d=0x%08h, expected r%0d=0x%08h",
                     t, c.dest_reg, c.value, e.dest, e.result));
    if (!e.trap && e.dest != 0) com_rf[e.dest] = e.result;
    if (e.trap) begin
      if (!flush) fail($sformatf("TRAP tag %0d committed without a flush", t));
      // Precise exception: everything younger is squashed
      flushes++;
      squashed += commit_q.size() + prog_q.size();
      commit_q.delete();
      prog_q.delete();
      in_flight.delete();
      foreach (spec_rf[i]) spec_rf[i] = com_rf[i];
    end
  endfunction

  // End of test: DUT architectural state and rename table
  function void final_check(logic [31:0] dut_rf[16], logic dut_pend[16]);
    int lost = prog_q.size() + in_flight.size();
    if (lost != 0) fail($sformatf("%0d instructions never committed (lost wakeup/commit)", lost));
    foreach (com_rf[r]) begin
      if (dut_rf[r] !== com_rf[r])
        fail($sformatf("final r%0d: DUT=0x%08h expected=0x%08h", r, dut_rf[r], com_rf[r]));
      if (dut_pend[r] !== 1'b0)
        fail($sformatf("final r%0d still marked pending", r));
    end
  endfunction

  function void report();
    $display("=================================================");
    $display("[SCB] instructions=%0d writebacks checked=%0d commits checked=%0d",
             inputs, checks, commits);
    $display("[SCB] precise flushes=%0d squashed=%0d errors=%0d", flushes, squashed, errors);
    if (errors == 0) $display("[SCB] *** ALL CHECKS PASSED ***");
    else             $display("[SCB] *** FAILURES: %0d ***", errors);
    $display("=================================================");
  endfunction
endclass

`endif // TB_SCOREBOARD_SV
