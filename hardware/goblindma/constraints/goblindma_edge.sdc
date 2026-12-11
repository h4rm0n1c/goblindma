# Clock-crossing constraints of the video DMA edge (goblindma_edge).
#
# Source it after the clocks are created, with goblindma_edge_scope set to a
# pattern matching the goblindma_edge instance (default *goblindma_edge_i). Follows the
# repository's DDR line-fabric convention (scripts/build-catapult-diag.sh):
# no clock-group cuts; each Gray bus and bundled word is relaxed for
# clock-relative analysis (max 100 / min -100 ns; a false path would make
# Quartus ignore the skew constraint) and bounded by raw net delay and
# bit-to-bit skew instead; only the first stage of a toggle or level
# synchroniser is cut. docs/GOBLINDMA_REVIEW.md 2.7, docs/GOBLINDMA_EDGE.md.

if {![info exists goblindma_edge_scope]} { set goblindma_edge_scope {*goblindma_edge_i} }

proc goblindma_edge_regs {pattern} {
    set c [get_registers -nowarn $pattern]
    if {[get_collection_size $c] == 0} { error "goblindma_edge.sdc: no registers match $pattern" }
    return $c
}

# Gray pointers of every async_fifo (2 ns: half the 250 MHz period).
foreach fifo {rd_fifo wh_fifo wd_fifo ev_fifo kill_fifo rq_fifo cp_fifo} {
    foreach {src dst} {wptr_gray wptr_gray_r1 rptr_gray rptr_gray_w1} {
        set from [goblindma_edge_regs "${goblindma_edge_scope}|${fifo}|${src}[*]"]
        set to   [goblindma_edge_regs "${goblindma_edge_scope}|${fifo}|${dst}[*]"]
        set_max_delay -from $from -to $to 100.000
        set_min_delay -from $from -to $to -100.000
        set_net_delay -max 2.000 -from $from -to $to
        set_max_skew -from $from -to $to 2.000
    }
    # Reset: the FIFO's reset is the AND of both domains' resets; only its
    # per-side release stages see the other domain.
    set_false_path -to [goblindma_edge_regs "${goblindma_edge_scope}|${fifo}|wr_rst1 ${goblindma_edge_scope}|${fifo}|wr_rst2 ${goblindma_edge_scope}|${fifo}|rd_rst1 ${goblindma_edge_scope}|${fifo}|rd_rst2"]
}

# Quasi-static and slowly changing words (word_mirror_cdc): cut the toggles
# into their first synchroniser stage; bound the bundled word, which is
# sampled at least two destination edges after it is stable.
# posted_mirror (v1.5): posted packets sent, 250 -> 200, for reset acknowledgement.
foreach mirror {counters_mirror cred_mirror busdev_mirror cfg_mirror posted_mirror} {
    set_false_path -from [goblindma_edge_regs "${goblindma_edge_scope}|${mirror}|request_toggle"] \
                   -to   [goblindma_edge_regs "${goblindma_edge_scope}|${mirror}|request_sync1"]
    set_false_path -from [goblindma_edge_regs "${goblindma_edge_scope}|${mirror}|acknowledgment_toggle"] \
                   -to   [goblindma_edge_regs "${goblindma_edge_scope}|${mirror}|acknowledgment_sync1"]
    set from [goblindma_edge_regs "${goblindma_edge_scope}|${mirror}|held_word[*]"]
    set to   [goblindma_edge_regs "${goblindma_edge_scope}|${mirror}|destination_word[*]"]
    set_max_delay -from $from -to $to 100.000
    set_min_delay -from $from -to $to -100.000
    set_net_delay -max 2.000 -from $from -to $to
}

# edge_idle level synchroniser into 200 MHz.
set_false_path -from [goblindma_edge_regs "${goblindma_edge_scope}|idle250"] \
               -to   [goblindma_edge_regs "${goblindma_edge_scope}|idle_s1"]

# Platform event MSI (2.5 step 6), goblindma_ctrl 125 -> edge 250: cut the
# toggle into its first stage; the vector is held from one toggle to the
# next and sampled on the detected edge (at least two 250 MHz edges later),
# so bound it like a mirror word.
# evt_s1 has no other input. The vector is bounded only where its source
# register is known (goblindma_ctrl, in goblindma_top builds).
set_false_path -to [goblindma_edge_regs "${goblindma_edge_scope}|evt_s1"]
if {[info exists goblindma_ctrl_scope]
    && [get_collection_size [get_registers -nowarn "${goblindma_ctrl_scope}|evt_vec[*]"]] > 0} {
    set from [goblindma_edge_regs "${goblindma_ctrl_scope}|evt_vec[*]"]
    set to   [goblindma_edge_regs "${goblindma_edge_scope}|evt_num250[*]"]
    set_max_delay -from $from -to $to 100.000
    set_min_delay -from $from -to $to -100.000
    set_net_delay -max 2.000 -from $from -to $to
}
