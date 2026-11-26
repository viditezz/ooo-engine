// =============================================================================
// common_defs_pkg.sv
// Shared sizes and types for the OOO engine.
//
// Sizing is a single source of truth: these macros size every struct, port and
// array in the design. Override at compile time, e.g.
//     iverilog -DOOO_RS_SIZE=16 -DOOO_ROB_SIZE=32 ...
//     vlog +define+OOO_RS_SIZE=16 ...
//
// Tags are ROB indices: every in-flight instruction owns one ROB entry from
// dispatch to commit, so its tag is unique for that whole lifetime. RS slots
// are a separate, smaller pool and are freed at issue.
// (Plain macros + $unit typedefs instead of a package, so the same files
// compile on iverilog, Verilator, Questa and VCS.)
// =============================================================================

`ifndef COMMON_DEFS_PKG
`define COMMON_DEFS_PKG

`ifndef OOO_RS_SIZE
`define OOO_RS_SIZE 8                          // reservation-station entries (>= 2)
`endif
`ifndef OOO_ROB_SIZE
`define OOO_ROB_SIZE 16                        // reorder-buffer entries (power of 2)
`endif
`define OOO_TAG_W     $clog2(`OOO_ROB_SIZE)    // tag = ROB index
`define OOO_RS_IDX_W  $clog2(`OOO_RS_SIZE)     // RS slot index
`define OOO_OCC_W     $clog2(`OOO_RS_SIZE+1)   // RS occupancy counter width
`define OOO_ROB_OCC_W $clog2(`OOO_ROB_SIZE+1)  // ROB occupancy counter width
`define OOO_REGS    16                       // architectural registers (r0 == 0)
`define OOO_REG_W   4
`define OOO_DATA_W  32

typedef enum logic [3:0] {
  OP_ADD  = 4'h0,
  OP_SUB  = 4'h1,
  OP_AND  = 4'h2,
  OP_OR   = 4'h3,
  OP_XOR  = 4'h4,
  OP_ADDI = 4'h5,
  OP_MUL  = 4'h6,
  OP_TRAP = 4'h7,   // raises an exception at commit: precise flush of everything younger
  OP_NOP  = 4'hF
} opcode_t;

// Decoded micro-op entering the engine
typedef struct packed {
  logic                    valid;
  opcode_t                 opcode;
  logic [`OOO_REG_W-1:0]   src1;
  logic [`OOO_REG_W-1:0]   src2;
  logic [`OOO_REG_W-1:0]   dest;
  logic [`OOO_DATA_W-1:0]  imm;
} micro_op_t;

// Entry written into the reservation station at dispatch
typedef struct packed {
  logic                    valid;
  opcode_t                 opcode;
  logic                    src1_ready;
  logic [`OOO_DATA_W-1:0]  src1_val;
  logic [`OOO_TAG_W-1:0]   src1_tag;
  logic                    src2_ready;
  logic [`OOO_DATA_W-1:0]  src2_val;
  logic [`OOO_TAG_W-1:0]   src2_tag;
  logic [`OOO_REG_W-1:0]   dest_reg;
  logic [`OOO_TAG_W-1:0]   tag;
  logic [`OOO_DATA_W-1:0]  imm;
} rs_entry_t;

// Result broadcast
typedef struct packed {
  logic                    valid;
  logic [`OOO_TAG_W-1:0]   tag;
  logic [`OOO_DATA_W-1:0]  result;
  logic [`OOO_REG_W-1:0]   dest_reg;
} writeback_t;

// In-order retirement from the ROB head (one per cycle)
typedef struct packed {
  logic                    valid;
  logic [`OOO_TAG_W-1:0]   tag;
  logic [`OOO_REG_W-1:0]   dest_reg;
  logic [`OOO_DATA_W-1:0]  value;
  logic                    exception;   // TRAP: flush instead of a register write
} commit_t;

// Instruction handed to the execution unit at issue
typedef struct packed {
  logic                    valid;
  opcode_t                 opcode;
  logic [`OOO_DATA_W-1:0]  op1;
  logic [`OOO_DATA_W-1:0]  op2;
  logic [`OOO_DATA_W-1:0]  imm;
  logic [`OOO_TAG_W-1:0]   tag;
  logic [`OOO_REG_W-1:0]   dest_reg;
} ex_req_t;

// Opcodes that go through the RS and execution unit.
function automatic logic is_exec_op(input opcode_t op);
  case (op)
    OP_ADD, OP_SUB, OP_AND, OP_OR, OP_XOR, OP_ADDI, OP_MUL: is_exec_op = 1'b1;
    default:                                                is_exec_op = 1'b0;
  endcase
endfunction

// Opcodes that get a ROB entry: executable ops plus TRAP (which needs no RS
// slot or execution: it is complete at dispatch). Anything else (incl. OP_NOP)
// is dropped at dispatch.
function automatic logic is_rob_op(input opcode_t op);
  is_rob_op = is_exec_op(op) || (op == OP_TRAP);
endfunction

`endif // COMMON_DEFS_PKG
