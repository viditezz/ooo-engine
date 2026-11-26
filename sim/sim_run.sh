#!/usr/bin/env bash
# =============================================================================
# sim_run.sh — run from the sim/ folder
#
#   bash sim_run.sh questa [seed]   class-based TB + code & functional coverage
#   bash sim_run.sh vcs    [seed]   same, on Synopsys VCS
#   bash sim_run.sh xcelium [seed]  Cadence: directed + random + class TB w/ coverage
#   bash sim_run.sh xcelium-gui     Cadence: directed test in SimVision
#   bash sim_run.sh iverilog [seed] directed test + self-checking random test
#
# Everything runs in the foreground so you can watch it finish.
# =============================================================================
set -e

SIMULATOR=${1:-questa}
SEED=${2:-1}
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RTL="$ROOT/rtl"
TB="$ROOT/tb"

echo "============================================================"
echo "  OOO Engine (RS + ROB) — simulator: $SIMULATOR   seed: $SEED"
echo "============================================================"

case "$SIMULATOR" in

  questa)
    # tb_top.sv `includes the DUT and every TB file (one compilation unit),
    # so it is the only file handed to vlog.
    rm -rf work
    vlib work
    vlog -sv -timescale 1ns/1ps +cover=bcesft \
         +incdir+"$RTL" +incdir+"$TB" \
         "$TB/tb_top.sv" -l compile.log
    vsim -c -coverage -sv_seed "$SEED" -onfinish exit work.tb_top \
         -do "coverage save -onexit ooo_coverage.ucdb; run -all; quit -f" \
         -l sim.log
    vcover report -details  -output code_cov_report.txt        ooo_coverage.ucdb
    vcover report -cvg -details -output functional_cov_report.txt ooo_coverage.ucdb
    echo
    echo "[SIM] sim log              : sim/sim.log"
    echo "[SIM] code coverage        : sim/code_cov_report.txt"
    echo "[SIM] functional coverage  : sim/functional_cov_report.txt"
    grep -E "PASSED|FAILED" sim.log || true
    ;;

  vcs)
    vcs -full64 -sverilog -timescale=1ns/1ps -debug_access+all \
        -cm line+tgl+cond+fsm+branch \
        +incdir+"$RTL" +incdir+"$TB" "$TB/tb_top.sv" -o simv_ooo
    ./simv_ooo +ntb_random_seed="$SEED" -cm line+tgl+cond+fsm+branch -cm_dir ooo_cov
    urg -dir ooo_cov.vdb -report ooo_cov_report -format text
    ;;

  xcelium)
    # Cadence Xcelium. Run from csh after the tool env is loaded (`which xrun`
    # must work), then:  bash sim_run.sh xcelium 1
    XR="xrun -sv -timescale 1ns/1ps -incdir $RTL -incdir $TB -access +r"

    echo; echo "---- 1/3  directed test (tb_simple.v) ----"
    $XR "$ROOT/tb_simple.v" -top tb_simple -l xrun_simple.log || echo "[SIM] xrun reported errors (see xrun_simple.log)"

    echo; echo "---- 2/3  self-checking random test (tb_random.sv) ----"
    $XR "$ROOT/tb_random.sv" -top tb_random -l xrun_random.log \
        +SEED="$SEED" +N=3000 || echo "[SIM] xrun reported errors (see xrun_random.log)"

    echo; echo "---- 3/3  class TB + code & functional coverage (tb/tb_top.sv) ----"
    # -covdut: code coverage on the design only, not on the testbench
    $XR "$TB/tb_top.sv" -top tb_top -l xrun_top.log -svseed "$SEED" \
        -coverage all -covdut ooo_issue_engine_top \
        -covoverwrite -covtest "seed$SEED" || echo "[SIM] xrun reported errors (see xrun_top.log)"

    # Coverage report. The database needs an imc at least as new as this
    # xrun (Incisive 15.2's imc cannot read a 24.09 database). Override with
    #   env IMC=/path/to/imc bash sim_run.sh xcelium 1   (csh syntax)
    XROOT="$(cd "$(dirname "$(command -v xrun)")/../.." && pwd)"
    # Newest vManager first (a newer imc reads older databases, not vice versa)
    if [ -z "$IMC" ]; then
      for c in $(ls -d "$(dirname "$XROOT")"/VMANAGER*/bin/imc \
                       "$XROOT"/tools*/bin/imc 2>/dev/null | sort -r); do
        if [ -x "$c" ]; then IMC="$c"; break; fi
      done
    fi
    {
      echo "load -run cov_work/scope/seed$SEED"
      echo "report -summary -out code_cov_summary.txt"
      echo "report -summary -metrics block -out cov_block.txt"
      echo "report -summary -metrics expression -out cov_expr.txt"
      echo "report -summary -metrics toggle -out cov_toggle.txt"
      echo "report -detail -metrics toggle -out cov_toggle_detail.txt"
      echo "report -detail -metrics covergroup -out functional_cov_report.txt"
      echo "exit"
    } > imc_report.tcl
    echo; echo "---- coverage report ----"
    if [ -z "$IMC" ]; then
      echo "[SIM] no imc found next to this Xcelium install."
      echo "      look in:  ls -d /home/cadence/install_RB_8.7/*/"
      echo "      then:     env IMC=<path>/imc bash sim_run.sh xcelium $SEED"
    else
      echo "[SIM] using $IMC"
      # MDV_XLM_HOME tells imc which simulator coverage engine to use. The
      # C2S environment can leave it on Incisive 15.2, which cannot read the
      # 24.09 database ("serialization exception"), so pin it to this xrun.
      echo "[SIM] MDV_XLM_HOME=$XROOT"
      MDV_XLM_HOME="$XROOT" "$IMC" -exec imc_report.tcl 2>&1 | tee imc.log
      if grep -q '^\*E' imc.log; then
        echo "[SIM] imc failed (see sim/imc.log). The database is fine; it needs"
        echo "      an imc from Xcelium 24.09 or newer:  env IMC=<path>/imc bash sim_run.sh xcelium $SEED"
      else
        echo "[SIM] code coverage       : sim/code_cov_summary.txt (per metric: cov_block / cov_expr / cov_toggle .txt)"
        echo "[SIM] functional coverage : sim/functional_cov_report.txt"
      fi
    fi

    echo; echo "================ SUMMARY ================"
    grep -h -E "PASS|FAIL|RESULT" xrun_simple.log xrun_random.log xrun_top.log | grep -v "^xrun" || true
    grep -h "\[COV\]" xrun_top.log || true
    # The summary lists every instance with its own (local) numbers; add them
    # up for the whole design (should match the imc GUI's recursive totals).
    for f in cov_block.txt cov_expr.txt cov_toggle.txt; do
      [ -f "$f" ] && grep -oE '\([0-9]+/[0-9]+\)' "$f" | tr -d '()' | \
        awk -F/ -v m="${f%.txt}" '{a+=$1; b+=$2} END {if (b) printf "[CODE] %s (whole design): %.2f%% (%d/%d)\n", m, 100*a/b, a, b}'
    done
    ;;

  xcelium-gui)
    # Directed test in SimVision, same style as the SEC-DED codec runs
    xrun -sv -timescale 1ns/1ps -incdir "$RTL" -access +rwc -gui \
         "$ROOT/tb_simple.v" -top tb_simple
    ;;

  iverilog)
    # iverilog has no classes/covergroups, so it runs the procedural tests.
    iverilog -g2012 -I "$RTL" -o simv_simple "$ROOT/tb_simple.v"
    vvp simv_simple
    iverilog -g2012 -I "$RTL" -o simv_random "$ROOT/tb_random.sv"
    vvp simv_random +SEED="$SEED" +N=3000
    ;;

  *)
    echo "usage: bash sim_run.sh [questa|vcs|xcelium|xcelium-gui|iverilog] [seed]"
    exit 1
    ;;
esac
