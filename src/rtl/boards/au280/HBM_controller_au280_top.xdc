#------------------------------------------------------------------------------
# Constraints of HBM_controller_au280_top. Pins from the AU280 master XDC
# (au280.xdc, same folder).
#------------------------------------------------------------------------------

#------------------------------------------------------------------------------
# Bitstream
#------------------------------------------------------------------------------
set_property CONFIG_VOLTAGE 1.8                        [current_design]
set_property BITSTREAM.CONFIG.CONFIGFALLBACK Enable    [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE           [current_design]
set_property CONFIG_MODE SPIx4                         [current_design]
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4           [current_design]
set_property BITSTREAM.CONFIG.CONFIGRATE 63.8          [current_design]
set_property BITSTREAM.CONFIG.EXTMASTERCCLK_EN disable [current_design]
set_property BITSTREAM.CONFIG.SPI_FALL_EDGE YES        [current_design]
set_property BITSTREAM.CONFIG.UNUSEDPIN Pullup         [current_design]
set_property BITSTREAM.CONFIG.SPI_32BIT_ADDR Yes       [current_design]

#------------------------------------------------------------------------------
# SYSCLK0, 100 MHz, bank 65 (1.2 V). The pair is AC coupled with no external
# bias: DQS_BIAS recenters it.
#------------------------------------------------------------------------------
set_property PACKAGE_PIN BJ43 [get_ports sysclk0_p_i]
set_property PACKAGE_PIN BJ44 [get_ports sysclk0_n_i]
set_property IOSTANDARD LVDS  [get_ports {sysclk0_p_i sysclk0_n_i}]
set_property DQS_BIAS TRUE    [get_ports sysclk0_p_i]

create_clock -period 10.000 -name sysclk0 [get_ports sysclk0_p_i]

#------------------------------------------------------------------------------
# HBM_CATTRIP: high shuts the card down
#------------------------------------------------------------------------------
set_property PACKAGE_PIN D32     [get_ports hbm_cattrip_o]
set_property IOSTANDARD LVCMOS18 [get_ports hbm_cattrip_o]
set_property PULLDOWN TRUE       [get_ports hbm_cattrip_o]

#------------------------------------------------------------------------------
# PCIe x8, lanes 0-7 (quads 227 and 226), reference clock PCIE_CLK0
#------------------------------------------------------------------------------
set_property PACKAGE_PIN AL15 [get_ports pcie_refclk_p_i]
set_property PACKAGE_PIN AL14 [get_ports pcie_refclk_n_i]

create_clock -period 10.000 -name pcie_refclk [get_ports pcie_refclk_p_i]

set_property PACKAGE_PIN BH26    [get_ports pcie_resetn_i]
set_property IOSTANDARD LVCMOS18 [get_ports pcie_resetn_i]
set_false_path -from [get_ports pcie_resetn_i]

set_property PACKAGE_PIN AL2  [get_ports {pci_exp_rxp_i[0]}]
set_property PACKAGE_PIN AL1  [get_ports {pci_exp_rxn_i[0]}]
set_property PACKAGE_PIN AM4  [get_ports {pci_exp_rxp_i[1]}]
set_property PACKAGE_PIN AM3  [get_ports {pci_exp_rxn_i[1]}]
set_property PACKAGE_PIN AN6  [get_ports {pci_exp_rxp_i[2]}]
set_property PACKAGE_PIN AN5  [get_ports {pci_exp_rxn_i[2]}]
set_property PACKAGE_PIN AN2  [get_ports {pci_exp_rxp_i[3]}]
set_property PACKAGE_PIN AN1  [get_ports {pci_exp_rxn_i[3]}]
set_property PACKAGE_PIN AP4  [get_ports {pci_exp_rxp_i[4]}]
set_property PACKAGE_PIN AP3  [get_ports {pci_exp_rxn_i[4]}]
set_property PACKAGE_PIN AR2  [get_ports {pci_exp_rxp_i[5]}]
set_property PACKAGE_PIN AR1  [get_ports {pci_exp_rxn_i[5]}]
set_property PACKAGE_PIN AT4  [get_ports {pci_exp_rxp_i[6]}]
set_property PACKAGE_PIN AT3  [get_ports {pci_exp_rxn_i[6]}]
set_property PACKAGE_PIN AU2  [get_ports {pci_exp_rxp_i[7]}]
set_property PACKAGE_PIN AU1  [get_ports {pci_exp_rxn_i[7]}]

set_property PACKAGE_PIN AL11 [get_ports {pci_exp_txp_o[0]}]
set_property PACKAGE_PIN AL10 [get_ports {pci_exp_txn_o[0]}]
set_property PACKAGE_PIN AM9  [get_ports {pci_exp_txp_o[1]}]
set_property PACKAGE_PIN AM8  [get_ports {pci_exp_txn_o[1]}]
set_property PACKAGE_PIN AN11 [get_ports {pci_exp_txp_o[2]}]
set_property PACKAGE_PIN AN10 [get_ports {pci_exp_txn_o[2]}]
set_property PACKAGE_PIN AP9  [get_ports {pci_exp_txp_o[3]}]
set_property PACKAGE_PIN AP8  [get_ports {pci_exp_txn_o[3]}]
set_property PACKAGE_PIN AR11 [get_ports {pci_exp_txp_o[4]}]
set_property PACKAGE_PIN AR10 [get_ports {pci_exp_txn_o[4]}]
set_property PACKAGE_PIN AR7  [get_ports {pci_exp_txp_o[5]}]
set_property PACKAGE_PIN AR6  [get_ports {pci_exp_txn_o[5]}]
set_property PACKAGE_PIN AT9  [get_ports {pci_exp_txp_o[6]}]
set_property PACKAGE_PIN AT8  [get_ports {pci_exp_txn_o[6]}]
set_property PACKAGE_PIN AU11 [get_ports {pci_exp_txp_o[7]}]
set_property PACKAGE_PIN AU10 [get_ports {pci_exp_txn_o[7]}]

#------------------------------------------------------------------------------
# False paths
#
# The 100 MHz and the 450 MHz clocks come from the same pin, so Vivado times
# every path between them. Only these cross, and none needs it.
#
# The two sides of the traffic memories need nothing: a RAM has no timing path
# from one port to the other.
#------------------------------------------------------------------------------

# Resets of the two stacks: asynchronous inside the controller, released long
# before the logic they reset starts.
set_false_path -from [get_cells {r_reset_n_0_reg r_reset_n_1_reg}]

# Reset release inside the controller, first synchronizer stage (as in
# src/constraints/place_and_route.xdc). With one channel only stage 0 is left.
set_false_path -from [get_pins hbm_controller_top_u/rst_st0_n_reg/C] -to [get_pins {hbm_controller_top_u/rst0_st0_r1_n_reg[*]/D}]

# Status bits shown by vio_ctrl_0, first synchronizer stage
set_false_path -to [get_cells {r_ready_sync_reg[0] r_link_up_sync_reg[0]}]
