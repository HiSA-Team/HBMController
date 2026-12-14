source "${CMAKE_SOURCE_DIR}/build/base.tcl" -notrace

# Project of the U280 bring-up top (VERSIONS.md, v1). It is a project of its
# own: the one of build_project.tcl is left alone.
set project     "HBMBringupAU280"
set project_dir "$build_dir/$project"
set board_dir   "$src_dir/rtl/boards/au280"

create_project $project $project_dir -part $part -force
set_property board_part $board_part [current_project]

foreach ip {hbm_phy xdma axi_bram_ctrl vio ila} {
    source "$root_dir/ips/build_$ip.tcl" -notrace
}

add_files -norecurse -fileset sources_1 " \

    $src_dir/rtl/include/commands.svh \
    $src_dir/rtl/include/dfi_interface.svh \
    $src_dir/rtl/include/hbm_controller.svh \
    $src_dir/rtl/include/hbm_timing_constraints.svh \

    $src_dir/rtl/controller/block_ram.sv \
    $src_dir/rtl/controller/distributed_ram.sv \
    $src_dir/rtl/controller/dual_port_ram.sv \
    $src_dir/rtl/controller/last_level_command_forwarder.sv \
    $src_dir/rtl/controller/CAS_arbiter.sv \
    $src_dir/rtl/controller/RAS_arbiter.sv \
    $src_dir/rtl/controller/channel_scheduler.sv \
    $src_dir/rtl/controller/bank_scheduler.sv \
    $src_dir/rtl/controller/REQ_to_CMD_translator.sv \
    $src_dir/rtl/controller/HBM_channel_controller.sv \
    $src_dir/rtl/controller/HBM_controller_top.sv \

    $src_dir/rtl/controller/llcf_init_sequence_driver.sv \
    $src_dir/rtl/controller/llcf_cas_constraints_checker.sv \
    $src_dir/rtl/controller/llcf_ras_constraints_checker.sv \
    $src_dir/rtl/controller/llcf_cas_cmd_driver.sv \
    $src_dir/rtl/controller/llcf_ras_cmd_driver.sv \
    $src_dir/rtl/controller/llcf_read_data_driver.sv \
    $src_dir/rtl/controller/llcf_write_data_driver.sv \

    $src_dir/rtl/controller/bs_cmd_internal.sv \
    $src_dir/rtl/controller/bs_constraints_checker.sv \

    $board_dir/dual_clock_ram.sv \
    $board_dir/traffic_memory.sv \
    $board_dir/traffic_generator.sv \
    $board_dir/HBM_controller_au280_top.sv \ "

set_property include_dirs "$src_dir/rtl/include" [get_filesets sources_1]

add_files -norecurse -fileset constrs_1 " \
    $board_dir/HBM_controller_au280_top.xdc \
    $board_dir/HBM_controller_au280_top_debug.xdc \ "

# The debug hub exists only after synthesis
set_property used_in_synthesis false [get_files "$board_dir/HBM_controller_au280_top_debug.xdc"]

set_property top HBM_controller_au280_top [get_filesets sources_1]
update_compile_order -fileset sources_1

# Same synthesis and implementation options, without the floorplan check:
# this build has no floorplan
source "$root_dir/scripts/configure_synth_option.tcl" -notrace
set_property STEPS.OPT_DESIGN.TCL.POST {} [get_runs impl_1]

exit 0
