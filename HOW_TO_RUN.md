# How to Run — OOO Engine (RS + ROB)

```
ooo_engine/
├── rtl/            synthesizable RTL (works on iverilog, Questa, VCS, Verilator)
├── tb/             class-based TB: generator/driver/monitor/scoreboard/coverage + SVA
├── tb_simple.v     directed test: OOO execution, in-order commit, precise TRAP
├── tb_random.sv    self-checking random test that runs on iverilog
└── sim/sim_run.sh  one script for all simulators
```

## Local (iverilog + GTKWave)

Run from the `ooo_engine` folder:

```bash
# directed test + waveform
iverilog -g2012 -I rtl -o simv tb_simple.v && vvp simv
gtkwave waves.vcd

# self-checking random test (3000 instructions, pick any seed)
iverilog -g2012 -I rtl -o simr tb_random.sv && vvp simr +SEED=1 +N=3000
```

The `sorry: constant selects in always_* processes` lines from iverilog are harmless.
A passing random run ends with `RESULT: PASS (0 errors)`.

Directed test output (r5 writes back before r4 but commits after it; r8
writes back but is squashed by the TRAP):
```
t=145000  WB:     r5 = 2  (tag 4)
t=155000  WB:     r4 = 245  (tag 3)
t=165000  COMMIT: r4 = 245  (tag 3)
t=175000  COMMIT: r5 = 2  (tag 4)
t=185000  WB:     r8 = 99  (tag 8)
t=205000  COMMIT: r7 = 1715  (tag 6)
t=215000  COMMIT: TRAP (tag 7) -> FLUSH
t=275000  COMMIT: r10 = 43  (tag 0)
final ARF: r7=1715 r8=0 (squashed) r10=43
PASS: 9/9 writebacks, 9/9 commits in order, 1 precise flush
```

Different sizes: add `-DOOO_RS_SIZE=16 -DOOO_ROB_SIZE=32` to the iverilog command.

## Xcelium (Cadence)

```bash
cd sim
bash sim_run.sh xcelium 1       # directed + random + class TB with coverage, then imc report
bash sim_run.sh xcelium-gui     # directed test in SimVision
```

## Questa (full TB + code & functional coverage)

```bash
cd sim
bash sim_run.sh questa 1        # last arg = random seed
```

Outputs in `sim/`: `sim.log`, `code_cov_report.txt`, `functional_cov_report.txt`.
The run ends with `[TOP] SIMULATION PASSED` and a `[COV]` summary.

Only `tb/tb_top.sv` is passed to `vlog`: it `include`s the RTL and every TB file
as one compilation unit (each file has an include guard), so nothing needs a
package import.
