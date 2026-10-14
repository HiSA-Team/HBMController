#!/usr/bin/env bash
# Unattended queue of power reports and Questa runs, one step after the other.
# Resumable: a step that ended with exit 0 leaves a marker in
# doc/nmp/logs/batch_pausa/done/ and is not run again, so after a crash or a
# reboot the same command picks up from the first step without a marker.
#
#   scripts/batch_pausa.sh [--list] [--only "STEP ..."] [--redo "STEP ..."]
#
#   --list          print the steps and which ones are done, run nothing
#   --only "..."    run only these steps (in queue order)
#   --redo "..."    delete the markers of these steps first
#
# Start it detached from the terminal and with sleep inhibited:
#   nohup systemd-inhibit --what=idle:sleep:handle-lid-switch --who=batch_pausa \
#         --why="Questa/Vivado queue" scripts/batch_pausa.sh > /dev/null 2>&1 &
# Follow it:      tail -f doc/nmp/logs/batch_pausa/batch.log
# Stop it:        touch doc/nmp/logs/batch_pausa/STOP   (stops before the next step)
#
# Steps, in queue order (wall times are rough estimates):
#   power        report_power on the three routed engines (fp16, mxint8 post/preshift)   ~30 min
#   cal4k        calibration at S = 256 and 4096, fp16 and mxint8; the first mxint8
#                run is also the Questa check of the preshift lane array               ~1 h
#   multich      two engines on two channels, fp16, S = 1024, solo / indep / split       ~30 min
#   robust       dist wide and extreme at S = 1024, seeds 2 and 3 at S = 2048, both     ~1 h
#   mx_d         d = 64, 256 at S = 1024 and d = 512, 1024 at S = 256, both formats;
#                edits P_NMP_D_HEAD in src/ and puts it back                           ~3 h
#   mx_long      mxint8 at S = 16384 and 32768                                         ~12 h
#   multich_8k   two channels, fp16, S = 8192, indep and split                         ~5 h
#   power_ctrl   report_power on the placed 16-channel controller checkpoint           ~30 min
#   fp16_long    fp16 at S = 16384 and 32768 with the current RTL                      ~20 h
#   model        doc/nmp/dse_model.py on everything                                    seconds
#
# Output: doc/nmp/logs/batch_pausa/batch.log (one line per event), <step>.out
# (everything the step printed); the runs themselves land where the called
# scripts put them (doc/nmp/logs/sim_*, dse_calibration.csv, multich.csv,
# build/power/ and a copy of the power reports in doc/nmp/power/).
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BDIR="$ROOT/doc/nmp/logs/batch_pausa"
DONE="$BDIR/done"
LOG="$BDIR/batch.log"
HDR="$ROOT/src/rtl/nmp_accelerator/nmp_accelerator.svh"
HDR_BAK="$BDIR/nmp_accelerator.svh.orig"
DSE="$ROOT/scripts/run_questa_dse.sh"
MC="$ROOT/scripts/run_questa_multich.sh"
PWR_TCL="$ROOT/scripts/power_nmp_ooc.tcl"
PWR_DIR="$ROOT/build/power"
CTRL_DCP="$ROOT/build/HBMController/HBMController.runs/impl_1/HBM_controller_fpga_top_placed.dcp"
STEPS="power cal4k multich robust mx_d mx_long multich_8k power_ctrl fp16_long model"

LIST=0; ONLY=""; REDO=""
while [ $# -gt 0 ]; do
  case "$1" in
    --list)    LIST=1; shift ;;
    --only)    ONLY="$2"; shift 2 ;;
    --redo)    REDO="$2"; shift 2 ;;
    -h|--help) sed -n '2,40p' "$0"; exit 0 ;;
    *)         echo "unknown option $1 (see --help)"; exit 1 ;;
  esac
done
for st in $ONLY $REDO; do
  case " $STEPS " in *" $st "*) ;; *) echo "unknown step $st (steps: $STEPS)"; exit 1 ;; esac
done

mkdir -p "$DONE"
log () { echo "[$(date '+%a %d/%m %H:%M:%S')] $*" | tee -a "$LOG"; }

if [ "$LIST" = "1" ]; then
  for st in $STEPS; do
    if [ -f "$DONE/$st" ]; then echo "  done     $st  ($(cat "$DONE/$st"))"; else echo "  pending  $st"; fi
  done
  exit 0
fi
for st in $REDO; do rm -f "$DONE/$st"; done

