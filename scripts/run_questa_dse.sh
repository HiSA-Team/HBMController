#!/usr/bin/env bash
# Calibration runs for the DSE model: nmp_head_engine_tb on the real controller
# in Questa, for the two element formats and a list of context lengths.
#
#   scripts/run_questa_dse.sh [options]
#
#   --dtype D      fp16 | mxint8 | both          (default both)
#   --s "LIST"     context lengths               (default "256 1024 2048 8192")
#   --seed N       default 1
#   --dist D       normal | wide | extreme       (default normal)
#   --readback     also read the whole memory back and check it (slower)
#   --debug        compile with +define+DEBUG: same cycles, huge log, much slower
#   --dry          build the compile script and print the plan, run nothing
#
# What it does, per format:
#   1. copies src/ over the project copies (scripts/sync_project_sources.sh),
#      for the controller sources the Vivado project compiles;
#   2. writes .compile_dse_<format>.do next to the Vivado-generated
#      nmp_head_engine_tb_compile.do: the same controller, IP and library
#      commands, but every NMP source and the testbench are compiled straight
#      from src/ (so the project does not need to contain the new files), with
#      +define+NMP_DTYPE_MXINT8 for mxint8;
#   3. compiles and elaborates once, then for every S: vectors
#      (utils/nmp_gen_vectors.py --dtype ...), simulation in batch, log.
#
# Output:
#   doc/nmp/logs/sim_dse_<format>_d<d>_S<S>_<dist>_seed<N>.log   one per run
#   doc/nmp/dse_calibration.csv                                  one row per run
#                                                                (rerunning a point replaces its row)
#
# Examples:
#   scripts/run_questa_dse.sh                          the whole calibration, overnight
#   scripts/run_questa_dse.sh --dtype mxint8 --s 256 --readback
#   scripts/run_questa_dse.sh --dry
set -Eeuo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
QDIR="$ROOT/build/HBMController/HBMController.sim/sim_1/behav/questa"
SRCS="$ROOT/build/HBMController/HBMController.srcs"
LOGDIR="$ROOT/doc/nmp/logs"
CSV="$ROOT/doc/nmp/dse_calibration.csv"
bin_path="/home/manuel/QuestaSimInstallation/questasim/linux_x86_64/"

DTYPES="fp16 mxint8"; SLIST="256 1024 2048 8192"; SEED=1; DIST="normal"
READBACK=0; DEBUG=0; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dtype)    [ "$2" = both ] && DTYPES="fp16 mxint8" || DTYPES="$2"; shift 2 ;;
    --s)        SLIST="$2"; shift 2 ;;
    --seed)     SEED="$2"; shift 2 ;;
    --dist)     DIST="$2"; shift 2 ;;
    --readback) READBACK=1; shift ;;
    --debug)    DEBUG=1; shift ;;
    --dry)      DRY=1; shift ;;
    -h|--help)  sed -n '2,35p' "$0"; exit 0 ;;
    *)          echo "unknown option $1 (see --help)"; exit 1 ;;
  esac
done
for dt in $DTYPES; do
  case "$dt" in fp16|mxint8) ;; *) echo "--dtype must be fp16, mxint8 or both"; exit 1 ;; esac
done

ORIG_DO="$QDIR/nmp_head_engine_tb_compile.do"
[ -d "$QDIR" ]     || { echo "simulation directory not found: $QDIR"; exit 1; }
[ -f "$ORIG_DO" ]  || { echo "not found: $ORIG_DO (export the simulation from Vivado once)"; exit 1; }

########## checks: arbiter mode, head geometry, S bound ##########
HDR="$ROOT/src/rtl/nmp_accelerator/nmp_accelerator.svh"
getp () { grep -hE "^localparam[[:space:]]+$2[[:space:]]*=" "$1" | head -1 | sed 's/.*= *\([0-9]\+\).*/\1/'; }
CAS=$(getp "$ROOT/src/rtl/include/hbm_controller.svh" P_CAS_SKIP_EMPTY_ROUND)
D=$(getp "$HDR" P_NMP_D_HEAD)
MAXS=$(getp "$HDR" P_NMP_MAX_SEQ_LEN)
[ "$CAS" = "1" ] || { echo "!!! P_CAS_SKIP_EMPTY_ROUND = $CAS in src/: the calibration is meant for mode B (1)"; exit 1; }
for s in $SLIST; do
  [ "$s" -le "$MAXS" ] || { echo "!!! S=$s exceeds P_NMP_MAX_SEQ_LEN=$MAXS in src/"; exit 1; }
