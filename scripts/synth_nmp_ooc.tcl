# -----------------------------------------------------------------------------
# Out-of-context synthesis of the NMP accelerator, on its own.
#
#   vivado -mode batch -source scripts/synth_nmp_ooc.tcl -tclargs [periods...]
#
# No wrapper and no pins: -mode out_of_context turns the module ports into the
# boundary of the run, so what comes out is the cost of the accelerator alone,
# with no controller and no PHY around it to blur the numbers.
#
# For every clock period in the list the script runs a fresh synthesis and
# records the worst slack, then prints one table. The frequency a single run
# reports is only a lower bound - the tool stops optimising once the target is
# met - so a real Fmax needs the period pushed down until the slack goes
# negative. Default list: 4.0 3.0 2.5 2.2 ns (250 to 455 MHz).
#
# DEBUG is not defined: since 2026-09-11 it only adds $display tracing, and
# P_REQ_ID_WIDTH is one width (15) for every build. See doc/nmp/CHANGELOG.md.
#
# Reports land in build/nmp_ooc/ :
#   util_<T>.rpt        utilisation, per module (hierarchy is kept)
#   timing_<T>.rpt      timing summary
#   critpath_<T>.rpt    the 10 worst paths, with the full cell chain
#   summary.txt         the table printed at the end
# -----------------------------------------------------------------------------

# Default part is the U280, the board the thesis targets. Override without
# editing the file:  NMP_PART=xcu50-fsvh2104-2-E vivado -mode batch -source ...
set part [expr {[info exists ::env(NMP_PART)] ? $::env(NMP_PART) : "xcu280-fsvh2892-2L-e"}]
set top  "nmp_head_engine"

if { [llength $argv] > 0 } {
    set periods $argv
} else {
    set periods {4.0 3.0 2.5 2.2}
}

set root [file normalize [file join [file dirname [info script]] ..]]
set src  "$root/src/rtl"
set out  "$root/build/nmp_ooc"
file mkdir $out

set sources [list \
    "$src/nmp_accelerator/nmp_address_generator.sv" \
    "$src/nmp_accelerator/nmp_lane_array.sv" \
    "$src/nmp_accelerator/nmp_lane_array_mxint8.sv" \
    "$src/nmp_accelerator/nmp_scale_buffer_mxint8.sv" \
    "$src/nmp_accelerator/nmp_token_table.sv" \
    "$src/nmp_accelerator/nmp_output_acc.sv" \
    "$src/nmp_accelerator/nmp_exp2.sv" \
    "$src/nmp_accelerator/nmp_score_scaler.sv" \
    "$src/nmp_accelerator/nmp_head_engine.sv" \
    "$src/controller/dual_port_ram.sv" \
]

set incdirs [list "$src/include" "$src/nmp_accelerator"]

set results {}

# Count primitives by REF_NAME. PRIMITIVE_GROUP is NOT reliable on a design that
# is only synthesised (it returned 0 LUTs and put the CARRY8 chains under
# ARITHMETIC, so the first run of this script reported LUT 0 / DSP 657 while
# report_utilization said LUT 81796 / DSP 73). REF_NAME is what the utilisation
# report itself counts.
proc n_ref { pattern } {
    return [llength [get_cells -quiet -hier -filter "REF_NAME =~ {$pattern}"]]
}

foreach T $periods {
    puts "\n================ target period $T ns ================"

    catch { close_design }

    read_verilog -sv $sources

    # timing driven synthesis needs the clock BEFORE synth_design, not after
    set xdc "$out/clk_$T.xdc"
    set fh [open $xdc w]
    puts $fh "create_clock -name clk -period $T \[get_ports clock_i\]"
    puts $fh "set_input_delay  -clock clk 0.100 \[filter \[all_inputs\]  {NAME !~ clock_i}\]"
    puts $fh "set_output_delay -clock clk 0.100 \[all_outputs\]"
    close $fh
    read_xdc $xdc

    # flatten_hierarchy none keeps the per module breakdown in the utilisation
    # report, and matches what scripts/configure_synth_option.tcl asks for the
    # controller, so the two sets of numbers are comparable.
    synth_design -top $top -part $part -mode out_of_context \
                 -include_dirs $incdirs -verilog_define NMP_NO_STATS \
                 -flatten_hierarchy none \
                 -retiming
    # -retiming and not -global_retiming: Vivado 2024.2 prints a deprecation
    # warning on -retiming but accepts it, while -global_retiming is rejected
    # here. The warning is cosmetic, leave it.

    report_utilization      -hierarchical -file "$out/util_$T.rpt"
    report_timing_summary   -delay_type min_max -report_unconstrained \
                            -file "$out/timing_$T.rpt"
    report_timing -sort_by group -max_paths 10 -path_type full_clock_expanded \
                  -input_pins -file "$out/critpath_$T.rpt"

    set wns  [get_property SLACK [get_timing_paths -delay_type max]]
    set luts [expr {[n_ref LUT*] + [n_ref SRL*]}]
    set ffs  [n_ref FD*]
    # DSP48* and not DSP*: after synthesis each DSP48E2 appears as ~9 sub-cells
    # (DSP_MULTIPLIER, DSP_ALU, DSP_OUTPUT, DSP_A_B_DATA, ...), so DSP* counted
    # 657 where report_utilization said 73.
    set dsps [n_ref DSP48*]
    set rams [expr {[n_ref RAMB36*] + [n_ref RAMB18*] + [n_ref URAM*]}]
    set cry  [n_ref CARRY*]

    # achieved period = target - slack. If this stays the same at every target,
    # the critical path is structural: no clock constraint will break it and the
    # fix has to be in the RTL (pipeline it, or move the array into a RAM).
    set achieved [expr {$T - $wns}]
    set fmax     [expr {1000.0 / $achieved}]
    lappend results [list $T $wns $achieved $fmax $luts $ffs $dsps $rams $cry]

    puts [format "period %s ns  WNS %+.3f ns  achieved %.3f ns -> %.1f MHz   LUT %d  FF %d  DSP %d  RAM %d  CARRY %d" \
          $T $wns $achieved $fmax $luts $ffs $dsps $rams $cry]
}

set fh [open "$out/summary.txt" w]
set hdr [format "%-8s %10s %10s %10s %8s %8s %6s %6s %7s" \
         "T (ns)" "WNS (ns)" "achieved" "Fmax MHz" "LUT" "FF" "DSP" "RAM" "CARRY"]
puts $hdr
puts $fh $hdr
foreach r $results {
    set line [format "%-8s %+10.3f %10.3f %10.1f %8d %8d %6d %6d %7d" \
              [lindex $r 0] [lindex $r 1] [lindex $r 2] [lindex $r 3] \
              [lindex $r 4] [lindex $r 5] [lindex $r 6] [lindex $r 7] [lindex $r 8]]
    puts $line
    puts $fh $line
}
puts $fh ""
puts $fh "Read the 'achieved' column, not Fmax alone:"
puts $fh "  - achieved shrinks as the target shrinks  -> the tool is still working, keep pushing;"
puts $fh "  - achieved is the same at every target    -> structural critical path, the fix is in the RTL."
puts $fh ""
puts $fh "The authoritative area numbers are in util_<T>.rpt, per module. The counts"
puts $fh "here are a quick cross-check and can differ by a few percent on the LUTs."
puts $fh ""
puts $fh "These are post-synthesis numbers. Route delay is estimated from fanout only,"
puts $fh "with no placement, so treat the absolute slack as indicative and look at"
puts $fh "Logic Levels and the cell chain in critpath_<T>.rpt instead."
close $fh

puts "\nreports in $out"
exit 0
