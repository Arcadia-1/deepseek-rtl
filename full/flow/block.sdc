# ICS55 NLDM uses ns and pF. Pre-layout engineering budgets, ideal clock.
create_clock -name core -period $::env(PERIOD) [get_ports clk]
# Explicit design limit. The public Liberty views need not set a default.
set_max_fanout 16 [current_design]
set signals {}
foreach pin [all_inputs] {
    if {[get_full_name $pin] ne "clk"} { lappend signals $pin }
}
set_clock_uncertainty -setup 0.10 [get_clocks core]
set_clock_uncertainty -hold 0.03 [get_clocks core]
set_driving_cell -lib_cell BUFX2_9TSVT $signals
set_input_delay -clock core -max 0.30 $signals
set_input_delay -clock core -min 0.10 $signals
set_output_delay -clock core -max 0.30 [all_outputs]
set_output_delay -clock core -min -0.05 [all_outputs]
set_load 0.005 [all_outputs]