done

echo "=============================================================="
echo " DSE calibration: formats [$DTYPES]  S [$SLIST]  d=$D  seed=$SEED  dist=$DIST"
echo " readback=$READBACK  debug=$DEBUG  (CAS arbiter mode B, P_NMP_MAX_SEQ_LEN=$MAXS)"
echo "=============================================================="

########## the compile script, per format ##########
NMP_SRC=(nmp_address_generator nmp_exp2 nmp_score_scaler nmp_lane_array nmp_lane_array_mxint8 nmp_lane_array_mxint8_preshift
         nmp_scale_buffer_mxint8 nmp_token_table nmp_output_acc nmp_head_engine)

make_do () {    # make_do FORMAT OUTFILE
  local dt=$1 out=$2 defs="+define+ADDRESS_MAPPING_1=1"
  [ "$DEBUG" = "1" ]   && defs="$defs +define+DEBUG=1"
  [ "$dt" = "mxint8" ] && defs="$defs +define+NMP_DTYPE_MXINT8"
  {
    # Vivado commands, minus the NMP sources and the testbench of the project,
    # and with +define+DEBUG only when asked
    sed -e '/imports\/nmp_accelerator\/.*\.sv" \\$/d' \
        -e '/sim_1\/imports\/sim\/nmp_head_engine_tb\.sv" \\$/d' \
        -e '/^# compile glbl module/,$d' \
        "$ORIG_DO" | { if [ "$DEBUG" = "1" ]; then cat; else sed 's/+define+DEBUG=1//g'; fi; }
    echo "# NMP sources and testbench, from src/ ($dt)"
    echo "vlog -64 -mfcu +notimingchecks -sv -L hbm_v1_0_16 -work xil_defaultlib $defs \"+incdir+$ROOT/src/rtl/include\" \"+incdir+$ROOT/src/rtl/nmp_accelerator\" \\"
    for f in "${NMP_SRC[@]}"; do
      echo "\"$ROOT/src/rtl/nmp_accelerator/$f.sv\" \\"
    done
    echo "\"$ROOT/src/sim/nmp_head_engine_tb.sv\""
    echo
    echo "# compile glbl module"
    echo "vlog -work xil_defaultlib \"glbl.v\""
  } > "$out"
}

for dt in $DTYPES; do make_do "$dt" "$QDIR/.compile_dse_$dt.do"; done

if [ "$DRY" = "1" ]; then
  echo
  for dt in $DTYPES; do
    echo "compile script: $QDIR/.compile_dse_$dt.do"
    for s in $SLIST; do echo "  would run: $dt  S=$s"; done
  done
  echo "(dry run: nothing compiled or simulated)"
  exit 0
fi

echo
echo ">>> syncing src/ into the project copies (controller sources)"
"$ROOT/scripts/sync_project_sources.sh" | tail -3

mkdir -p "$LOGDIR"
cd "$QDIR"
for dt in $DTYPES; do
  echo
  echo "################  $dt: compile + elaborate  ################"
  date +"    start %H:%M:%S"
  source ".compile_dse_$dt.do" > "compile_dse_$dt.log" 2>&1 || { echo "!!! compile failed, see $QDIR/compile_dse_$dt.log"; tail -20 "compile_dse_$dt.log"; exit 1; }
  ./elaborate.sh > "elaborate_dse_$dt.log" 2>&1           || { echo "!!! elaboration failed, see $QDIR/elaborate_dse_$dt.log"; tail -20 "elaborate_dse_$dt.log"; exit 1; }
  date +"    end   %H:%M:%S"
  echo "unknown" > .last_compile_mode            # run_questa_point.sh must recompile after this

  for s in $SLIST; do
    echo
    echo "################  $dt  S=$s  ################"
    python3 "$ROOT/utils/nmp_gen_vectors.py" --dtype "$dt" --seq-len "$s" --seed "$SEED" \
            --dist "$DIST" --d-head "$D" --out-dir "$QDIR" | grep -E "error of o|max score" || true
    PLUS="+skip_readback"; [ "$READBACK" = "1" ] && PLUS=""
    cat > .run_dse.do <<EOF
