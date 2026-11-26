// =============================================================================
// tb_driver.sv
// Drives transactions onto the instruction port with a valid/ready handshake.
// valid is raised after a clock edge; the transfer happens on the first later
// edge where instr_ready is high (sampled before that edge's NBA updates, i.e.
// exactly the value the DUT sees). Backpressure cycles are counted.
// =============================================================================

`ifndef TB_DRIVER_SV
`define TB_DRIVER_SV

`include "tb_transaction.sv"

class ooo_driver;
  virtual ooo_if vif;
  mailbox #(ooo_transaction) gen2drv;
  int unsigned driven_count = 0;
  int unsigned stall_cycles = 0;

  function new(virtual ooo_if v, mailbox #(ooo_transaction) mb);
    vif     = v;
    gen2drv = mb;
  endfunction

  task reset_signals();
    vif.instr_valid <= 1'b0;
    vif.instr_in    <= '0;
  endtask

  // Drains one generator stream (until the null end marker)
  task run();
    ooo_transaction t;
    forever begin
      gen2drv.get(t);
      if (t == null) break;
      repeat (t.delay_before) @(posedge vif.clk);
      drive(t);
      driven_count++;
    end
    vif.instr_valid <= 1'b0;
  endtask

  task drive(ooo_transaction t);
    vif.instr_in    <= t.to_micro_op();
    vif.instr_valid <= 1'b1;
    do begin
      @(posedge vif.clk);
      if (!vif.instr_ready) stall_cycles++;
    end while (!vif.instr_ready);
    vif.instr_valid <= 1'b0;
  endtask
endclass

`endif // TB_DRIVER_SV
