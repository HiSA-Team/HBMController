#------------------------------------------------------------------------------
# Clocks
#------------------------------------------------------------------------------
create_clock -period 10.000 [get_ports APB_PCLK_0]
create_clock -period 10.000 [get_ports HBM_REF_CLK_0]
create_clock -period 10.000 [get_ports APB_PCLK_1]
#create_clock -period 10.000 [get_ports HBM_REF_CLK_1]

#------------------------------------------------------------------------------
# Package pins.
#
# WARNING: BJ43 and D32 are AU280 pins. On the AU50 Vivado answers
#   [Common 17-69] 'BJ43' is not a valid site or package pin name
# and the constraint is simply skipped (implementation goes on, but those
# two signals are placed wherever the placer puts them). If the AU50 is really
# needed, these two must move to a per-board XDC.
#------------------------------------------------------------------------------
set_property PACKAGE_PIN BJ43 [get_ports HBM_REF_CLK_0]
set_property PACKAGE_PIN D32  [get_ports hbm_cattrip_output]
#set_property PACKAGE_PIN G31  [get_ports APB_PCLK_0]
#set_property PACKAGE_PIN G31  [get_ports APB_PCLK_1]
#set_property PACKAGE_PIN BH6  [get_ports HBM_REF_CLK_1]

set_property IOSTANDARD LVCMOS18 [get_ports APB_PCLK_0]
set_property IOSTANDARD LVCMOS18 [get_ports APB_PRESET_N_0]
set_property IOSTANDARD LVCMOS18 [get_ports HBM_REF_CLK_0]
set_property IOSTANDARD LVCMOS18 [get_ports ARESET_N_0]
set_property IOSTANDARD LVCMOS18 [get_ports APB_PCLK_1]
set_property IOSTANDARD LVCMOS18 [get_ports APB_PRESET_N_1]
#set_property IOSTANDARD LVCMOS18 [get_ports HBM_REF_CLK_1]
set_property IOSTANDARD LVCMOS18 [get_ports ARESET_N_1]
set_property IOSTANDARD LVCMOS18 [get_ports hbm_cattrip_output]

#------------------------------------------------------------------------------
# Floorplan
#
# 2026-09-12: this used to say genblk2[i], but the netlist called those blocks
# genblk4[i] - the generate blocks in HBM_controller_top.sv were unnamed and
# Vivado numbers them on its own. get_cells found nothing, add_cells_to_pblock
# added an empty list, and the floorplan was not applied: every channel ended
# up spread over ~20 clock regions and the worst path was 3 ns of pure
# routing with ZERO logic levels (flop -> HBM WDATA pin).
#
# The generate blocks now have a name (g_channel), so these paths are stable.
# The check that the pblocks are really populated is in
# scripts/check_floorplan.tcl, hooked post-opt_design: an XDC cannot use
# if/foreach (Designutils 20-1307).
#------------------------------------------------------------------------------
create_pblock pblock_1
add_cells_to_pblock [get_pblocks pblock_1] [get_cells [list \
    {u_hbm_core/g_channel[0].HBM_channel_controller_i} \
    {u_hbm_core/g_channel[1].HBM_channel_controller_i} \
    {u_hbm_core/g_channel[2].HBM_channel_controller_i} \
    {u_hbm_core/g_channel[3].HBM_channel_controller_i} \
    {u_hbm_core/g_channel[4].HBM_channel_controller_i} \
    {u_hbm_core/g_channel[5].HBM_channel_controller_i} \
    {u_hbm_core/g_channel[6].HBM_channel_controller_i} \
    {u_hbm_core/g_channel[7].HBM_channel_controller_i} \
    {u_hbm_core/u_mmcm_0} ]]
resize_pblock [get_pblocks pblock_1] -add {CLOCKREGION_X0Y0:CLOCKREGION_X3Y2}

create_pblock pblock_2
add_cells_to_pblock [get_pblocks pblock_2] [get_cells [list \
    {u_hbm_core/g_channel[8].HBM_channel_controller_i} \
    {u_hbm_core/g_channel[9].HBM_channel_controller_i} \
    {u_hbm_core/g_channel[10].HBM_channel_controller_i} \
    {u_hbm_core/g_channel[11].HBM_channel_controller_i} \
    {u_hbm_core/g_channel[12].HBM_channel_controller_i} \
    {u_hbm_core/g_channel[13].HBM_channel_controller_i} \
    {u_hbm_core/g_channel[14].HBM_channel_controller_i} \
    {u_hbm_core/g_channel[15].HBM_channel_controller_i} \
    {u_hbm_core/u_mmcm_1} ]]
