# Results (Xcelium 24.09, seed 1)

| Check | Result |
|---|---|
| tb_simple | 9/9 writebacks, 9/9 commits in order, 1 precise flush |
| tb_random | ~4200 instrs, 49 precise flushes, 0 errors |
| class TB | 2313 instrs, 2166 commits, 34 flushes, 0 errors, 17 assertions clean |
| Functional coverage | 9/9 covergroups, 86/86 bins (100%) |
| Block coverage | 136/136 (100%) |
| Expression coverage | 25/25 (100%) |
| Toggle coverage | 2350/2483 (94.64%) — remaining bits are upper bits of 32-bit activity counters, unreachable in a short sim |
| Mutation testing | 12/12 injected bugs caught |

Coverage reports (`cov_*.txt`, `functional_cov_report.txt`) are generated in `sim/` by `bash sim_run.sh xcelium 1`.
