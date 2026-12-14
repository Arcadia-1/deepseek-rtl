read_liberty $::env(CORNER).lib
if {$::env(TOP) in {ds_dense ds_axi_stream}} {
    read_liberty $::env(TOP)-mem-$::env(CORNER).lib
}
read_verilog $::env(TOP).v
link_design $::env(TOP)
read_sdc block.sdc
check_setup -verbose
report_checks -path_delay max -digits 4
report_checks -path_delay min -digits 4
report_worst_slack -digits 4
report_tns -max -digits 4
report_tns -min -digits 4
report_power -digits 5
exit
