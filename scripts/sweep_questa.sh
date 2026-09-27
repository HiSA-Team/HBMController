#!/usr/bin/env bash
# Run the whole measurement matrix unattended and collect it into one CSV.
#
#   scripts/sweep_questa.sh [group ...]
#
# Groups (with no arguments: base varianti modoA robusto):
#   base      d=128, mode B, S = 256..2048            ~16 min   the main curve
#   modoA     d=128, mode A, S = 256..2048            ~16 min   the cost of empty rounds at each S
#   varianti  d = 64, 256, 512 at comparable bytes    ~20 min   MHA/GQA vs MQA vs MLA
#   robusto   dist x seed at S=1024                   ~36 min   spread, no reorder buffer
#   extra     Gemma-2B at S=256 + d=1024 at S=256     ~10 min   completes the models, brackets MLA
#   lungo     d=128, S = 4k, 8k, 16k                  ~60 min   beyond the old ceiling (segmented pass)
#   extralungo d=128, S = 32k, 64k                    ~3 h      up to 2^16 resident tokens, overnight
#
# Each run writes one row to doc/nmp/results.csv. Rerunning a group
# overwrites its rows instead of duplicating them.
#
# Constraints: d must be a power of two. Since 17/09 (segmented
# pass) the request id NO LONGER bounds S: the bound is the score
# buffer, P_NMP_MAX_SEQ_LEN (16384), and the channel capacity
# 2*S*(d/16) <= 2^24. The old table (d=128 -> S<=2048 etc.) no longer applies.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
HDR="$ROOT/src/rtl/nmp_accelerator/nmp_accelerator.svh"
CSV="$ROOT/doc/nmp/results.csv"
LOGS="$ROOT/doc/nmp/logs"
RUN="$ROOT/scripts/run_questa_point.sh"
mkdir -p "$LOGS"

# set_param_in FILE NAME VALUE - edits a localparam and CHECKS the result.
# The file must be passed: P_CAS_SKIP_EMPTY_ROUND lives in hbm_controller.svh, not
# in the accelerator header.
set_param_in () {
    local f=$1 name=$2 val=$3 got
    sed -i "s/^\(localparam[[:space:]]\+$name[[:space:]]*=[[:space:]]*\)[0-9]\+;/\1$val;/" "$f"
    got=$(grep -hE "^localparam[[:space:]]+$name[[:space:]]*=" "$f" | head -1 \
          | sed 's/.*= *\([0-9]\+\).*/\1/')
    if [ "$got" != "$val" ]; then
        echo "!! could not set $name=$val in $f (it is '$got'). Stopping."
        exit 1
    fi
}
set_param () { set_param_in "$HDR" "$1" "$2"; }

point () {       # point D MAXS S MODE [extra...]
    local d=$1 maxs=$2 s=$3 mode=$4; shift 4
    set_param P_NMP_D_HEAD      "$d"
    set_param P_NMP_MAX_SEQ_LEN "$maxs"
    "$ROOT/scripts/sync_project_sources.sh" >/dev/null
    echo
    echo "################  d=$d  S=$s  mode=$mode  $*  ################"
    "$RUN" "$s" --d-head "$d" --mode "$mode" --nodebug "$@" || {
        echo "!! run failed, moving on"; return 0; }
}

need_recompile=--recompile      # the first run of each group recompiles

