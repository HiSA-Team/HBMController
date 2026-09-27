#!/usr/bin/env bash
# Runs ONE point of the Questa campaign: vectors + (re)compilation + sim +
# a log saved under a name that says what it was.
#
#   scripts/run_questa_point.sh <S> [options]
#
#   <S>              context length: 256 | 512 | 1024 | 2048
#   --mode A|B       which CAS arbiter you expect (default B).
#                    A = P_CAS_SKIP_EMPTY_ROUND 0 (original, predictable)
#                    B = P_CAS_SKIP_EMPTY_ROUND 1 (work-conserving)
#                    The script does NOT change it: it reads what is in the
#                    project and stops if it is not what you asked for.
#   --recompile      redo vlog+vopt (needed after every change to src/)
#   --nodebug        compile without +define+DEBUG: same cycles, but no
#                    600k lines of trace. At S=2048 it is the difference between
#                    a night and half an hour. Implies --recompile.
#   --readback       do NOT pass +skip_readback (slower, also checks the
#                    memory). By default the readback is skipped.
#   --seed N         default 1
#   --dist D         normal | wide | extreme, default normal
#
# Examples:
#   scripts/run_questa_point.sh 2048 --recompile --nodebug
#   scripts/run_questa_point.sh 1024
set -Eeuo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
QDIR="$ROOT/build/HBMController/HBMController.sim/sim_1/behav/questa"
LOGDIR="$ROOT/doc/nmp/logs"
SRCS="$ROOT/build/HBMController/HBMController.srcs"

S=""; MODE="B"; RECOMPILE=0; NODEBUG=0; SKIPRB=1; SEED=1; DIST="normal"; DHEAD=""
while [ $# -gt 0 ]; do
  case "$1" in
    --mode)      MODE="$2"; shift 2 ;;
    --recompile) RECOMPILE=1; shift ;;
    --nodebug)   NODEBUG=1; RECOMPILE=1; shift ;;
    --readback)  SKIPRB=0; shift ;;
    --seed)      SEED="$2"; shift 2 ;;
    --dist)      DIST="$2"; shift 2 ;;
    --d-head)    DHEAD="$2"; shift 2 ;;
    -h|--help)   sed -n '2,30p' "$0"; exit 0 ;;
    *)           S="$1"; shift ;;
  esac
done
[ -n "$S" ] || { echo "missing S. usage: $0 <S> [options]"; exit 1; }
[ -d "$QDIR" ] || { echo "simulation directory not found: $QDIR"; exit 1; }

echo "=============================================================="
echo " point: S=$S  mode=$MODE  seed=$SEED  dist=$DIST"
echo "=============================================================="

########## 1. are the project copies in sync with src/? ##########
echo
echo ">>> [1/5] checking src/ <-> project sync"
"$ROOT/scripts/sync_project_sources.sh" -n | tail -4

########## 2. is the arbiter mode the one you asked for? ##########
HAVE=$(grep -h "P_CAS_SKIP_EMPTY_ROUND *=" "$SRCS/sources_1/hbm_controller.svh" | sed 's/.*= *\([01]\).*/\1/')
case "$MODE" in
  A) WANT=0 ;;
  B) WANT=1 ;;
  *) echo "--mode must be A or B"; exit 1 ;;
esac
if [ "$HAVE" != "$WANT" ]; then
  echo
  echo "!!! STOP. You asked for mode $MODE (P_CAS_SKIP_EMPTY_ROUND = $WANT)"
  echo "    but the project has $HAVE."
  echo "    To change it:"
  echo "      1. edit P_CAS_SKIP_EMPTY_ROUND in src/rtl/include/hbm_controller.svh"
  echo "      2. scripts/sync_project_sources.sh"
  echo "      3. rerun this command adding --recompile"
  exit 1
fi
echo ">>> [2/5] CAS arbiter: P_CAS_SKIP_EMPTY_ROUND = $HAVE  (mode $MODE)  OK"

########## 2b. is the head geometry the one you asked for? ##########
HAVE_D=$(grep -hE "^localparam[[:space:]]+P_NMP_D_HEAD[[:space:]]*=" \
         "$SRCS/sources_1/imports/nmp_accelerator/nmp_accelerator.svh" \
         | head -1 | sed 's/.*= *\([0-9]\+\).*/\1/')
[ -n "$DHEAD" ] || DHEAD="$HAVE_D"
if [ "$HAVE_D" != "$DHEAD" ]; then
  echo
  echo "!!! STOP. You asked for d=$DHEAD but the project has P_NMP_D_HEAD=$HAVE_D."
  echo "    Change P_NMP_D_HEAD (and P_NMP_MAX_SEQ_LEN, see below) in"
  echo "    src/rtl/nmp_accelerator/nmp_accelerator.svh, then:"
  echo "      scripts/sync_project_sources.sh && rerun with --recompile"
  echo
  echo "    d must be a power of two. S is bounded only by"
  echo "    P_NMP_MAX_SEQ_LEN (score buffer) and by the channel capacity,"
  echo "    2*S*(d/16) <= 2^24. The request id no longer bounds S (17/09)."
  echo ""
  echo "    This flag does NOT change d: it only checks it."
  echo "    scripts/sweep_questa.sh sets it, doing set + sync + run."
  exit 1
