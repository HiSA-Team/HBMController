#!/usr/bin/env bash
# Two engines on two channels of the real controller in Questa:
# nmp_multi_channel_tb (fp16), one simulation per mode and context length.
#
#   scripts/run_questa_multich.sh [options]
#
#   --s "LIST"      context lengths                    (default "1024")
#   --modes "LIST"  solo | indep | split               (default "solo indep split")
#   --seed N        default 1
#   --dry           write the compile/elaborate scripts and print the plan, run nothing
#
# Modes (see the header of src/sim/nmp_multi_channel_tb.sv):
#   solo    channel 0 only: the reference for the other two, same testbench
#   indep   one complete head per channel: the two totals must be equal
#   split   one head striped over the two channels, merged in the testbench
#
# What it does:
#   1. copies src/ over the project copies (scripts/sync_project_sources.sh);
#   2. writes .compile_mc.do next to the Vivado-generated nmp_head_engine_tb_compile.do:
#      the same controller, IP and library commands, with every NMP source and
#      the multi-channel testbench compiled from src/ (fp16);
#   3. writes .elaborate_mc.do from nmp_head_engine_tb_elaborate.do with the top
#      renamed to nmp_multi_channel_tb, compiles and elaborates once;
#   4. per S: vectors (utils/nmp_gen_vectors.py --dtype fp16), one run per mode.
#
# Output:
#   doc/nmp/logs/sim_mc_<mode>_d<d>_S<S>_seed<N>.log    one per run
#   doc/nmp/multich.csv                                 one row per channel per run
#
# Limits of the testbench: split needs S divisible by 4; the V region starts at
# block 65536, so S * d / 16 <= 65536 (S <= 8192 at d = 128).
set -Eeuo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
QDIR="$ROOT/build/HBMController/HBMController.sim/sim_1/behav/questa"
LOGDIR="$ROOT/doc/nmp/logs"
CSV="$ROOT/doc/nmp/multich.csv"
bin_path="/home/manuel/QuestaSimInstallation/questasim/linux_x86_64/"

SLIST="1024"; MODES="solo indep split"; SEED=1; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --s)       SLIST="$2"; shift 2 ;;
    --modes)   MODES="$2"; shift 2 ;;
    --seed)    SEED="$2"; shift 2 ;;
    --dry)     DRY=1; shift ;;
    -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
    *)         echo "unknown option $1 (see --help)"; exit 1 ;;
  esac
done
for m in $MODES; do
  case "$m" in solo|indep|split) ;; *) echo "--modes takes solo, indep, split"; exit 1 ;; esac
done

ORIG_DO="$QDIR/nmp_head_engine_tb_compile.do"
ORIG_EL="$QDIR/nmp_head_engine_tb_elaborate.do"
[ -d "$QDIR" ]    || { echo "simulation directory not found: $QDIR"; exit 1; }
[ -f "$ORIG_DO" ] || { echo "not found: $ORIG_DO (export the simulation from Vivado once)"; exit 1; }
[ -f "$ORIG_EL" ] || { echo "not found: $ORIG_EL (export the simulation from Vivado once)"; exit 1; }

########## checks: arbiter mode, head geometry, S bounds ##########
HDR="$ROOT/src/rtl/nmp_accelerator/nmp_accelerator.svh"
getp () { grep -hE "^localparam[[:space:]]+$2[[:space:]]*=" "$1" | head -1 | sed 's/.*= *\([0-9]\+\).*/\1/'; }
CAS=$(getp "$ROOT/src/rtl/include/hbm_controller.svh" P_CAS_SKIP_EMPTY_ROUND)
D=$(getp "$HDR" P_NMP_D_HEAD)
MAXS=$(getp "$HDR" P_NMP_MAX_SEQ_LEN)
[ "$CAS" = "1" ] || { echo "!!! P_CAS_SKIP_EMPTY_ROUND = $CAS in src/: these runs are meant for mode B (1)"; exit 1; }
for s in $SLIST; do
  [ "$s" -le "$MAXS" ]               || { echo "!!! S=$s exceeds P_NMP_MAX_SEQ_LEN=$MAXS"; exit 1; }
  [ $(( s * D / 16 )) -le 65536 ]    || { echo "!!! S=$s at d=$D overflows the K region of the testbench (S*d/16 > 65536)"; exit 1; }
  case " $MODES " in *" split "*) [ $(( s % 4 )) -eq 0 ] || { echo "!!! split needs S divisible by 4, got $s"; exit 1; } ;; esac
done

echo "=============================================================="
echo " multi-channel runs: modes [$MODES]  S [$SLIST]  d=$D  seed=$SEED  fp16, CAS mode B"
echo "=============================================================="

########## compile and elaborate scripts ##########
NMP_SRC=(nmp_address_generator nmp_exp2 nmp_score_scaler nmp_lane_array nmp_lane_array_mxint8
         nmp_lane_array_mxint8_preshift nmp_scale_buffer_mxint8 nmp_token_table nmp_output_acc
         nmp_head_engine)
{
  # Vivado commands, minus the NMP sources and the testbench of the project, without +define+DEBUG
  sed -e '/imports\/nmp_accelerator\/.*\.sv" \\$/d' \
      -e '/sim_1\/imports\/sim\/nmp_head_engine_tb\.sv" \\$/d' \
      -e '/^# compile glbl module/,$d' \
      "$ORIG_DO" | sed 's/+define+DEBUG=1//g'
  echo "# NMP sources and the multi-channel testbench, from src/ (fp16)"
  echo "vlog -64 -mfcu +notimingchecks -sv -L hbm_v1_0_16 -work xil_defaultlib +define+ADDRESS_MAPPING_1=1 \"+incdir+$ROOT/src/rtl/include\" \"+incdir+$ROOT/src/rtl/nmp_accelerator\" \\"
  for f in "${NMP_SRC[@]}"; do
    echo "\"$ROOT/src/rtl/nmp_accelerator/$f.sv\" \\"
  done
  echo "\"$ROOT/src/sim/nmp_multi_channel_tb.sv\""
  echo
  echo "# compile glbl module"
  echo "vlog -work xil_defaultlib \"glbl.v\""
} > "$QDIR/.compile_mc.do"
sed 's/nmp_head_engine_tb/nmp_multi_channel_tb/g' "$ORIG_EL" > "$QDIR/.elaborate_mc.do"

