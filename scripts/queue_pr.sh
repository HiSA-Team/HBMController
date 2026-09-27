#!/usr/bin/env bash
# Post-route with pblock + replication of the control registers, without HD.CLK_SRC.
# First 3.6 ns (the number to report), then 2.5 ns (how close it gets to 450).
#   nohup scripts/queue_pr.sh > doc/nmp/logs/queue_pr.txt 2>&1 &
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); cd "$ROOT"
export NMP_PART=xcu50-fsvh2104-2-e
stamp () { date '+%H:%M:%S'; }
for T in 3.6 2.5; do
    echo "[$(stamp)] P&R with pblock at $T ns"
    vivado -mode batch -source scripts/impl_nmp_ooc.tcl -tclargs pblock $T > build/nmp_impl/vivado_pb_$T.log 2>&1
    echo "--- post-route by module:"; cat build/nmp_impl/route_fail_by_module_$T.txt 2>/dev/null
    echo "--- summary:"; cat build/nmp_impl/summary_$T.txt 2>/dev/null || tail -20 build/nmp_impl/vivado_pb_$T.log
done
echo "[$(stamp)] done"
