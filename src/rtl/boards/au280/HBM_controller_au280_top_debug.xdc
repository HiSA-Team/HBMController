#------------------------------------------------------------------------------
# Debug hub of HBM_controller_au280_top, implementation only.
#
# On the 100 MHz clock: the DFI clock stops while the HBM is in reset, and the
# hub must stay alive to release that reset from vio_ctrl_0.
#------------------------------------------------------------------------------
set_property C_CLK_INPUT_FREQ_HZ 100000000 [get_debug_cores dbg_hub]
set_property C_ENABLE_CLK_DIVIDER false    [get_debug_cores dbg_hub]
set_property C_USER_SCAN_CHAIN 1           [get_debug_cores dbg_hub]
connect_debug_port dbg_hub/clk [get_nets sysclk]
