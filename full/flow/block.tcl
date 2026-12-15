read_liberty $::env(CORNER).lib
if {$::env(DS_MODE) eq "blocks" && $::env(TOP) in {ds_dense ds_axi_stream ds_stack_ram}} {
    read_liberty $::env(TOP)-mem-$::env(CORNER).lib
}
read_verilog $::env(TOP).v
link_design $::env(TOP)
read_sdc block.sdc
puts "DS_SCOPE $::env(DS_MODE)"
check_setup -verbose
report_checks -path_delay max -digits 4
report_checks -path_delay min -digits 4
report_worst_slack -digits 4
report_tns -max -digits 4
report_tns -min -digits 4
report_check_types -max_slew -max_capacitance -max_fanout -violators -digits 4
# Use the pin counts in the pinned OpenSTA API, independent of wrapping,
# display precision or the number of detailed paths printed above.
puts "DS_DRC max_slew [sta::max_slew_violation_count]"
puts "DS_DRC max_capacitance [sta::max_capacitance_violation_count]"
puts "DS_DRC max_fanout [sta::max_fanout_violation_count]"
report_power -digits 5
exit