fi
HAVE_MAXS=$(grep -hE "^localparam[[:space:]]+P_NMP_MAX_SEQ_LEN[[:space:]]*=" \
            "$SRCS/sources_1/imports/nmp_accelerator/nmp_accelerator.svh" \
            | head -1 | sed 's/.*= *\([0-9]\+\).*/\1/')
if [ "$S" -gt "$HAVE_MAXS" ]; then
  echo "!!! STOP. S=$S exceeds P_NMP_MAX_SEQ_LEN=$HAVE_MAXS in the project."; exit 1
fi
HAVE_SKEW=$(grep -hE "^localparam[[:space:]]+P_NMP_ROW_SKEW[[:space:]]*=" \
            "$SRCS/sources_1/imports/nmp_accelerator/nmp_accelerator.svh" \
            | head -1 | sed 's/.*= *\([0-9]\+\).*/\1/')
[ -n "$HAVE_SKEW" ] || HAVE_SKEW=0
echo ">>> [2b/5] geometry: d=$HAVE_D, P_NMP_MAX_SEQ_LEN=$HAVE_MAXS, P_NMP_ROW_SKEW=$HAVE_SKEW  OK"

########## 3. vectors ##########
echo
echo ">>> [3/5] generating vectors in $QDIR"
python3 "$ROOT/utils/nmp_gen_vectors.py" --seq-len "$S" --seed "$SEED" --dist "$DIST" --d-head "$DHEAD" --out-dir "$QDIR"
echo "    seq_len written: $(cat "$QDIR/nmp_seq_len.hex")"

########## 4. compilation ##########
cd "$QDIR"
MARK=".last_compile_mode"
WANT_MARK="debug=$((1-NODEBUG))"
[ -f "$MARK" ] && [ "$(cat $MARK)" != "$WANT_MARK" ] && RECOMPILE=1
[ -f "$MARK" ] || RECOMPILE=1

if [ "$RECOMPILE" = "1" ]; then
  echo
  echo ">>> [4/5] recompiling (nodebug=$NODEBUG). Takes a few minutes."
  if [ "$NODEBUG" = "1" ]; then
    sed 's/+define+DEBUG=1//g' nmp_head_engine_tb_compile.do > .compile_nodebug.do
    bin_path="/home/manuel/QuestaSimInstallation/questasim/linux_x86_64/"
    source .compile_nodebug.do 2>&1 | tee compile.log | tail -3
  else
    ./compile.sh 2>&1 | tail -3
  fi
  ./elaborate.sh 2>&1 | tail -3
  echo "$WANT_MARK" > "$MARK"
else
  echo
  echo ">>> [4/5] no recompilation (use --recompile if you touched src/)"
fi

########## 5. simulation ##########
PLUS=""
[ "$SKIPRB" = "1" ] && PLUS="+skip_readback"
cat > .run_point.do <<EOF
vsim $PLUS +notimingchecks -onfinish stop -lib xil_defaultlib nmp_head_engine_tb_opt
set NumericStdNoWarnings 1
set StdArithNoWarnings 1
run -all
quit -f
EOF

echo
echo ">>> [5/5] simulating (batch, no waves: the 72 MB .wlf is not needed)"
date +"    start %H:%M:%S"
bin_path="/home/manuel/QuestaSimInstallation/questasim/linux_x86_64/"
"$bin_path/vsim" -64 -c -do "do {.run_point.do}" -l simulate.log > /dev/null 2>&1 || true
date +"    end   %H:%M:%S"

########## save and summary ##########
mkdir -p "$LOGDIR"
TAG="d${DHEAD}_S${S}_modo${MODE}_skew${HAVE_SKEW}_${DIST}_seed${SEED}"
[ "$SKIPRB" = "0" ] && TAG="${TAG}_conreadback"
[ "$NODEBUG" = "1" ] && TAG="${TAG}_nodebug"
cp simulate.log "$LOGDIR/sim_${TAG}.log"

echo
echo "=============================================================="
echo " log saved to doc/nmp/logs/sim_${TAG}.log"
echo "=============================================================="
grep -E "^# \[TB STAT\]|^# \[TB SUMMARY\]|^# \[TB CHECK\] o~/l|^# \[TB\] readback|^# \[ NMP TABLE \]" simulate.log || \
  echo " !!! no [TB STAT] lines in the log: check simulate.log, the sim did not reach the end"
echo
