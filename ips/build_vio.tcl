# Resets and status, on the 100 MHz clock: it keeps running while the HBM is in reset
create_ip -name vio -vendor xilinx.com -library ip -version 3.0 -module_name vio_ctrl_0

set_property -dict [list \
  CONFIG.C_NUM_PROBE_IN {4} \
  CONFIG.C_NUM_PROBE_OUT {2} \
  CONFIG.C_EN_PROBE_IN_ACTIVITY {0} \
] [get_ips vio_ctrl_0]

# Traffic generators, on the DFI clock of channel 0
create_ip -name vio -vendor xilinx.com -library ip -version 3.0 -module_name vio_run_0

set_property -dict [list \
  CONFIG.C_NUM_PROBE_IN {5} \
  CONFIG.C_NUM_PROBE_OUT {2} \
  CONFIG.C_EN_PROBE_IN_ACTIVITY {0} \
  CONFIG.C_PROBE_IN0_WIDTH {2} \
  CONFIG.C_PROBE_IN1_WIDTH {12} \
  CONFIG.C_PROBE_IN2_WIDTH {12} \
  CONFIG.C_PROBE_IN3_WIDTH {32} \
  CONFIG.C_PROBE_IN4_WIDTH {32} \
  CONFIG.C_PROBE_OUT1_WIDTH {12} \
] [get_ips vio_run_0]