vsim $PLUS +notimingchecks -onfinish stop -lib xil_defaultlib nmp_head_engine_tb_opt
set NumericStdNoWarnings 1
set StdArithNoWarnings 1
run -all
quit -f
EOF
    date +"    start %H:%M:%S"
    "$bin_path/vsim" -64 -c -do "do {.run_dse.do}" -l simulate.log > /dev/null 2>&1 || true
    date +"    end   %H:%M:%S"
    TAG="dse_${dt}_d${D}_S${s}_${DIST}_seed${SEED}"
    [ "$READBACK" = "1" ] && TAG="${TAG}_readback"
    [ "$DEBUG" = "1" ]    && TAG="${TAG}_debug"
    cp simulate.log "$LOGDIR/sim_${TAG}.log"
    grep -E "^# \[TB STAT\] cycles:|^# \[TB CHECK\] (scores|engine beats)|^# \[TB SUMMARY\]" simulate.log || \
      echo " !!! no summary in the log: see doc/nmp/logs/sim_${TAG}.log"
  done
done

########## one CSV row per log ##########
python3 - "$CSV" "$LOGDIR" <<'PYEOF'
import csv, glob, os, re, sys
out, logdir = sys.argv[1], sys.argv[2]
F = ["run", "dtype", "d", "S", "dist", "seed", "readback", "debug",
     "cyc_pass_k", "cyc_softmax", "cyc_pass_v", "cyc_total",
     "data_beats", "engine_beats", "scale_beats", "dropped", "lane_not_ready", "starved",
     "max_rel_err", "result"]
NAME = re.compile(r"sim_dse_(?P<dtype>fp16|mxint8)_d(?P<d>\d+)_S(?P<S>\d+)_(?P<dist>\w+?)_seed(?P<seed>\d+)"
                  r"(?P<rb>_readback)?(?P<dbg>_debug)?\.log$")
rows = {}
if os.path.exists(out):
    with open(out) as f:
        rows = {r["run"]: r for r in csv.DictReader(f)}
for p in sorted(glob.glob(os.path.join(logdir, "sim_dse_*.log"))):
    m = NAME.search(os.path.basename(p))
    if not m:
        continue
    t = open(p, errors="replace").read()
    r = {k: "" for k in F}
    g = m.groupdict()
    r.update(run=os.path.basename(p), dtype=g["dtype"], d=g["d"], S=g["S"], dist=g["dist"],
             seed=g["seed"], readback="1" if g["rb"] else "0", debug="1" if g["dbg"] else "0")
    c = re.search(r"cycles: pass K (\d+), softmax (\d+), pass V (\d+), total (\d+)", t)
    if c:
        r.update(cyc_pass_k=c.group(1), cyc_softmax=c.group(2), cyc_pass_v=c.group(3), cyc_total=c.group(4))
    b = re.search(r"beats consumed (\d+), dropped (\d+), credit stalls \d+, "
                  r"cycles with a lane not ready (\d+), starved pass cycles (\d+)", t)
    if b:
        r.update(data_beats=b.group(1), dropped=b.group(2), lane_not_ready=b.group(3), starved=b.group(4))
    e = re.search(r"engine beats: (\d+) returned", t)
    if e:
        r["engine_beats"] = e.group(1)
        if r["data_beats"]:
            r["scale_beats"] = str(int(e.group(1)) - int(r["data_beats"]))
    m2 = re.search(r"max rel err ([\d.e+-]+)", t)
    r["max_rel_err"] = m2.group(1) if m2 else ""
    m3 = re.search(r"RESULT: (\w+)", t)
    r["result"] = m3.group(1) if m3 else "NO-SUMMARY"
    rows[r["run"]] = r
with open(out, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=F)
    w.writeheader()
    for k in sorted(rows, key=lambda k: (rows[k]["dtype"], int(rows[k]["S"] or 0), k)):
        w.writerow(rows[k])
print(f"{len(rows)} rows in {out}")
PYEOF

echo
echo "=============================================================="
echo " done $(date +%H:%M:%S). Logs in doc/nmp/logs/sim_dse_*, table in doc/nmp/dse_calibration.csv"
echo "=============================================================="
