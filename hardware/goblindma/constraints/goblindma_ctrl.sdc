# Clock-crossing constraints of the video DMA register block (goblindma_ctrl).
#
# Source it after the clocks are created, with goblindma_ctrl_scope set to a
# pattern matching the goblindma_ctrl instance (default *goblindma_top:*|goblindma_ctrl:*).
# Same convention as goblindma_edge.sdc: no clock-group cuts; the bundled word of
# each word_mirror_cdc is relaxed for clock-relative analysis (max 100 /
# min -100 ns) and bounded by raw net delay; only the first stage of each
# toggle synchroniser is cut. docs/GOBLINDMA_CTRL.md.

if {![info exists goblindma_ctrl_scope]} { set goblindma_ctrl_scope {*goblindma_ctrl:*} }

proc goblindma_ctrl_regs {pattern} {
    set c [get_registers -nowarn $pattern]
    if {[get_collection_size $c] == 0} { error "goblindma_ctrl.sdc: no registers match $pattern" }
    return $c
}

# ctrl_mirror: 125 -> 200 (configuration, enables, resets, doorbells).
# status_mirror: 200 -> 125 (engine status). 2 ns: well under the 5 ns
# destination period; the word is sampled two destination edges after the
# request toggle is synchronised.
foreach mirror {ctrl_mirror status_mirror} {
    set_false_path -from [goblindma_ctrl_regs "${goblindma_ctrl_scope}|${mirror}|request_toggle"] \
                   -to   [goblindma_ctrl_regs "${goblindma_ctrl_scope}|${mirror}|request_sync1"]
    set_false_path -from [goblindma_ctrl_regs "${goblindma_ctrl_scope}|${mirror}|acknowledgment_toggle"] \
                   -to   [goblindma_ctrl_regs "${goblindma_ctrl_scope}|${mirror}|acknowledgment_sync1"]
    set from [goblindma_ctrl_regs "${goblindma_ctrl_scope}|${mirror}|held_word[*]"]
    set to   [goblindma_ctrl_regs "${goblindma_ctrl_scope}|${mirror}|destination_word[*]"]
    set_max_delay -from $from -to $to 100.000
    set_min_delay -from $from -to $to -100.000
    set_net_delay -max 2.000 -from $from -to $to
}