resize_pblock [get_pblocks pblock_2] -add {CLOCKREGION_X4Y0:CLOCKREGION_X7Y2}

# The regions are tuned for the AU50 (2 SLRs, X0..X7 Y0..Y7, HBM at the bottom).
# On the AU280 the geometry is different (3 SLRs): if it stays congested, this
# is the first number to revisit. After place_design:
#     report_utilization -pblocks [get_pblocks]

#------------------------------------------------------------------------------
# False path
#------------------------------------------------------------------------------
set_false_path -from [get_clocks *APB_PCLK_0] -to [get_clocks *APB_PCLK_1]
set_false_path -from [get_clocks *APB_PCLK_1] -to [get_clocks *APB_PCLK_0]

# Reset release: first synchronizer stage, per channel.
set_false_path -from [get_pins u_hbm_core/rst_st0_n_reg/C] -to [get_pins {u_hbm_core/rst0_st0_r1_n_reg[0]/D}]
set_false_path -from [get_pins u_hbm_core/rst_st0_n_reg/C] -to [get_pins {u_hbm_core/rst0_st0_r1_n_reg[1]/D}]
set_false_path -from [get_pins u_hbm_core/rst_st0_n_reg/C] -to [get_pins {u_hbm_core/rst0_st0_r1_n_reg[2]/D}]
set_false_path -from [get_pins u_hbm_core/rst_st0_n_reg/C] -to [get_pins {u_hbm_core/rst0_st0_r1_n_reg[3]/D}]
set_false_path -from [get_pins u_hbm_core/rst_st0_n_reg/C] -to [get_pins {u_hbm_core/rst0_st0_r1_n_reg[4]/D}]
set_false_path -from [get_pins u_hbm_core/rst_st0_n_reg/C] -to [get_pins {u_hbm_core/rst0_st0_r1_n_reg[5]/D}]
set_false_path -from [get_pins u_hbm_core/rst_st0_n_reg/C] -to [get_pins {u_hbm_core/rst0_st0_r1_n_reg[6]/D}]
#set_false_path -from [get_pins u_hbm_core/rst_st0_n_1_reg/C] -to [get_pins {u_hbm_core/rst0_st0_r1_n_reg[7]/D}]

set_false_path -from [get_pins u_hbm_core/rst_st0_n_1_reg/C] -to [get_pins {u_hbm_core/rst0_st0_r1_n_reg[8]/D}]
set_false_path -from [get_pins u_hbm_core/rst_st0_n_1_reg/C] -to [get_pins {u_hbm_core/rst0_st0_r1_n_reg[9]/D}]
set_false_path -from [get_pins u_hbm_core/rst_st0_n_1_reg/C] -to [get_pins {u_hbm_core/rst0_st0_r1_n_reg[10]/D}]
set_false_path -from [get_pins u_hbm_core/rst_st0_n_1_reg/C] -to [get_pins {u_hbm_core/rst0_st0_r1_n_reg[11]/D}]
set_false_path -from [get_pins u_hbm_core/rst_st0_n_1_reg/C] -to [get_pins {u_hbm_core/rst0_st0_r1_n_reg[12]/D}]
set_false_path -from [get_pins u_hbm_core/rst_st0_n_1_reg/C] -to [get_pins {u_hbm_core/rst0_st0_r1_n_reg[13]/D}]
set_false_path -from [get_pins u_hbm_core/rst_st0_n_1_reg/C] -to [get_pins {u_hbm_core/rst0_st0_r1_n_reg[14]/D}]
# set_false_path -from [get_pins u_hbm_core/rst_st0_n_2_reg/C] -to [get_pins {u_hbm_core/rst0_st0_r1_n_reg[15]/D}]

#------------------------------------------------------------------------------
# Do NOT enable until we have looked at what really crosses.
#
# report_clock_interaction classifies APB_PCLK_0 -> dfi_clk_in[*] as
# "No Common Clock / Timed (unsafe)": ~36000 endpoints, TNS -886 ns, i.e.
# 0.7 % of the total. It is NOT the bottleneck (99.3 % is dfi[i] -> dfi[i]).
#
# Among those endpoints are the /CE pins of cmd_queue_reg in the bank
# schedulers: an enable born at 100 MHz that lands on 450 MHz flops. If it is
# not synchronized it is a real CDC bug, and declaring the domains asynchronous
# would hide it.
#
# set_clock_groups -asynchronous \
#     -group [get_clocks {APB_PCLK_0 APB_PCLK_1}] \
#     -group [get_clocks dfi_clk_in*]
#------------------------------------------------------------------------------
