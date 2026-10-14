# Vectorless power estimate of routed (or placed) checkpoints.
#
#   mkdir -p build/power && cd build/power
#   vivado -mode batch -source ../../scripts/power_nmp_ooc.tcl -tclargs [RUN | FILE.dcp] ...
#
# RUN is a directory under build/ holding route_<T>.dcp, with T from the
# environment variable NMP_POWER_T (default 2.2). An argument ending in .dcp is
# opened as it is. With no arguments: nmp_impl, nmp_impl_mxint8_postshift and
# nmp_impl_mxint8_preshift.
#
# For every checkpoint and every default toggle rate in RATES, with the resets
# held inactive, it writes into the current directory:
#   <name>_tr<rate>.rpt    report_power, hierarchy down to depth 4
#   <name>_tr<rate>.rpx    the same report, for the Vivado GUI
#
# The clock is the one stored in the checkpoint (period T for the out-of-context
# runs, create_clock on clock_i). Dynamic power scales with the clock frequency
# and the toggle rate is per cycle, so the dynamic energy per cycle is
# P_dynamic / f_clock whatever frequency the design actually closes at.

set root  [file normalize [file join [file dirname [info script]] ..]]
set T     [expr {[info exists ::env(NMP_POWER_T)] ? $::env(NMP_POWER_T) : "2.2"}]
set RATES {12.5 25}
set out   [pwd]

set items $argv
if { [llength $items] == 0 } {
    set items {nmp_impl nmp_impl_mxint8_postshift nmp_impl_mxint8_preshift}
}

set n_ok 0
foreach it $items {
    if { [string match *.dcp $it] } {
        set dcp  [file normalize $it]
        set name [file rootname [file tail $dcp]]
    } else {
        set dcp  [file join $root build $it route_$T.dcp]
        set name ${it}_$T
    }
    if { ![file exists $dcp] } {
        puts "!!! not found: $dcp (skipped)"
        continue
    }
    puts ">>> $name: $dcp"
    if { [catch {open_checkpoint $dcp} err] } {
        puts "!!! cannot open $dcp: $err"
        continue
    }
    foreach r $RATES {
        catch {reset_switching_activity -all}
        set_switching_activity -default_toggle_rate $r -default_static_probability 0.5
        set_switching_activity -deassert_resets
        report_power -hierarchical_depth 4 \
                     -file [file join $out ${name}_tr${r}.rpt] \
                     -rpx  [file join $out ${name}_tr${r}.rpx]
        puts "    toggle rate $r %: ${name}_tr${r}.rpt"
    }
    close_design
    incr n_ok
}
puts "power reports written for $n_ok of [llength $items] checkpoints in $out"
if { $n_ok < [llength $items] } { exit 1 }
