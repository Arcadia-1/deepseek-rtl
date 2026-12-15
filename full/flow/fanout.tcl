# Positive and negative controls use the same real buffer and design SDC.
read_liberty tt.lib
read_verilog fanout.v
link_design fanout
read_sdc block.sdc
report_check_types -max_fanout -violators
puts "DS_FANOUT_CONTROL [sta::max_fanout_violation_count]"
exit
