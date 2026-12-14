#!/usr/bin/env bash
# Functional check of traffic_memory with Verilator (>= 5.0, --timing): the
# testbench plays the host, the two traffic generators run against the
# behavioural channel model.
# Usage: src/sim/verilator/run_traffic_memory.sh
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
RTL=$ROOT/src/rtl
WORK=$ROOT/build/traffic_memory_verilator
mkdir -p "$WORK"

verilator --binary --timing \
    -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-EOFNEWLINE -Wno-SYNCASYNCNET -Wno-WIDTH -Wno-MULTIDRIVEN \
    -I"$RTL/include" \
    --top-module traffic_memory_tb \
    "$ROOT/src/sim/traffic_memory_tb.sv" \
    "$ROOT/src/sim/verilator/HBM_controller_top_model.sv" \
    "$RTL/boards/au280/traffic_generator.sv" \
    "$RTL/boards/au280/traffic_memory.sv" \
    "$RTL/boards/au280/dual_clock_ram.sv" \
    --Mdir "$WORK/obj_dir" -o Vtraffic_memory

"$WORK/obj_dir/Vtraffic_memory"