########## P_NMP_D_HEAD: mx_d edits it, every exit puts it back ##########
getd () { grep -hE "^localparam[[:space:]]+P_NMP_D_HEAD[[:space:]]*=" "$HDR" | head -1 | sed 's/.*= *\([0-9]\+\).*/\1/'; }
set_d () {
  sed -i "s/^\(localparam[[:space:]]\+P_NMP_D_HEAD[[:space:]]*=[[:space:]]*\)[0-9]\+;/\1$1;/" "$HDR"
  [ "$(getd)" = "$1" ] || { echo "!!! could not set P_NMP_D_HEAD=$1"; return 1; }
}
restore_header () {
  if [ -f "$HDR_BAK" ]; then
    cp "$HDR_BAK" "$HDR" && rm -f "$HDR_BAK" && log "header restored from the backup, P_NMP_D_HEAD = $(getd)"
  fi
}
trap restore_header EXIT
trap 'log "interrupted"; exit 130' INT TERM

########## steps ##########
need_vivado () { command -v vivado >/dev/null || { echo "!!! vivado is not in PATH (source settings64.sh before starting the batch)"; return 1; }; }

step_power () {
  need_vivado || return 1
  mkdir -p "$PWR_DIR" "$ROOT/doc/nmp/power" && cd "$PWR_DIR" || return 1
  vivado -mode batch -nojournal -log power_engines.log -source "$PWR_TCL" \
         -tclargs nmp_impl nmp_impl_mxint8_postshift nmp_impl_mxint8_preshift
  local rc=$?
  cp -f nmp_impl*_tr*.rpt "$ROOT/doc/nmp/power/" 2>/dev/null
  return $rc
}
step_cal4k ()   { "$DSE" --dtype both --s "256 4096"; }
step_multich () { "$MC" --s 1024 --modes "solo indep split"; }
step_robust () {
  local rc=0 dist seed
  for dist in wide extreme; do "$DSE" --dtype both --s 1024 --dist "$dist" || rc=1; done
  for seed in 2 3;          do "$DSE" --dtype both --s 2048 --seed "$seed" || rc=1; done
  return $rc
}
step_mx_d () {
  local rc=0 pt d s
  [ "$(getd)" = "128" ] || { echo "!!! P_NMP_D_HEAD is $(getd), expected 128: not touching it"; return 1; }
  cp "$HDR" "$HDR_BAK" || return 1
  for pt in 64:1024 256:1024 512:256 1024:256; do
    d=${pt%%:*}; s=${pt##*:}
    set_d "$d" || { rc=1; break; }
    echo ">>> P_NMP_D_HEAD = $d, S = $s"
    "$DSE" --dtype both --s "$s" || rc=1
  done
  cp "$HDR_BAK" "$HDR" && rm -f "$HDR_BAK"
  [ "$(getd)" = "128" ] || { echo "!!! P_NMP_D_HEAD is $(getd) after mx_d"; rc=1; }
  "$ROOT/scripts/sync_project_sources.sh" > /dev/null || rc=1
  return $rc
}
step_mx_long ()    { "$DSE" --dtype mxint8 --s "16384 32768"; }
step_multich_8k () { "$MC" --s 8192 --modes "indep split"; }
step_power_ctrl () {
  need_vivado || return 1
  [ -f "$CTRL_DCP" ] || { echo "!!! not found: $CTRL_DCP"; return 1; }
  mkdir -p "$PWR_DIR" "$ROOT/doc/nmp/power" && cd "$PWR_DIR" || return 1
  vivado -mode batch -nojournal -log power_controller.log -source "$PWR_TCL" -tclargs "$CTRL_DCP"
  local rc=$?
  cp -f HBM_controller_fpga_top_placed_tr*.rpt "$ROOT/doc/nmp/power/" 2>/dev/null
  return $rc
}
step_fp16_long ()  { "$DSE" --dtype fp16 --s "16384 32768"; }
step_model ()      { python3 "$ROOT/doc/nmp/dse_model.py"; }

########## queue ##########
restore_header                       # a backup left by an interrupted run goes back first
log "=== batch start on $(uname -n), git $(git -C "$ROOT" --no-optional-locks rev-parse --short HEAD 2>/dev/null), P_NMP_D_HEAD = $(getd)"
for st in $STEPS; do
  if [ -n "$ONLY" ]; then case " $ONLY " in *" $st "*) ;; *) continue ;; esac; fi
  if [ -f "$BDIR/STOP" ]; then log "STOP file found: stopping before $st (delete $BDIR/STOP to go on)"; break; fi
  if [ -f "$DONE/$st" ]; then log "skip  $st (done $(cat "$DONE/$st"))"; continue; fi
  log "start $st"
  ( cd "$ROOT" && "step_$st" ) > "$BDIR/$st.out" 2>&1
  rc=$?
  npass=$(grep -c "RESULT: PASS" "$BDIR/$st.out")
  nfail=$(grep -cE "RESULT: FAIL|no summary in the log|TIMEOUT" "$BDIR/$st.out")
  log "end   $st  exit $rc  sim PASS $npass  FAIL/no-summary $nfail"
  [ "$rc" -eq 0 ] && date '+%F %T' > "$DONE/$st"
done
log "=== batch end, P_NMP_D_HEAD = $(getd)"
