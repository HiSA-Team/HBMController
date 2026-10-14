# -----------------------------------------------------------------------------
# Out-of-context IMPLEMENTATION (synth + place + route) of the NMP accelerator,
# plus the timing diagnostics that synth_nmp_ooc.tcl does not produce.
#
#   vivado -mode batch -source scripts/impl_nmp_ooc.tcl -tclargs [diag] [period]
#
#   diag    stop after synthesis (fast, ~10 min): only the diagnostics below
#   period  clock period in ns, default 2.2 (450 MHz, the DFI clock)
#
# What it adds over the synthesis-only script:
#   - a histogram of FAILING ENDPOINTS PER MODULE, which is what tells you
#     where to pipeline (the 10-worst-paths report shows one source only);
#   - the logic-level distribution of the failing paths;
#   - 100 worst paths with unique endpoints (not 100 bits of the same bus);
#   - and, without 'diag', the post-route numbers, which are the ones a
#     reviewer accepts for "closes at 450 MHz".
#
# Reports land in build/nmp_impl/ :
#   synth_timing_<T>.rpt, synth_fail_by_module_<T>.txt, synth_paths_<T>.rpt,
#   synth_loglevels_<T>.rpt, and the same with prefix route_ after routing,
#   plus util_route_<T>.rpt and the checkpoint route_<T>.dcp.
#
# Same sources, same part logic and same clock constraint as synth_nmp_ooc.tcl.
#
# Element format: fp16 by default; NMP_DTYPE=mxint8 in the environment builds
# the MXINT8 engine (define NMP_DTYPE_MXINT8) and writes to build/nmp_impl_mxint8/.
#   NMP_DTYPE=mxint8 vivado -mode batch -source scripts/impl_nmp_ooc.tcl
# MXINT8 pass V shifts p_t before the products by default; with each product
# shifted after the multiplication instead (define NMP_MX_V_POSTSHIFT),
# written to build/nmp_impl_mxint8_postshift/:
#   NMP_DTYPE=mxint8 NMP_MX_VARIANT=postshift vivado -mode batch -source scripts/impl_nmp_ooc.tcl
# -----------------------------------------------------------------------------

set part [expr {[info exists ::env(NMP_PART)] ? $::env(NMP_PART) : "xcu280-fsvh2892-2L-e"}]
set top  "nmp_head_engine"

set diag   0
set pblock 0
set T      2.2
foreach a $argv {
    if { $a eq "diag" } { set diag 1 } elseif { $a eq "pblock" } { set pblock 1 } else { set T $a }
}

set dtype [expr {[info exists ::env(NMP_DTYPE)] ? $::env(NMP_DTYPE) : "fp16"}]
set defines [list NMP_NO_STATS]
if { $dtype eq "mxint8" } { lappend defines NMP_DTYPE_MXINT8 } elseif { $dtype ne "fp16" } { error "NMP_DTYPE must be fp16 or mxint8" }
set variant [expr {[info exists ::env(NMP_MX_VARIANT)] ? $::env(NMP_MX_VARIANT) : ""}]
if { $variant eq "postshift" && $dtype eq "mxint8" } { lappend defines NMP_MX_V_POSTSHIFT } elseif { $variant ne "" } { error "NMP_MX_VARIANT must be empty, or postshift with NMP_DTYPE=mxint8" }

set root [file normalize [file join [file dirname [info script]] ..]]
set src  "$root/src/rtl"
set out  [expr {$dtype eq "fp16" ? "$root/build/nmp_impl" : "$root/build/nmp_impl_$dtype"}]
if { $variant ne "" } { set out "${out}_$variant" }
file mkdir $out

set sources [list \
    "$src/nmp_accelerator/nmp_address_generator.sv" \
    "$src/nmp_accelerator/nmp_lane_array.sv" \
    "$src/nmp_accelerator/nmp_lane_array_mxint8.sv" \
    "$src/nmp_accelerator/nmp_lane_array_mxint8_preshift.sv" \
    "$src/nmp_accelerator/nmp_scale_buffer_mxint8.sv" \
    "$src/nmp_accelerator/nmp_token_table.sv" \
    "$src/nmp_accelerator/nmp_output_acc.sv" \
    "$src/nmp_accelerator/nmp_exp2.sv" \
    "$src/nmp_accelerator/nmp_score_scaler.sv" \
    "$src/nmp_accelerator/nmp_head_engine.sv" \
    "$src/controller/dual_port_ram.sv" \
]
set incdirs [list "$src/include" "$src/nmp_accelerator"]

