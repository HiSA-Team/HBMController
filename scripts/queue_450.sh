#!/usr/bin/env bash
# Queue of 18/09 evening: verify the two new pipeline stages in Questa, then
# OOC implementation at 2.2 ns (450 MHz) and, after it, at 3.6 ns (the
# fallback post-route number). Stops at the first Questa FAIL.
#
#   nohup scripts/queue_450.sh > doc/nmp/logs/queue_450.txt 2>&1 &
#   tail -f doc/nmp/logs/queue_450.txt
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
export NMP_PART=xcu50-fsvh2104-2-e
stamp () { date '+%H:%M:%S'; }

echo "[$(stamp)] 0/5 syncing the project copies"
scripts/sync_project_sources.sh >/dev/null || { echo "!! sync failed"; exit 1; }

echo "[$(stamp)] 1/5 Questa S=256 (recompile)"
scripts/run_questa_point.sh 256 --mode B --nodebug --recompile
L=$(ls -t doc/nmp/logs/sim_d128_S256_modoB*nodebug.log | head -1)
grep -E "TB STAT\] cycles|PAPER|RESULT" "$L"
grep -q "RESULT: PASS" "$L" || { echo "!! S=256 FAIL: stopping, check the RTL"; exit 1; }

echo "[$(stamp)] 2/5 Questa S=2048"
scripts/run_questa_point.sh 2048 --mode B --nodebug
L=$(ls -t doc/nmp/logs/sim_d128_S2048_modoB*nodebug.log | head -1)
grep -E "TB STAT\] cycles|PAPER|RESULT" "$L"
grep -q "RESULT: PASS" "$L" || { echo "!! S=2048 FAIL: stopping"; exit 1; }
python3 scripts/parse_sim_log.py doc/nmp/results.csv doc/nmp/logs/*.log | tail -1

echo "[$(stamp)] 3/5 Vivado OOC synth+diag+P&R at 2.2 ns (~1 h)"
vivado -mode batch -source scripts/impl_nmp_ooc.tcl -tclargs 2.2 > build/nmp_impl/vivado_2.2.log 2>&1
echo "--- post-synthesis histogram:"; cat build/nmp_impl/synth_fail_by_module_2.2.txt
echo "--- summary:"; cat build/nmp_impl/summary_2.2.txt 2>/dev/null || tail -20 build/nmp_impl/vivado_2.2.log

echo "[$(stamp)] 4/5 Vivado OOC synth+P&R at 3.6 ns (~1 h)"
vivado -mode batch -source scripts/impl_nmp_ooc.tcl -tclargs 3.6 > build/nmp_impl/vivado_3.6.log 2>&1
cat build/nmp_impl/summary_3.6.txt 2>/dev/null || tail -20 build/nmp_impl/vivado_3.6.log

echo "[$(stamp)] 5/5 done. Reports in build/nmp_impl/, Questa logs in doc/nmp/logs/"
