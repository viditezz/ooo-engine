# OOO Engine — Single-Issue Tomasulo Backend with a Reorder Buffer

Synthesizable SystemVerilog dynamic-scheduling backend: out-of-order issue and
execution, **in-order commit through a reorder buffer, precise exceptions**,
plus a layered, self-checking verification environment.

```
 instr ─► [IQ FIFO] ─► dispatch ─────────► [Reservation Station] ─► oldest-first ─► [Execution Unit]
              ▲        │ rename: RAT +        ▲   age matrix            select        ALU: 1 cycle
              │        │ ROB operand lookup   │                                       MUL: 3 cycles
              │        ▼                      │                                           │
              │   [ROB] ◄───── complete ──────┴───────── writeback broadcast ◄────────────┘
              │     │ head, in order
              │     ▼
              │   commit ─► [ARF]          TRAP at head ─► flush IQ / RS / EU / ROB / RAT
```

## Files

```
rtl/common_defs_pkg.sv        sizes (`OOO_RS_SIZE, `OOO_ROB_SIZE ...) and shared types
rtl/instruction_queue.sv      input FIFO, backpressure, flush
rtl/register_ready_table.sv   rename table (pending bit + ROB tag) and architectural RF, r0 = 0
rtl/reorder_buffer.sv         ROB: allocate, complete, in-order commit, operand lookup, flush
rtl/reservation_station.sv    RS slots, snoop, same-cycle wakeup, age matrix, free at issue
rtl/wakeup_select.sv          oldest-first single-issue select
rtl/execution_unit.sv         1-cycle ALU + 3-stage pipelined MUL, shared WB port
rtl/ooo_issue_engine_top.sv   integration, dispatch, activity counters
tb/                           class TB: generator, driver, monitor, scoreboard, coverage, SVA
tb_simple.v                   directed test + waveform (OOO execution, in-order commit, precise trap)
tb_random.sv                  self-checking random test (iverilog)
sim/sim_run.sh                questa | vcs | xcelium | xcelium-gui | iverilog
```

## Sizing

All widths derive from macros in `common_defs_pkg.sv`. Override at compile
time: `iverilog -DOOO_RS_SIZE=16 -DOOO_ROB_SIZE=32 ...`. Defaults: RS 8, ROB 16
(ROB must be a power of two). Regressed at RS/ROB = 2/4, 4/8, 8/8, 8/16, 16/32.
Module parameters: `ENABLE_LOW_POWER`, `IQ_DEPTH` (power of two).

## Microarchitecture

| Topic | Behaviour |
|---|---|
| Tags | Tag = ROB index. Every instruction owns its ROB entry from dispatch to commit, so in-flight tags are unique. RS slots are a separate pool, freed at issue. |
| Rename | RAT per register: pending bit + ROB tag of the newest producer. A pending source is looked up in the ROB: if that entry is done (or writes back this cycle) the value is taken from there, otherwise the RS waits on the tag. |
| Wakeup | Waiting entries capture the broadcast value. An operand whose producer broadcasts *this* cycle counts as ready now and is bypassed into the issue mux. |
| Select | Oldest-first via an age matrix (`age_row[j][i]` = j older than i). |
| Dispatch | Needs a ROB entry, and an RS slot unless it is a TRAP. A slot or entry freed this cycle can be re-used the same cycle. `valid=0`, `OP_NOP` and undefined opcodes are popped and dropped. ADDI ignores src2. |
| Commit | ROB head retires when done, one per cycle, in program order. The architectural register file is written only here. The RAT pending bit clears only if the committing tag is still the newest producer (WAW safe). r0 is hardwired to zero. |
| Precise exceptions | `OP_TRAP` is allocated already complete. When it reaches the ROB head it commits as an exception and flushes IQ, RS, EU pipeline, ROB and RAT in one cycle; nothing is accepted that cycle. Everything older has committed, everything younger is squashed (even if it already wrote back), so the register file is exactly the state after the last instruction before the TRAP. |
| Execution | ALU result registered at the issue edge (1 cycle). MUL: operands → three half-width products → sum → broadcast (3 cycles, one new MUL per cycle). |
| WB port | One port. A MUL in its last stage reserves the next slot (`alu_block`), so select issues only MULs that cycle. |
| Low power | `low_power_mode`: EU data-register banks load only when their stage receives a valid op (operand isolation). `dp_load_count` measures it (≈4.0 → ≈0.83 bank loads/cycle on random traffic). |

Known trade-offs: select → RS mux (with same-cycle bypass) → ALU → register is
one cycle. The ROB operand lookup sits on the dispatch path (RAT → ROB read →
RS write). One commit per cycle matches the single issue width. No branches,
so the only flush source is TRAP.

## Verification

| Test | Simulator | Checks |
|---|---|---|
| `tb_simple.v` | iverilog / Xcelium | Directed: SUB writes back before an older MUL but commits after it; TRAP squashes a younger ADDI that already wrote back; restart after the flush. Checks every writeback, commit order, the flush and the final register file. |
| `tb_random.sv` | iverilog / Xcelium | ~4000 random ops in 6 phases (LP off/on, dependencies + NOPs, MUL bursts, ~5% TRAPs, ROB fill). Tag-exact model with separate speculative and committed register files; in-order commit check; flush ⇔ TRAP; final ARF; one-hot issue, WB-port collision, deadlock watchdog. |
| `tb/tb_top.sv` | Questa / VCS / Xcelium | 8 phases (directed, random, dependency stress, MUL bursts, LP toggling, MUL bursts in LP, random TRAPs, ROB fill in both LP modes), ROB-aware scoreboard, 9 covergroups, SVA |

The scoreboard binds each instruction to its ROB tag at allocation (the IQ is in
order). Writebacks may come in any order and are checked against the
speculative model; commits must come in allocation order, must have written
back, and are checked against the committed model. A flush drops everything
younger and restores the speculative model from the committed one.

Mutation-tested on `tb_random.sv`: 12 injected ROB/flush/rename bugs (commit
before done, ROB overflow, missing writeback bypass, stale ROB read, WAW pending
clear, RAT/EU/IQ/RS not flushed, TRAP not flushing, imprecise flush, RS slot
reuse), all caught.

Assertions (`tb_top.sv`): single issue, issue only ready entries, ALU never issued
into a reserved WB slot, no WB collision, RS and ROB occupancy bounds, r0 stays
zero, flush only on a TRAP commit, flush empties the whole engine, nothing
accepted during a flush. Covers: RS full, ROB full, deep flush, back-to-back
issue, issue during MUL, ALU blocked by MUL.

## Results

See [`results/README.md`](results/README.md): block 100%, expression 100%,
functional 100% (9 covergroups), toggle 94.64%, 0 errors across all three
testbenches on Xcelium 24.09.

![Waveform: out-of-order writeback, in-order commit, precise flush](docs/waveform.png)

See `HOW_TO_RUN.md` for commands.
