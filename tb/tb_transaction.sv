// =============================================================================
// tb_transaction.sv
// Randomizable instruction transaction.
//   - opcode distribution constraint (TRAP weight set per phase: trap_w)
//   - destination mostly r1..r15, occasionally r0 (hardwired zero)
//   - dependency injection: with dep_probability %, a source is forced to one
//     of the most recently written destinations (creates RAW chains)
//   - delay_before: idle cycles before the instruction is presented (bursts)
// =============================================================================

`ifndef TB_TRANSACTION_SV
`define TB_TRANSACTION_SV

`include "common_defs_pkg.sv"

class ooo_transaction;
  rand opcode_t      opcode;
  rand logic [3:0]   src1, src2, dest;
  rand logic [31:0]  imm;
  rand int unsigned  delay_before;

  int unsigned       dep_probability = 40;   // 0..100
  int unsigned       trap_w          = 0;    // TRAP weight vs ~100 for the rest

  // Sliding window of recent destinations, shared by all transactions
  static logic [3:0] recent_dests[$];
  static int         recent_max = 4;

  constraint c_opcode { opcode inside {OP_ADD, OP_SUB, OP_AND, OP_OR,
                                       OP_XOR, OP_ADDI, OP_MUL, OP_TRAP}; }
  constraint c_dist   { opcode dist {OP_ADD:=20, OP_SUB:=15, OP_AND:=10,
                                     OP_OR:=10,  OP_XOR:=10, OP_ADDI:=20,
                                     OP_MUL:=15, OP_TRAP:=trap_w}; }
  constraint c_regs   { dest dist {0 := 1, [1:15] :/ 19}; }   // r0 writes are discarded
  // Mostly small immediates, but 1 in 5 spans all 32 bits so every
  // datapath bit (IQ, RS, EU) toggles — small-only left bits 31:8 idle.
  constraint c_imm    { imm dist { [0:255] :/ 80, [256:32'hFFFF_FFFF] :/ 20 }; }
  constraint c_delay  { delay_before dist {0:=70, [1:3]:=25, [4:8]:=5}; }

  function void post_randomize();
    int idx;
    if (recent_dests.size() > 0) begin
      if ($urandom_range(0, 99) < dep_probability) begin
        idx  = $urandom_range(0, recent_dests.size()-1);
        src1 = recent_dests[idx];
      end
      if ($urandom_range(0, 99) < dep_probability) begin
        idx  = $urandom_range(0, recent_dests.size()-1);
        src2 = recent_dests[idx];
      end
    end
    recent_dests.push_front(dest);
    if (recent_dests.size() > recent_max) void'(recent_dests.pop_back());
  endfunction

  function micro_op_t to_micro_op();
    micro_op_t m;
    m.valid  = 1'b1;
    m.opcode = opcode;
    m.src1   = src1;
    m.src2   = src2;
    m.dest   = dest;
    m.imm    = imm;
    return m;
  endfunction

  function string sprint();
    return $sformatf("%s r%0d = r%0d, r%0d, imm=%0d",
                     opcode.name(), dest, src1, src2, imm);
  endfunction
endclass

`endif // TB_TRANSACTION_SV