if [ "$DRY" = "1" ]; then
  echo
  echo "compile script:   $QDIR/.compile_mc.do"
  echo "elaborate script: $QDIR/.elaborate_mc.do"
  grep -E "^vopt" "$QDIR/.elaborate_mc.do" || true
  for s in $SLIST; do for m in $MODES; do echo "  would run: mode=$m  S=$s"; done; done
  echo "(dry run: nothing compiled or simulated)"
  exit 0
fi

echo
echo ">>> syncing src/ into the project copies (controller sources)"
"$ROOT/scripts/sync_project_sources.sh" | tail -3

mkdir -p "$LOGDIR"
cd "$QDIR"
echo
echo "################  compile + elaborate  ################"
date +"    start %H:%M:%S"
source ".compile_mc.do"   > "compile_mc.log" 2>&1   || { echo "!!! compile failed, see $QDIR/compile_mc.log"; tail -20 "compile_mc.log"; exit 1; }
source ".elaborate_mc.do" > "elaborate_mc.log" 2>&1 || { echo "!!! elaboration failed, see $QDIR/elaborate_mc.log"; tail -20 "elaborate_mc.log"; exit 1; }
date +"    end   %H:%M:%S"
echo "unknown" > .last_compile_mode            # run_questa_point.sh must recompile after this

for s in $SLIST; do
  python3 "$ROOT/utils/nmp_gen_vectors.py" --dtype fp16 --seq-len "$s" --seed "$SEED" \
          --d-head "$D" --out-dir "$QDIR" | grep -E "error of o|max score" || true
  for m in $MODES; do
    echo
    echo "################  mode=$m  S=$s  ################"
    cat > .run_mc.do <<EOD
vsim +mode=$m +notimingchecks -onfinish stop -lib xil_defaultlib nmp_multi_channel_tb_opt
set NumericStdNoWarnings 1
set StdArithNoWarnings 1
run -all
quit -f
EOD
    date +"    start %H:%M:%S"
    "$bin_path/vsim" -64 -c -do "do {.run_mc.do}" -l simulate_mc.log > /dev/null 2>&1 || true
    date +"    end   %H:%M:%S"
    TAG="mc_${m}_d${D}_S${s}_seed${SEED}"
    cp simulate_mc.log "$LOGDIR/sim_${TAG}.log"
    grep -E "^# \[TB STAT\] (ch[01]: pass|PAIR)|^# \[TB CHECK\] (merged|both)|^# \[TB SUMMARY\]" simulate_mc.log || \
      echo " !!! no summary in the log: see doc/nmp/logs/sim_${TAG}.log"
  done
done

########## one CSV row per channel per log ##########
python3 - "$CSV" "$LOGDIR" <<'PYEOF'
import csv, glob, os, re, sys
out, logdir = sys.argv[1], sys.argv[2]
F = ["run", "mode", "d", "S", "seed", "ch", "cyc_pass_k", "cyc_softmax", "cyc_pass_v",
     "cyc_total", "beats", "dropped", "pair_diff", "result"]
NAME = re.compile(r"sim_mc_(?P<mode>solo|indep|split)_d(?P<d>\d+)_S(?P<S>\d+)_seed(?P<seed>\d+)\.log$")
rows = {}
if os.path.exists(out):
    with open(out) as f:
        rows = {(r["run"], r["ch"]): r for r in csv.DictReader(f)}
for p in sorted(glob.glob(os.path.join(logdir, "sim_mc_*.log"))):
    m = NAME.search(os.path.basename(p))
    if not m:
        continue
    t = open(p, errors="replace").read()
    g = m.groupdict()
    res = re.search(r"RESULT: (\w+)", t)
    pair = re.search(r"PAIR: ch0 \d+ vs ch1 \d+ cycles, difference (\d+)", t)
    for c in re.finditer(r"ch(\d): pass K (\d+), softmax (\d+), pass V (\d+), total (\d+)", t):
        ch = c.group(1)
        b = re.search(r"ch%s: (\d+) beats, (\d+) dropped" % ch, t)
        rows[(os.path.basename(p), ch)] = dict(
            run=os.path.basename(p), mode=g["mode"], d=g["d"], S=g["S"], seed=g["seed"], ch=ch,
            cyc_pass_k=c.group(2), cyc_softmax=c.group(3), cyc_pass_v=c.group(4), cyc_total=c.group(5),
            beats=b.group(1) if b else "", dropped=b.group(2) if b else "",
            pair_diff=pair.group(1) if pair else "",
            result=res.group(1) if res else "NO-SUMMARY")
with open(out, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=F)
    w.writeheader()
    for k in sorted(rows, key=lambda k: (int(rows[k]["S"]), rows[k]["mode"], k)):
        w.writerow(rows[k])
print(f"{len(rows)} rows in {out}")
PYEOF

echo
echo "=============================================================="
echo " done $(date +%H:%M:%S). Logs in doc/nmp/logs/sim_mc_*, table in doc/nmp/multich.csv"
echo "=============================================================="
