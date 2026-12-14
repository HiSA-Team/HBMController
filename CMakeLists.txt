cmake_minimum_required(VERSION 3.22)
project(HBMController)

set(CMAKE_MODULE_PATH ${CMAKE_MODULE_PATH} ${CMAKE_SOURCE_DIR}/cmake)

# Find Vivado
find_package(Vivado REQUIRED)
if (NOT VIVADO_FOUND)
   message(FATAL_ERROR "Vivado not found.")
endif()

# Check the board name
# Build for Alveo U50
if(FDEV_NAME STREQUAL "au50")
    set(PART xcu50-fsvh2104-2-e CACHE STRING "FPGA device.")
    set(BOARD_PART xilinx.com:au50:part0:1.3 CACHE STRING "Board.")
    set(REDUCED_BOARD_PART au50 CACHE STRING "Reduced board.")
# Build for Alveo U280 as default
else() # (FDEV_NAME STREQUAL "au280") 
    set(PART xcu280-fsvh2892-2L-e CACHE STRING "FPGA device.")
    set(BOARD_PART xilinx.com:au280:part0:1.2 CACHE STRING "Board.")
    set(REDUCED_BOARD_PART au280 CACHE STRING "Reduced board.")
endif()

if ( NOT N_CHANNELS )
 set( N_CHANNELS 1 CACHE STRING "Number of HBM channels" )
endif()

if ( NOT ADDRESS_MAPPING )
 set( ADDRESS_MAPPING 1 CACHE STRING "Address mapping policy" )
endif()

if ( NOT DEBUG )
 set( DEBUG 0 CACHE STRING "Debug" )
endif()



# Configure files
# file(MAKE_DIRECTORY "./build")
configure_file(${CMAKE_SOURCE_DIR}/scripts/base.tcl ${CMAKE_SOURCE_DIR}/build/base.tcl)
configure_file(${CMAKE_SOURCE_DIR}/scripts/build_project.tcl ${CMAKE_SOURCE_DIR}/build/build_design.tcl)
configure_file(${CMAKE_SOURCE_DIR}/scripts/compile.tcl ${CMAKE_SOURCE_DIR}/build/compile.tcl)
configure_file(${CMAKE_SOURCE_DIR}/ips/build_hbm_phy.tcl ${CMAKE_SOURCE_DIR}/build/build_hbm_phy.tcl)
configure_file(${CMAKE_SOURCE_DIR}/scripts/build_hbm_controller.tcl ${CMAKE_SOURCE_DIR}/build/build_hbm_controller.tcl)
configure_file(${CMAKE_SOURCE_DIR}/scripts/configure_synth_option.tcl ${CMAKE_SOURCE_DIR}/build/configure_synth_option.tcl)
configure_file(${CMAKE_SOURCE_DIR}/scripts/configure_questa_simulator.tcl ${CMAKE_SOURCE_DIR}/build/configure_questa_simulator.tcl)
configure_file(${CMAKE_SOURCE_DIR}/scripts/bringup_au280_project.tcl ${CMAKE_SOURCE_DIR}/build/bringup_au280_project.tcl)
configure_file(${CMAKE_SOURCE_DIR}/scripts/bringup_au280_compile.tcl ${CMAKE_SOURCE_DIR}/build/bringup_au280_compile.tcl)

# Generate targets
add_custom_target(HBMController COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_SOURCE_DIR}/build/build_design.tcl -notrace -nolog -nojournal)
add_custom_target(compile COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_SOURCE_DIR}/build/compile.tcl -notrace -nolog -nojournal)

# Bring-up top for the Alveo U280 (src/rtl/boards/au280), a project of its own
add_custom_target(bringup_au280 COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_SOURCE_DIR}/build/bringup_au280_project.tcl -notrace -nolog -nojournal)
add_custom_target(bringup_au280_compile COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_SOURCE_DIR}/build/bringup_au280_compile.tcl -notrace -nolog -nojournal)
