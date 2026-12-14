#!/usr/bin/env bash
# Functional check of the traffic generator with Verilator (>= 5.0, --timing),
# against the behavioural channel model.
# Usage: src/sim/verilator/run_traffic_generator.sh
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
RTL=$ROOT/src/rtl
WORK=$ROOT/build/traffic_generator_verilator
mkdir -p "$WORK"

verilator --binary --timing \
    -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-EOFNEWLINE -Wno-SYNCASYNCNET -Wno-WIDTH \
    -I"$RTL/include" \
    --top-module traffic_generator_tb \
    "$ROOT/src/sim/traffic_generator_tb.sv" \
    "$ROOT/src/sim/verilator/HBM_controller_top_model.sv" \
    "$RTL/boards/au280/traffic_generator.sv" \
    --Mdir "$WORK/obj_dir" -o Vtraffic_generator

"$WORK/obj_dir/Vtraffic_generator"
