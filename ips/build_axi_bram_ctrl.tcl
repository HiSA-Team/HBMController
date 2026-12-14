create_ip -name axi_bram_ctrl -vendor xilinx.com -library ip -version 4.1 -module_name axi_bram_ctrl_0

# Between the XDMA and traffic_memory: 512 KiB, 64-bit AXI4, one BRAM port, no memory inside
set_property -dict [list \
  CONFIG.PROTOCOL {AXI4} \
  CONFIG.DATA_WIDTH {64} \
  CONFIG.ID_WIDTH {4} \
  CONFIG.SINGLE_PORT_BRAM {1} \
  CONFIG.BMG_INSTANCE {EXTERNAL} \
  CONFIG.MEM_DEPTH {65536} \
  CONFIG.ECC_TYPE {0} \
] [get_ips axi_bram_ctrl_0]
