source "${CMAKE_SOURCE_DIR}/build/base.tcl" -notrace

set project     "HBMBringupAU280"
set project_dir "$build_dir/$project"

open_project "$project_dir/$project.xpr"

reset_run synth_1
reset_run impl_1

puts "**** Launching synthesis ..."
puts "****"

launch_runs synth_1 -jobs 16
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] != "100%"} {
	puts "**** CERR: Synthesis failed"
	puts "****"
	exit 1
} else {
	puts "**** Synthesis passed"
	puts "****"
}

launch_runs impl_1 -to_step write_bitstream -jobs 16
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] != "100%"} {
	puts "**** CERR: Implementation failed"
	puts "****"
	exit 1
} else {
	puts "**** Implementation passed"
	puts "****"
}

# Bitstream and debug probes
file mkdir "$build_dir/bitstreams"
foreach f [glob -nocomplain "$project_dir/$project.runs/impl_1/*.bit" "$project_dir/$project.runs/impl_1/*.ltx"] {
    file copy -force $f "$build_dir/bitstreams"
}

exit 0
