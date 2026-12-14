create_ip -name ila -vendor xilinx.com -library ip -version 6.2 -module_name ila_0

# Request and read-return ports of channel 0, on its DFI clock.
# One { width type } per probe, in the order of the board top.
# Type 0: data and trigger, type 1: data only (the wide buses, to help timing).
set ila_probes {
    {1 0} {1 0} {2 0} {2 0} {2 0} {2 0}
    {2 0} {32 1} {15 1} {64 1} {15 1} {64 1}
    {2 0} {32 1} {15 1} {64 1} {15 1} {64 1}
}

set ila_config [list \
  CONFIG.C_NUM_OF_PROBES [llength $ila_probes] \
  CONFIG.C_DATA_DEPTH {4096} \
  CONFIG.C_INPUT_PIPE_STAGES {2} \
]
set i 0
foreach probe $ila_probes {
    lappend ila_config CONFIG.C_PROBE${i}_WIDTH [lindex $probe 0] CONFIG.C_PROBE${i}_TYPE [lindex $probe 1]
    incr i
}
set_property -dict $ila_config [get_ips ila_0]
