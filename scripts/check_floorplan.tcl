# -----------------------------------------------------------------------------
# Checks that the floorplan was actually applied.
#
# Hook it after opt_design (see configure_synth_option.tcl):
#     set_property STEPS.OPT_DESIGN.TCL.POST \
#         $root_dir/scripts/check_floorplan.tcl [get_runs impl_1]
#
# Why it exists: until 12 Sep 2026 place_and_route.xdc named the channel
# controllers genblk2[i], while the netlist called them genblk4[i]. get_cells
# found nothing, add_cells_to_pblock added an empty list, Vivado printed a
# warning that drowned in the log, and the floorplan was not applied for
# months. The worst path was 3 ns of pure routing with zero levels of
# logic.
#
# A floorplan that silently does nothing is worse than no floorplan at all:
# the run stops here.
# -----------------------------------------------------------------------------

puts "================ CHECK FLOORPLAN ================"

set ch_cells [get_cells -quiet -hier -filter {NAME =~ "*HBM_channel_controller_i"}]
set n_ch     [llength $ch_cells]
puts "FLOORPLAN: channel controllers in the netlist: $n_ch"

if { $n_ch == 0 } {
    error "CHECK FLOORPLAN: no HBM_channel_controller_i in the netlist. Has the hierarchy changed?"
}

foreach pb {pblock_1 pblock_2} {
    set p [get_pblocks -quiet $pb]
    if { [llength $p] == 0 } {
        error "CHECK FLOORPLAN: pblock '$pb' does not exist. Was place_and_route.xdc not read?"
    }
    set n [llength [get_cells -quiet -of_objects $p]]
    set r [get_property -quiet GRID_RANGES $p]
    puts [format "FLOORPLAN: %-10s -> %6d cells   regions: %s" $pb $n $r]
    if { $n == 0 } {
        error "CHECK FLOORPLAN: '$pb' is EMPTY. The cell names in the XDC do not match\
the netlist: check their real names with\n\
  lsort \[get_cells -hier -filter {NAME =~ \"*HBM_channel_controller_i\"}\]"
    }
}

# The real names, so they are in the log the next time they are needed.
puts "FLOORPLAN: first channel controller found: [lindex [lsort $ch_cells] 0]"
puts "================================================"
