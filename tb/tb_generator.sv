// =============================================================================
// tb_generator.sv
// Produces transactions for the driver.
//   GEN_DIRECTED   : RAW chain, MUL latency, OOO overtake, WAW, NOP, r0,
//                    precise exception (younger op finishes before a TRAP commits)
//   GEN_RANDOM     : constrained-random with configurable dependency density
//                    and TRAP weight
//   GEN_DEP_STRESS : every instruction reads the previous instruction's dest
//   GEN_MUL_BURST  : gap-free chain of dependent MULs -> RS and IQ fill (backpressure)
//   GEN_ROB_FILL   : a dependent MUL chain holds the ROB head while independent
//                    ADDIs complete behind it -> ROB full; TRAP every 3rd round
// A null handle marks end-of-stream for the driver.
// =============================================================================

`ifndef TB_GENERATOR_SV
`define TB_GENERATOR_SV

`include "tb_transaction.sv"

typedef enum {GEN_RANDOM, GEN_DIRECTED, GEN_DEP_STRESS, GEN_MUL_BURST, GEN_ROB_FILL} gen_mode_e;

class ooo_generator;
  gen_mode_e   mode             = GEN_RANDOM;
  int unsigned num_transactions = 200;
  int unsigned dep_probability  = 40;
  int unsigned trap_weight      = 0;
  mailbox #(ooo_transaction) gen2drv;

  function new(mailbox #(ooo_transaction) mb);
    gen2drv = mb;
  endfunction

  task run();
    case (mode)
      GEN_DIRECTED  : run_directed();
      GEN_RANDOM    : run_random();
      GEN_DEP_STRESS: run_dep_stress();
      GEN_MUL_BURST : run_mul_burst();
      GEN_ROB_FILL  : run_rob_fill();
    endcase
    gen2drv.put(null);
  endtask

  task run_random();
    ooo_transaction t;
    for (int i = 0; i < num_transactions; i++) begin
      t = new();
      t.dep_probability = dep_probability;
      t.trap_w          = trap_weight;
      if (!t.randomize()) $fatal(1, "[GEN] randomize failed on txn %0d", i);
      gen2drv.put(t);
    end
  endtask

  task run_directed();
    put_instr(OP_ADDI, 0, 0, 1, 5);    // r1 = 5
    put_instr(OP_ADDI, 0, 0, 2, 7);    // r2 = 7
    put_instr(OP_MUL,  1, 2, 3, 0);    // r3 = 35            (3-cycle MUL)
    put_instr(OP_MUL,  3, 2, 4, 0);    // r4 = 245           waits on r3
    put_instr(OP_SUB,  2, 1, 5, 0);    // r5 = 2             overtakes r4
    put_instr(OP_NOP,  1, 1, 6, 0);    // dropped at dispatch
    put_instr(OP_ADDI, 3, 0, 3, 100);  // r3 = 135  WAW: re-claims r3 while r4 is pending
    put_instr(OP_XOR,  3, 4, 7, 0);    // r7 = 135 ^ 245     must see the NEW r3
    put_instr(OP_ADD,  1, 2, 0, 0);    // r0 write -> discarded
    put_instr(OP_OR,   0, 5, 8, 0);    // r8 = 0 | 2         r0 still reads as 0
    // Precise exception
    put_instr(OP_MUL,  4, 2, 9, 0);    // r9 = 245 * 7       slow, older than the TRAP
    put_instr(OP_TRAP, 0, 0, 0, 0);    // flush at commit
    put_instr(OP_ADDI, 0, 0, 10, 99);  // r10 = 99           finishes first, then squashed
    put_instr(OP_TRAP, 0, 0, 0, 0, 30); // TRAP on an idle engine: nothing to squash
    put_instr(OP_ADDI, 10, 0, 11, 1);  // r11 = r10 + 1 = 1  (r10 was squashed -> 0)
  endtask

  // num_transactions = rounds
  task run_rob_fill();
    for (int i = 0; i < num_transactions; i++) begin
      put_instr(OP_ADDI, 0, 0, 1, $urandom_range(1, 9));
      repeat (8) put_instr(OP_MUL, 1, 1, 1, 0);         // ~24-cycle dependent chain
      for (int r = 0; r < `OOO_ROB_SIZE + 2; r++)
        put_instr(OP_ADDI, 0, 0, 2 + (r % 13), r);      // independent, done early
      if (i % 3 == 2) put_instr(OP_TRAP, 0, 0, 0, 0);
    end
  endtask

  task run_dep_stress();
    ooo_transaction t;
    logic [3:0] last = 1;
    for (int i = 0; i < num_transactions; i++) begin
      t = new();
      t.dep_probability = 0;           // keep the forced chain intact
      if (!t.randomize() with { src1 == last; })
        $fatal(1, "[GEN] dep_stress randomize failed");
      last = t.dest;
      gen2drv.put(t);
    end
  endtask

  task run_mul_burst();
    ooo_transaction t;
    logic [3:0] last = 1;
    for (int i = 0; i < num_transactions; i++) begin
      t = new();
      t.dep_probability = 0;
      if (!t.randomize() with { opcode == OP_MUL; src1 == last; delay_before == 0; })
        $fatal(1, "[GEN] mul_burst randomize failed");
      last = t.dest;
      gen2drv.put(t);
    end
  endtask

  task put_instr(opcode_t op, int s1, int s2, int d, int iv, int dly = 0);
    ooo_transaction t = new();
    t.opcode       = op;
    t.src1         = s1[3:0];
    t.src2         = s2[3:0];
    t.dest         = d[3:0];
    t.imm          = iv;
    t.delay_before = dly;
    gen2drv.put(t);
  endtask
endclass

`endif // TB_GENERATOR_SV
