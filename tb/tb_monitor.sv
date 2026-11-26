// =============================================================================
// tb_monitor.sv
// Passive monitor: samples the DUT every clock edge and forwards typed events
// to the scoreboard. Never drives.
//
// Event order within one edge is fixed: WRITEBACK, COMMIT, INPUT, ROB_ALLOC,
// ISSUE. Commit must come before allocation because the ROB entry committing
// this cycle may be re-allocated (same tag) by a dispatch in the same cycle.
// =============================================================================

`ifndef TB_MONITOR_SV
`define TB_MONITOR_SV

`include "common_defs_pkg.sv"

typedef enum {MON_WRITEBACK, MON_COMMIT, MON_INPUT, MON_ROB_ALLOC, MON_ISSUE} mon_event_type_e;

class ooo_mon_event;
  mon_event_type_e             etype;
  time                         timestamp;
  micro_op_t                   uop;           // MON_INPUT
  writeback_t                  wb;            // MON_WRITEBACK
  commit_t                     cm;            // MON_COMMIT
  bit                          flush;         // MON_COMMIT: flush asserted with it
  logic [`OOO_TAG_W-1:0]       tag;           // MON_ROB_ALLOC
  int unsigned                 rs_occupancy;  // MON_ISSUE

  function new(mon_event_type_e t);
    etype     = t;
    timestamp = $time;
  endfunction
endclass

class ooo_monitor;
  virtual ooo_if vif;
  mailbox #(ooo_mon_event) mon2scb;
  int unsigned input_events    = 0;
  int unsigned dispatch_events = 0;
  int unsigned commit_events   = 0;
  int unsigned flush_events    = 0;
  int unsigned issue_events    = 0;
  int unsigned wb_events       = 0;

  function new(virtual ooo_if v, mailbox #(ooo_mon_event) mb);
    vif     = v;
    mon2scb = mb;
  endfunction

  task run();
    ooo_mon_event ev;
    forever begin
      @(posedge vif.clk);
      if (!vif.rst_n) continue;

      if (vif.wb_out.valid) begin
        ev = new(MON_WRITEBACK);
        ev.wb = vif.wb_out;
        mon2scb.put(ev);
        wb_events++;
        if ($test$plusargs("VERBOSE"))
          $display("[MON] %0t WB r%0d = 0x%08h (tag %0d)", $time,
                   ev.wb.dest_reg, ev.wb.result, ev.wb.tag);
      end
      if (vif.commit_out.valid || vif.flush_out) begin
        ev = new(MON_COMMIT);
        ev.cm    = vif.commit_out;
        ev.flush = vif.flush_out;
        mon2scb.put(ev);
        commit_events++;
        if (vif.flush_out) flush_events++;
      end
      if (vif.instr_valid && vif.instr_ready) begin
        ev = new(MON_INPUT);
        ev.uop = vif.instr_in;
        mon2scb.put(ev);
        input_events++;
      end
      if (vif.rob_alloc_fire) begin
        ev = new(MON_ROB_ALLOC);
        ev.tag = vif.rob_alloc_tag;
        mon2scb.put(ev);
        dispatch_events++;
      end
      if (vif.issue_fired) begin
        ev = new(MON_ISSUE);
        ev.rs_occupancy = vif.rs_occupancy;
        mon2scb.put(ev);
        issue_events++;
      end
    end
  endtask

  function void report();
    $display("[MON] inputs=%0d rob_allocs=%0d issues=%0d writebacks=%0d commits=%0d flushes=%0d",
             input_events, dispatch_events, issue_events, wb_events,
             commit_events, flush_events);
  endfunction
endclass

`endif // TB_MONITOR_SV
