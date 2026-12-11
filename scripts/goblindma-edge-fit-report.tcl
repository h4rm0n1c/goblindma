# quartus_sta -t goblindma-edge-fit-report.tcl <revision>: slack summary per clock
# for the standalone goblindma_edge fit, plus the worst paths into sta-paths.txt.
set rev [lindex $quartus(args) 0]
project_open $rev -revision $rev
create_timing_netlist
read_sdc
update_timing_netlist
foreach corner [get_available_operating_conditions] {
    if {[catch {set_operating_conditions $corner}]} { continue }
    update_timing_netlist
    foreach clk {clk250 clk200 clk125} {
        foreach kind {setup hold recovery removal} {
            set r [lindex [report_timing -to_clock $clk -$kind -npaths 1 -nworst 1 -quiet] 1]
            if {$r eq ""} { set r "none" }
            puts "GOBLINDMA_FIT corner=$corner clock=$clk $kind=$r"
        }
    }
    report_timing -setup -npaths 30 -detail summary -file sta-paths-$corner.txt -quiet
    report_timing -hold -npaths 10 -detail summary -file sta-hold-$corner.txt -quiet
}
report_ucp -summary -file sta-unconstrained-summary.txt
report_ucp -file sta-unconstrained.txt
report_net_delay -file sta-net-delay.txt
report_max_skew -file sta-max-skew.txt -detail summary
report_clock_transfers -file sta-transfers.txt
delete_timing_netlist
project_close