# Failing endpoints grouped by the first level of hierarchy under the top.
# 2000 unique endpoints is more than the design has failing at 2.2 ns.
proc fail_by_module { fname } {
    set paths [get_timing_paths -max_paths 2000 -unique_pins -slack_lesser_than 0 -quiet]
    array set cnt {}
    array set worst {}
    array set lev {}
    foreach p $paths {
        set ep   [get_property ENDPOINT_PIN $p]
        set cell [get_cells -quiet -of_objects $ep]
        if { $cell eq "" } { set name "(port)" } else { set name [get_property NAME $cell] }
        set parts [split $name /]
        set mod [expr {[llength $parts] > 1 ? [lindex $parts 0] : "(top)"}]
        if { ![info exists cnt($mod)] } { set cnt($mod) 0; set worst($mod) 0.0; set lev($mod) 0 }
        incr cnt($mod)
        set s [get_property SLACK $p]
        if { $s < $worst($mod) } { set worst($mod) $s }
        set l [get_property LOGIC_LEVELS $p]
        if { $l > $lev($mod) } { set lev($mod) $l }
    }
    set rows {}
    foreach m [array names cnt] { lappend rows [list $m $cnt($m) $worst($m) $lev($m)] }
    set rows [lsort -integer -decreasing -index 1 $rows]
    set fh [open $fname w]
    puts $fh [format "%-28s %8s %12s %10s" "module (endpoint side)" "failing" "worst slack" "max levels"]
    foreach r $rows {
        puts $fh [format "%-28s %8d %+12.3f %10d" [lindex $r 0] [lindex $r 1] [lindex $r 2] [lindex $r 3]]
    }
    puts $fh ""
    puts $fh "total failing endpoints (unique, capped at 2000): [llength $paths]"
    close $fh
    puts "  wrote $fname"
}

proc diagnostics { prefix T out } {
    report_timing_summary -delay_type max -report_unconstrained \
                          -file "$out/${prefix}_timing_$T.rpt"
    report_timing -max_paths 100 -unique_pins -sort_by slack -path_type short \
                  -file "$out/${prefix}_paths_$T.rpt"
    catch {
        report_design_analysis -logic_level_distribution \
            -of_timing_paths [get_timing_paths -max_paths 500 -unique_pins -slack_lesser_than 0 -quiet] \
            -file "$out/${prefix}_loglevels_$T.rpt"
    }
    fail_by_module "$out/${prefix}_fail_by_module_$T.txt"
    set wns [get_property SLACK [get_timing_paths -delay_type max]]
    puts [format "  %s: WNS %+.3f ns at %s ns  (achieved %.3f ns -> %.1f MHz)" \
          $prefix $wns $T [expr {$T - $wns}] [expr {1000.0 / ($T - $wns)}]]
    return $wns
}

read_verilog -sv $sources

set xdc "$out/clk_$T.xdc"
set fh [open $xdc w]
puts $fh "create_clock -name clk -period $T \[get_ports clock_i\]"
puts $fh "set_input_delay  -clock clk 0.100 \[filter \[all_inputs\]  {NAME !~ clock_i}\]"
puts $fh "set_output_delay -clock clk 0.100 \[all_outputs\]"
# No HD.CLK_SRC: with it the clock was anchored at BUFGCTRL_X0Y0 in the corner
# of the die and the placer spread the logic accordingly (post-route WNS -3.9 ns
# at 2.2 with 90% of the delay in routing). Without it the placer picks.
close $fh
read_xdc $xdc

puts "\n================ synthesis, target $T ns ================"
synth_design -top $top -part $part -mode out_of_context \
             -include_dirs $incdirs -verilog_define $defines -flatten_hierarchy none -retiming
report_utilization -hierarchical -file "$out/util_synth_$T.rpt"
set wns_synth [diagnostics synth $T $out]

if { $pblock } {
    # (a) Keep the engine in two adjacent clock regions of one SLR: ~47k LUTs
    #     need ~60% of that area, which leaves the placer room but no excuse to
    #     spread across the die. On the U50 X2Y2:X3Y3 is in the middle of SLR0.
    create_pblock pb_engine
    resize_pblock pb_engine -add {CLOCKREGION_X2Y2:CLOCKREGION_X3Y3}
    add_cells_to_pblock pb_engine [get_cells -hier -filter {PRIMITIVE_TYPE !~ CLOCK.*}] -quiet
    # (b) The worst post-route paths all started from four registers with a
    #     fanout in the hundreds (r_base_req_id 76/100 paths). Cap their fanout
    #     and let opt_design replicate them.
    foreach pat {r_base_req_id_reg* r_seq_len_reg* r_seg_n_reg* FSM_sequential_r_state_reg* r_pass_open_reg*} {
        set c [get_cells -hier -quiet $pat]
        if { [llength $c] } { set_property MAX_FANOUT 32 $c }
    }
    puts "  pblock pb_engine on CLOCKREGION_X2Y2:X3Y3, MAX_FANOUT 32 on the control registers"
}

if { $diag } {
    puts "\ndiag only: reports in $out"
    exit 0
}

puts "\n================ implementation ================"
opt_design -directive ExploreWithRemap
place_design -directive ExtraTimingOpt
phys_opt_design -directive AggressiveFanoutOpt
phys_opt_design -directive AggressiveExplore
route_design -directive Explore
phys_opt_design -directive AggressiveExplore
write_checkpoint -force "$out/route_$T.dcp"
report_utilization -hierarchical -file "$out/util_route_$T.rpt"
set wns_route [diagnostics route $T $out]

set fh [open "$out/summary_$T.txt" w]
puts $fh [format "target %s ns   post-synth WNS %+.3f   post-route WNS %+.3f   post-route Fmax %.1f MHz" \
          $T $wns_synth $wns_route [expr {1000.0 / ($T - $wns_route)}]]
close $fh
puts "\nreports in $out"
exit 0