group_base () {
    for s in 2048 1024 512 256; do
        point 128 2048 "$s" B $need_recompile; need_recompile=""
    done
}
group_modoA () {
    # mode A lives in P_CAS_SKIP_EMPTY_ROUND: set it here, restore it at the end
    set_param_in "$ROOT/src/rtl/include/hbm_controller.svh" P_CAS_SKIP_EMPTY_ROUND 0
    need_recompile=--recompile
    for s in 2048 1024 512 256; do
        point 128 2048 "$s" A $need_recompile; need_recompile=""
    done
    set_param_in "$ROOT/src/rtl/include/hbm_controller.svh" P_CAS_SKIP_EMPTY_ROUND 1
    need_recompile=--recompile
}
group_varianti () {
    # comparable bytes moved: constant d*S where the constraints allow it
    point  64 2048 2048 B --recompile
    point  64 2048 1024 B
    point 256 1024 1024 B --recompile
    point 256 1024  512 B
    point 512  512  512 B --recompile
    point 512  512  256 B
    need_recompile=--recompile
}
group_extra () {
    # The two points that complete the coverage of the models of Tab. I.
    #   Gemma-2B (d=256) at the low point: the row only had S=512 and S=1024.
    #   d=1024: not a model, it is the point that BRACKETS the MLA latent (576)
    #   between two measured d, since 36 blocks per token is not a power
    #   of two. Ceiling: S*d <= 262144, so d=1024 -> S <= 256.
    point  256 1024  256 B --recompile
    point 1024  256  256 B --recompile
    need_recompile=--recompile
}
group_lungo () {
    # Contexts beyond the old ceiling S*d <= 262144, made possible by the segmented
    # pass (nmp_head_engine, 17/09). The bound is now the score buffer
    # (P_NMP_MAX_SEQ_LEN, 16384 = 64 KB) and the channel capacity.
    # OPT-6.7B / Qwen2.5-7B at d=128: 4k, 8k, 16k -> the same range as the
    # GPU campaign (2k-16k). Estimate: 8, 16, 32 minutes.
    point 128 16384  4096 B --recompile
    point 128 16384  8192 B
    point 128 16384 16384 B
    need_recompile=--recompile
}
group_extralungo () {
    # To reach x = B*S = 2^15 and 2^16 on the GPU figure with MEASUREMENTS, not
    # projections. Score buffer 128 and 256 KB (32 / 64 RAMB36): fits on a
    # U280 for one channel, not for sixteen - to be reported. Estimate: 1 h + 2 h.
    # Run overnight.
    point 128 65536 32768 B --recompile
    point 128 65536 65536 B
    need_recompile=--recompile
}
group_robusto () {
    point 128 2048 1024 B $need_recompile; need_recompile=""
    for dist in normal wide extreme; do
        for seed in 1 2 3; do
            [ "$dist" = normal ] && [ "$seed" = 1 ] && continue   # already done
            point 128 2048 1024 B --dist "$dist" --seed "$seed"
        done
    done
}

# Do NOT use the name GROUPS: it is a reserved bash array (the user's
# group ids) and the assignment is silently ignored.
if [ $# -eq 0 ]; then SEL="base varianti modoA robusto"; else SEL="$*"; fi
echo "=============================================================="
echo " sweep: $SEL"
echo " start $(date +%H:%M:%S)"
echo "=============================================================="
for g in $SEL; do
    case "$g" in
        base|modoA|varianti|robusto|extra|lungo|extralungo) "group_$g" ;;
        *)
            echo
            echo "!! '$g' is not a group."
            echo "   The groups are:  base  varianti  modoA  robusto  extra  lungo  extralungo"
            echo "   No arguments (base varianti modoA robusto): scripts/sweep_questa.sh"
            echo "   A single group:                             scripts/sweep_questa.sh base"
            echo "   (the argument is NOT a context length: the S values are"
            echo "    already inside the groups. For a single point use"
            echo "    scripts/run_questa_point.sh <S>)"
            exit 1 ;;
    esac
done

# restore the reference configuration, so the repo stays where it should
set_param P_NMP_D_HEAD 128
set_param P_NMP_MAX_SEQ_LEN 2048
"$ROOT/scripts/sync_project_sources.sh" >/dev/null

echo
echo "=============================================================="
echo " collecting everything into doc/nmp/results.csv"
echo "=============================================================="
python3 "$ROOT/scripts/parse_sim_log.py" "$CSV" "$LOGS"/*.log
echo " end $(date +%H:%M:%S)"
