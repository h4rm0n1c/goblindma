#!/usr/bin/env python3
"""Cycle-level throughput model of the Catapult video DMA (v1 as built, v2 as designed).

Standard library only. Two clocks are stepped on a 1 ns grid: the HIP clock
(250 MHz, 4 ns) and the engine clock (200 MHz, 5 ns). Only byte counts move;
no payload is modelled.

What is ported literally from source (v1):
  * tests/goblindma/goblindma_hip_bfm.sv completer: one random pick per HIP cycle while
    fewer than 8 beats are queued, RCB-aligned random segment growth (2/3 per
    extra RCB up to MPS), ready_at, and the RX driver's idle percentage
    (rx_gap_pct, 25 in the unmodified +perf bench).
  * hardware/goblindma/rtl/goblindma_edge_tx.sv packet cadence: grant, beats, 3 settle.
  * hardware/goblindma/rtl/goblindma_engine.sv: tag pool, registered first-free tag,
    registered admission, every-other-cycle grants, reorder RAM read pipe,
    posted-stream FSM.
  * hardware/goblindma/rtl/goblindma_channel.sv: descriptor FSM and both data movers,
    register by register. `fixed=False` reconstructs the pre-fix movers from
    docs/GOBLINDMA_ENGINE.md "Throughput" (the old RTL was not preserved).
  * tests/goblindma/goblindma_engine_tb.sv DDR model latencies and the +perf sequence.

What is approximated (constants below): clock-crossing visibility (async_fifo
is 2 synchroniser stages + count/fetch registers), the RX rank depth, the
doorbell path through the 125 MHz register block.
"""
import random
from collections import deque

HIP_NS = 4          # 250 MHz
ENG_NS = 5          # 200 MHz
X_TO_HIP = 5        # eng -> hip visibility, HIP cycles (sync 2 + count + ok regs)
X_TO_ENG = 4        # hip -> eng visibility, engine cycles
RX_RANKS = 5        # R0..R4 before the event push
TX_TO_BFM = 3       # tx_st register + model sampling
DOORBELL_ENG = 20   # MMIO doorbell: rx ranks + rq_fifo + 125 MHz block + mirror
KO_CPLH, KO_CPLD = 195, 773


class Cfg:
    def __init__(self, mps=128, mrrs=512, lat=40, rx_gap_pct=25, seed=7,
                 ddr_page_stall=0, cpl_random=True, tags=32, in_order=False, cpl_max=None):
        self.mps, self.mrrs, self.lat = mps, mrrs, lat
        self.rx_gap_pct, self.seed = rx_gap_pct, seed
        self.ddr_page_stall = ddr_page_stall    # engine cycles ln_ready is low at each 4 KiB page
        self.cpl_random = cpl_random            # False: completions are always MPS-sized
        self.tags = tags
        self.cpl_max = cpl_max or mps           # largest completion the host sends (bytes)
        self.in_order = in_order                # True: the host serves the oldest read first
                                                # (card conditions); False: the bench's random pick


class Xfifo:
    """Clock-crossing FIFO: an item is visible `delay_ns` after its push."""
    def __init__(self, delay_ns, depth=1 << 30):
        self.q, self.delay, self.depth = deque(), delay_ns, depth

    def push(self, t, item):
        self.q.append((t + self.delay, item))

    def full(self):
        return len(self.q) >= self.depth

    def visible(self, t):
        n = 0
        for due, _ in self.q:
            if due > t:
                break
            n += 1
        return n

    def head(self, t):
        return self.q[0][1] if self.q and self.q[0][0] <= t else None

    def pop(self):
        return self.q.popleft()[1]

    def __len__(self):
        return len(self.q)


# --------------------------------------------------------------------------
# Host: root-port model (BFM) + ring driver, HIP clock
# --------------------------------------------------------------------------
class Host:
    def __init__(self, cfg, ev_fifo):
        self.cfg, self.rng = cfg, random.Random(cfg.seed)
        self.cycle = 0
        self.pending = []            # [tag, addr, remaining, ready_at, rows_total]
        self.rxq = deque()           # beats; the eop beat carries the event
        self.rx_pipe = deque()       # (due_cycle, event)
        self.tx_pipe = deque()       # (due_cycle, packet)
        self.ev_fifo = ev_fifo
        self.on_write = None         # callback(kind, nbytes, t)
        self.stats = dict(cpl=0, cpl_bytes=0, rx_beats=0, rx_idle_empty=0, pick_miss=0)

    def tx(self, pkt, extra=0):
        self.tx_pipe.append((self.cycle + TX_TO_BFM + extra, pkt))

    def mmio(self):
        self.rxq.append(None)        # a doorbell write is one RX beat

    def step(self, t):
        cfg = self.cfg
        while self.tx_pipe and self.tx_pipe[0][0] <= self.cycle:
            _, p = self.tx_pipe.popleft()
            if p[0] == 'rd':
                _, tag, addr, nbytes = p
                self.pending.append([tag, addr, nbytes, self.cycle + cfg.lat, nbytes // 32])
            else:
                self.on_write(p[1], p[2], t)
        # completer
        if self.pending and len(self.rxq) < 8:
            i = 0 if cfg.in_order else self.rng.randrange(len(self.pending))
            r = self.pending[i]
            if self.cycle >= r[3]:
                seg = 64 - r[1] % 64
                if cfg.cpl_random:
                    while seg + 64 <= cfg.cpl_max and seg + 64 <= r[2] and self.rng.randrange(3) != 0:
                        seg += 64
                else:
                    seg = min(cfg.cpl_max, r[2])
                seg = min(seg, r[2])
                first_row = r[4] - r[2] // 32
                beats = (4 + seg // 4 + 7) // 8          # 3 DW header + pad + data
                for _ in range(beats - 1):
                    self.rxq.append(None)
                r[1] += seg
                r[2] -= seg
                self.rxq.append((r[0], first_row, seg // 32, r[2] == 0))
                r[3] = self.cycle + self.rng.randrange(4)
                self.stats['cpl'] += 1
                self.stats['cpl_bytes'] += seg
                if r[2] == 0:
                    self.pending.pop(i)
            else:
                self.stats['pick_miss'] += 1
        # RX driver
        if self.rxq:
            if self.rng.randrange(100) >= cfg.rx_gap_pct:
                b = self.rxq.popleft()
                self.stats['rx_beats'] += 1
                if b is not None:
                    self.rx_pipe.append((self.cycle + RX_RANKS, b))
        elif self.pending:
            self.stats['rx_idle_empty'] += 1
        while self.rx_pipe and self.rx_pipe[0][0] <= self.cycle:
            self.ev_fifo.push(t, self.rx_pipe.popleft()[1])
        self.cycle += 1


# --------------------------------------------------------------------------
# v1 edge TX former (HIP clock)
# --------------------------------------------------------------------------
class EdgeTxV1:
    def __init__(self, host, rd_fifo, wh_fifo, wd_fifo, settle=4):
        self.host, self.rd, self.wh, self.wd = host, rd_fifo, wh_fifo, wd_fifo
        self.busy_until = 0
        self.prefer_rd = False
        self.beats = 0
        self.settle = settle         # grant + 3 settle cycles in the RTL; 0 = what-if

    def step(self, t):
        c = self.host.cycle
        if c < self.busy_until:
            return
        h = self.wh.head(t)
        wr_ok = h is not None and self.wd.visible(t) >= h[1]
        rd_ok = self.rd.head(t) is not None
        if wr_ok and (not rd_ok or not self.prefer_rd):
            self.wh.pop()
            for _ in range(h[1]):
                self.wd.pop()
            nb = 1 if h[0].startswith('cq') else h[1] + 1
            self.host.tx(('wr', h[0], h[2]), nb)
            self.prefer_rd = True
        elif rd_ok:
            r = self.rd.pop()
            nb = 1
            self.host.tx(('rd',) + r, nb)
            self.prefer_rd = False
        else:
            return
        self.beats += nb
        self.busy_until = c + nb + self.settle


# --------------------------------------------------------------------------
# DDR model of the bench (engine clock)
# --------------------------------------------------------------------------
class Ddr:
    def __init__(self, cfg, rng):
        self.cfg, self.rng = cfg, rng
        self.wq, self.rq = deque(), deque()
        self.wdone = 0               # registered pulse (count 0/1)
        self.rvalid = False
        self.stall = 0
        self.lines = 0

    def ready(self):
        return self.stall == 0

    def accept(self, cyc, write):
        if write:
            self.wq.append(cyc + 5 + self.rng.randrange(20))
        else:
            self.rq.append(cyc + 8 + self.rng.randrange(30))
        self.lines += 1
        if self.cfg.ddr_page_stall and self.lines % 64 == 0:
            self.stall = self.cfg.ddr_page_stall

    def step(self, cyc, rtake):
        """rtake: the engine took the presented read response this cycle."""
        if self.stall:
            self.stall -= 1
        self.wdone = 0
        if self.wq and self.wq[0] <= cyc:
            self.wq.popleft()
            self.wdone = 1
        was = self.rvalid
        if was and rtake:
            self.rvalid = False
        if (not was or rtake) and self.rq and self.rq[0] <= cyc:
            self.rq.popleft()
            self.rvalid = True


# --------------------------------------------------------------------------
# v1 engine + one active channel (engine clock), register-level port
# --------------------------------------------------------------------------
class EngineV1:
    IDLE, FETCH, FWAIT, FREAD, FDATA, CHECK, DATA, CQ = range(8)

    def __init__(self, cfg, c2h, fixed, host, t_fifos, ddr):
        self.cfg, self.c2h, self.fixed, self.host, self.ddr = cfg, c2h, fixed, host, ddr
        self.rd_fifo, self.wh_fifo, self.wd_fifo, self.ev_fifo = t_fifos
        self.read_rows = {128: 4, 256: 8}.get(cfg.mrrs, 16)
        self.packet_rows = 4 if cfg.mps == 128 else 8
        self.cyc = 0
        self.sq = deque()            # visible descriptors (lengths in rows)
        self.sq_pipe = deque()       # (due cycle, rows)
        s = self
        s.state = s.IDLE
        s.rq_valid = False; s.rq_rows = 0; s.rq_fetch = False
        s.alloc = set(); s.ff_ok = False; s.ff_tag = 0; s.blk = False
        s.adm_ok = False; s.cplh = 0; s.cpld = 0
        s.t_rows = {}
        s.free_q = None              # registered free (tag)
        s.done_q = None              # registered done (tag)
        s.done_bm = set()
        s.ftag = None
        s.len_rows = 0; s.issued = 0; s.done_rows = 0
        s.ofifo = deque()
        s.rel_row = 0; s.rel_got = 0; s.lines_res = 0
        s.lines_cap = 2              # RTL: two lines reserved at most; larger = what-if
        s.rr_req = False; s.rr_v = [False, False, False]
        s.asm_half = False; s.asm_full = False
        s.ln_valid = False; s.wr_out = 0
        # C2H
        s.st_count = 0; s.st_wr_valid = False
        s.hold_full = False; s.hold_half = False
        s.rd_out = 0; s.rows_res = 0
        s.pp_valid = False; s.pp_rows = 0; s.pp_half = False
        # posted FSM
        s.pstate = 0; s.p_left = 0; s.p_rows = 0; s.p_half = False
        s.ddr_stall = 0; s.ddr_active = 0
        s.post_lock = None

    def submit(self, nbytes):
        self.sq_pipe.append((self.cyc + DOORBELL_ENG, nbytes // 32))
        self.host.mmio()

    def step(self, t):
        s = self
        cyc = s.cyc
        while s.sq_pipe and s.sq_pipe[0][0] <= cyc:
            s.sq.append(s.sq_pipe.popleft()[1])
        # ---------------- combinational view of the current state
        rd_ready = not s.rd_fifo.full()
        grant = s.rq_valid and s.adm_ok and s.ff_ok and rd_ready and not s.blk
        g_tag = s.ff_tag
        rr_gnt = s.rr_req
        rr_dvalid = s.rr_v[2]
        ev = s.ev_fifo.head(t)
        lock = s.post_lock           # both channels share one posted-stream FSM (duplex model)
        pp_grant = s.pstate == 0 and s.pp_valid and (lock is None or lock[0] in (None, s))
        wd_ready = not s.wd_fifo.full()
        wh_ready = not s.wh_fifo.full()
        pr_valid = s.st_count > 0
        wd_valid = s.pstate == 1 and (s.p_half or pr_valid)
        pr_pop = s.pstate == 1 and not s.p_half and wd_ready and pr_valid
        ln_ready = s.ddr.ready()
        ln_fire = s.ln_valid and ln_ready
        st_wr_ready = s.st_count < 512
        data = s.state == s.DATA
        if s.ln_valid and not ln_ready:
            s.ddr_stall += 1         # BAR2 DDR_STALL as wired in goblindma_engine.sv
        if data:
            s.ddr_active += 1        # BAR2 DDR_ACTIVE (a channel in its data phase)
        # ---------------- engine registers
        n_alloc = set(s.alloc)
        n_cplh, n_cpld = s.cplh, s.cpld
        if grant:
            n_alloc.add(g_tag)
            h = (s.rq_rows + 1) // 2
            n_cplh += h; n_cpld += 2 * s.rq_rows
            s.t_rows[g_tag] = s.rq_rows
            s.rd_fifo.push(t, (g_tag, 0, 32 * s.rq_rows))
        if s.free_q is not None:
            n_alloc.discard(s.free_q)
            r = s.t_rows[s.free_q]
            n_cplh -= (r + 1) // 2; n_cpld -= 2 * r
        n_ff_ok, n_ff_tag = False, 0
        for i in range(s.cfg.tags):
            if i not in s.alloc:
                n_ff_ok, n_ff_tag = True, i
                break
        h_req = (s.rq_rows + 1) // 2
        n_adm = s.cplh + h_req <= KO_CPLH and s.cpld + 2 * s.rq_rows <= KO_CPLD
        n_done_q = None
        if ev is not None:
            s.ev_fifo.pop()
            if ev[3]:
                n_done_q = ev[0]
        n_rr_v = [s.rr_req, s.rr_v[0], s.rr_v[1]]
        # posted FSM
        n_pstate, n_p_left = s.pstate, s.p_left
        if s.pstate == 0:
            if pp_grant:
                if lock is not None:
                    lock[0] = s
                s.p_rows, s.p_half = s.pp_rows, s.pp_half
                n_p_left = 1 if s.pp_half else s.pp_rows
                n_pstate = 1
        elif s.pstate == 1:
            if wd_valid and wd_ready:
                s.wd_fifo.push(t, 1)
                n_p_left = s.p_left - 1
                if s.p_left == 1:
                    n_pstate = 2
        elif wh_ready:
            s.wh_fifo.push(t, ('cq', 1, 16) if s.p_half else ('data', s.p_rows, 32 * s.p_rows))
            n_pstate = 0
            if lock is not None:
                lock[0] = None
        # ---------------- channel registers
        n_free = None
        n_state = s.state
        n_rq_valid, n_rr_req = s.rq_valid, s.rr_req
        n_pp_valid = s.pp_valid
        n_done_bm = s.done_bm
        if s.done_q is not None:
            n_done_bm.add(s.done_q)
        if s.state == s.IDLE:
            if s.sq:
                n_rq_valid = True; s.rq_rows = 1; s.rq_fetch = True
                n_state = s.FETCH
        elif s.state == s.FETCH:
            if grant:
                n_rq_valid = False; s.ftag = g_tag; n_state = s.FWAIT
        elif s.state == s.FWAIT:
            if s.done_q is not None and s.done_q == s.ftag:
                n_rr_req = True; n_state = s.FREAD
        elif s.state == s.FREAD:
            if rr_gnt:
                n_rr_req = False; n_state = s.FDATA
        elif s.state == s.FDATA:
            if rr_dvalid:
                n_done_bm.discard(s.ftag); n_free = s.ftag; n_state = s.CHECK
        elif s.state == s.CHECK:
            s.len_rows = s.sq[0]; s.issued = 0; s.done_rows = 0
            n_state = s.DATA
        elif s.state == s.DATA:
            fin = (s.done_rows == s.len_rows and s.rows_res == 0) if s.c2h else \
                  (s.done_rows == s.len_rows and s.wr_out == 0 and not s.ln_valid)
            if fin:
                n_state = s.CQ
        elif s.state == s.CQ:
            if not s.pp_valid:
                n_pp_valid = True; s.pp_rows = 1; s.pp_half = True
            elif pp_grant:
                n_pp_valid = False
                s.sq.popleft()
                n_state = s.IDLE
        if data and not s.c2h:
            # ---- H2C mover
            n_wr_out = s.wr_out + (1 if ln_fire else 0) - s.ddr.wdone
            if s.rq_valid and grant:
                n_rq_valid = False
                s.ofifo.append((g_tag, s.rq_rows))
                s.issued += s.rq_rows
            elif not s.rq_valid and s.issued != s.len_rows and len(s.ofifo) < 32:
                n_rq_valid = True
                s.rq_rows = min(s.read_rows, s.len_rows - s.issued); s.rq_fetch = False
            head = s.ofifo[0] if s.ofifo else None
            head_ready = head is not None and head[0] in s.done_bm
            o_rows = head[1] if head else 0
            pop = head_ready and rr_dvalid and s.rel_got + 1 == o_rows
            rel_issue = head_ready and not s.rr_req and s.rel_row != o_rows \
                and (s.rel_row & 1 or s.lines_res < s.lines_cap)
            row1 = s.rel_row + 1
            rel_cont = s.fixed and s.rr_req and rr_gnt and head is not None and row1 != o_rows \
                and (row1 & 1 or s.lines_res < s.lines_cap)
            inc = (rel_issue and not s.rel_row & 1) or (rel_cont and not row1 & 1)
            n_rel_row, n_rel_got = s.rel_row, s.rel_got
            if pop:
                s.ofifo.popleft()
                n_rel_row = 0; n_rel_got = 0
                n_done_bm.discard(head[0]); n_free = head[0]
            else:
                if s.rr_req and rr_gnt:
                    n_rr_req = bool(rel_cont); n_rel_row = row1
                elif rel_issue:
                    n_rr_req = True
                if rr_dvalid:
                    n_rel_got = s.rel_got + 1
            n_lines_res = s.lines_res + (1 if inc else 0) - (1 if ln_fire else 0)
            n_asm_half, n_asm_full, n_ln_valid = s.asm_half, s.asm_full, s.ln_valid
            if rr_dvalid:
                if not s.asm_half:
                    n_asm_half = True
                else:
                    n_asm_half = False; n_asm_full = True
            if ln_fire:
                n_ln_valid = False
                s.done_rows += 2
                s.ddr.accept(cyc, True)
            if s.asm_full and (not s.ln_valid or ln_ready):
                n_ln_valid = True; n_asm_full = False
            s.rel_row, s.rel_got, s.lines_res = n_rel_row, n_rel_got, n_lines_res
            s.asm_half, s.asm_full, s.ln_valid, s.wr_out = n_asm_half, n_asm_full, n_ln_valid, n_wr_out
            s.ddr.step(cyc, False)
        elif not s.c2h:
            s.wr_out += -s.ddr.wdone
            s.ddr.step(cyc, False)
        if s.c2h:
            # ---- C2H mover
            if s.fixed:
                hold_take = s.hold_full and st_wr_ready and data
                ln_rready = not s.hold_full or (hold_take and s.hold_half)
            else:
                hold_take = s.hold_full and st_wr_ready and data and not s.st_wr_valid
                ln_rready = not s.hold_full
            rtake = s.ddr.rvalid and ln_rready
            n_st = s.st_count + (1 if s.st_wr_valid else 0) - (1 if pr_pop else 0)
            n_st_wr = False
            n_ln_valid = s.ln_valid
            n_hold_full, n_hold_half = s.hold_full, s.hold_half
            n_rows_res = s.rows_res - (1 if pr_pop else 0)
            if data:
                room = 2 * s.rd_out + 4 <= 512 - s.st_count
                if ln_fire:
                    n_ln_valid = False; s.issued += 2
                    s.ddr.accept(cyc, False)
                elif not s.ln_valid and s.issued != s.len_rows and room:
                    n_ln_valid = True
                s.rd_out += (1 if ln_fire else 0) - (1 if rtake else 0)
                if hold_take:
                    n_st_wr = True
                    n_hold_half = not s.hold_half
                    if s.hold_half:
                        n_hold_full = False
                if rtake:
                    n_hold_full = True; n_hold_half = False
                st_unres = s.st_count - s.rows_res
                nxt = min(s.packet_rows, s.len_rows - s.done_rows)
                if s.pp_valid and pp_grant:
                    n_pp_valid = False
                    s.done_rows += s.pp_rows
                    n_rows_res += s.pp_rows
                elif not s.pp_valid and s.done_rows != s.len_rows and st_unres >= nxt:
                    n_pp_valid = True; s.pp_rows = nxt; s.pp_half = False
            s.st_count, s.st_wr_valid = n_st, n_st_wr
            s.ln_valid, s.hold_full, s.hold_half, s.rows_res = n_ln_valid, n_hold_full, n_hold_half, n_rows_res
            s.ddr.step(cyc, rtake)
        # ---------------- commit
        s.alloc, s.cplh, s.cpld = n_alloc, n_cplh, n_cpld
        s.ff_ok, s.ff_tag, s.adm_ok, s.blk = n_ff_ok, n_ff_tag, n_adm, grant
        s.free_q, s.done_q = n_free, n_done_q
        s.rr_v, s.rr_req = n_rr_v, n_rr_req
        s.pstate, s.p_left = n_pstate, n_p_left
        s.state, s.rq_valid, s.pp_valid = n_state, n_rq_valid, n_pp_valid
        s.cyc += 1


# --------------------------------------------------------------------------
# v2 edge TX former: continuous, packets back to back (HIP clock)
# --------------------------------------------------------------------------
class EdgeTxV2:
    """One packet FIFO for posted writes (512-bit lines + a header word per
    packet) and one record FIFO for reads. A prepared-header stage decides the
    next packet during the current one, so the eop beat of one packet is
    followed by the sop beat of the next. `idle_beats` models a former that
    cannot do that (sensitivity only)."""
    def __init__(self, host, rd_fifo, wh_fifo, wd_fifo, idle_beats=0):
        self.host, self.rd, self.wh, self.wd = host, rd_fifo, wh_fifo, wd_fifo
        self.busy_until, self.prefer_rd, self.idle = 0, False, idle_beats
        self.beats = 0
        self.stall = dict(no_pkt=0, no_data=0)

    def step(self, t):
        c = self.host.cycle
        if c < self.busy_until:
            return
        h = self.wh.head(t)
        wr_ok = h is not None and self.wd.visible(t) >= h[1]
        rd_ok = self.rd.head(t) is not None
        if wr_ok and (not rd_ok or not self.prefer_rd):
            self.wh.pop()
            for _ in range(h[1]):
                self.wd.pop()
            nb = 1 if h[0] == 'cq' else 2 * h[1] + 1     # h[1] in 64 B lines
            self.host.tx(('wr', h[0], h[2]), nb)
            self.prefer_rd = True
        elif rd_ok:
            self.host.tx(('rd',) + self.rd.pop(), 1)
            nb = 1
            self.prefer_rd = False
        else:
            self.stall['no_data' if h is not None else 'no_pkt'] += 1
            return
        self.beats += nb
        self.busy_until = c + nb + self.idle


# --------------------------------------------------------------------------
# v2 engine, one active channel (engine clock). Stage budgets are parameters.
# --------------------------------------------------------------------------
class V2Params:
    def __init__(self, **kw):
        self.tags = 32               # PCIe tags (the HIP's default; 64 is a HIP option)
        self.slots = 64              # reorder slots of 512 B; a tag is reusable once its
                                     # request is complete, its slot once drained in order
        self.issue_period = 2        # engine cycles per read grant (registered admission)
        self.ev_pipe = 2             # event check stages
        self.ram_lat = 3             # reorder RAM read: address reg, M20K, output reg
        self.tag_bubble = 1          # idle drain cycles when the head tag changes
        self.out_fifo = 16           # lines between the reorder RAM and the DDR port
        self.pf_batch = 8            # descriptors per prefetch read
        self.pf_fifo = 16            # prefetched descriptors per channel
        self.pf_check = 4            # RAM read + check stages after a fetch completes
        self.stage_lines = 16        # C2H staging FIFO (lines, MLAB); whole packets leave it
        self.txq_lines = 512         # 512-bit async FIFO to the edge (lines)
        self.rd_credit = 256         # DDR reads outstanding (lease adapter credit)
        self.tx_idle = 0             # idle beats between packets in the edge former
        self.credit = 'done'         # when a read's CplH/CplD reservation is returned:
                                     #   'drain' v1: when its data has left the reorder RAM
                                     #   'done'  v2: when its last completion has arrived
                                     #   'event' per completion (stricter benches reject this)
        self.early_tag = True        # reuse a tag when its request is complete
        self.width_lines = 1.0       # lines per engine cycle the datapath can move (0.5 = 256-bit)
        self.prefetch = True
        self.__dict__.update(kw)


class EngineV2:
    def __init__(self, cfg, par, c2h, host, t_fifos, ddr):
        self.cfg, self.par, self.c2h, self.host, self.ddr = cfg, par, c2h, host, ddr
        self.rd_fifo, self.wh_fifo, self.wd_fifo, self.ev_fifo = t_fifos
        self.cyc = 0
        self.read_lines = {128: 2, 256: 4}.get(cfg.mrrs, 8)
        self.pkt_lines = 2 if cfg.mps == 128 else 4
        self.sq, self.sq_pipe = deque(), deque()
        self.fetching = None         # (tag, n)
        self.pf_pipe = deque()       # (due, lines)
        self.descs = deque()         # prefetched and checked: lines
        self.inflight = 0            # descriptors fetched, CQ not yet pushed
        self.free = list(range(par.tags))
        self.slots_free = par.slots
        self.t_rows = {}
        self.t_prog = {}
        self.t_uid = {}              # tag -> request id (reorder slot owner)
        self.u_hold = {}
        self.uid = 0
        self.cplh = self.cpld = 0
        self.last_issue = -9
        self.ev_pipe = deque()
        self.done = set()
        self.order = deque()         # (tag, lines, desc_id)
        self.cur = None              # H2C issue: [desc_id, lines_left]
        self.next_id = 0
        self.d_left = {}             # desc_id -> lines not yet acknowledged / posted
        self.retire = deque()        # desc ids in order
        self.drain = None            # [tag, lines_left, desc_id]
        self.bubble = 0
        self.ram_pipe = deque()      # (due, desc_id)
        self.outq = deque()          # lines waiting for DDR: desc_id
        self.ack = deque()           # desc ids of writes at DDR (in order)
        self.acc = 0.0
        # C2H
        self.rd_meta = deque()       # desc id per outstanding DDR read
        self.stage = deque()         # (desc_id, last_line_of_desc)
        self.c_issue = None          # [desc_id, lines_left]
        self.pk = 0                  # lines of the current packet already pushed
        self.stall = dict(no_desc=0, no_tag=0, no_slot=0, no_credit=0, head_wait=0, ddr=0, txq_full=0,
                          stage_empty=0, stage_full=0)
        self.max_out = 0

    def submit(self, nbytes):
        self.sq_pipe.append((self.cyc + DOORBELL_ENG, nbytes // 64))
        self.host.mmio()

    def _admit(self, rows):
        h = (rows + 1) // 2
        return self.cplh + h <= KO_CPLH and self.cpld + 2 * rows <= KO_CPLD

    def _issue_read(self, t, rows):
        tag = self.free.pop(0)
        self.slots_free -= 1
        self.uid += 1
        self.t_uid[tag] = self.uid
        self.t_rows[tag] = rows; self.t_prog[tag] = 0
        self.cplh += (rows + 1) // 2; self.cpld += 2 * rows
        self.rd_fifo.push(t, (tag, 0, 32 * rows))
        self.last_issue = self.cyc
        return self.uid

    def _free_slot(self, uid):
        """The request `uid` has left the reorder RAM (drained in order)."""
        self.slots_free += 1
        tag, rows = self.u_hold.pop(uid)
        if self.par.credit == 'drain':
            self.cplh -= (rows + 1) // 2; self.cpld -= 2 * rows
        if not self.par.early_tag:
            self.free.append(tag)

    def step(self, t):
        s, p, cyc = self, self.par, self.cyc
        while s.sq_pipe and s.sq_pipe[0][0] <= cyc:
            s.sq.append(s.sq_pipe.popleft()[1])
        # ---- events: progressive credit release, done marks
        ev = s.ev_fifo.head(t)
        if ev is not None:
            s.ev_fifo.pop()
            s.ev_pipe.append((cyc + p.ev_pipe, ev))
        while s.ev_pipe and s.ev_pipe[0][0] <= cyc:
            _, (tag, first, rows, last) = s.ev_pipe.popleft()
            s.t_prog[tag] += rows
            if p.credit == 'event':
                s.cplh -= (rows + 1) // 2; s.cpld -= 2 * rows
            if last:
                if p.credit == 'done':
                    s.cplh -= (s.t_rows[tag] + 1) // 2; s.cpld -= 2 * s.t_rows[tag]
                s.done.add(s.t_uid[tag])
                s.u_hold[s.t_uid[tag]] = (tag, s.t_rows[tag])
                if p.early_tag:
                    s.free.append(tag)
        # ---- descriptor prefetch
        can_issue = cyc - s.last_issue >= p.issue_period and not s.rd_fifo.full()
        if s.fetching is None and s.sq and can_issue:
            room = p.pf_fifo - len(s.descs) - len(s.pf_pipe)
            n = min(len(s.sq), p.pf_batch if p.prefetch else 1, room)
            if not p.prefetch and (s.descs or s.inflight):
                n = 0
            if n > 0:
                if s.free and s.slots_free and s._admit(n):
                    s.fetching = (s._issue_read(t, n), n)
                    can_issue = False
        if s.fetching is not None and s.fetching[0] in s.done:
            tag, n = s.fetching
            s.done.discard(tag)
            s._free_slot(tag)
            for i in range(n):
                s.pf_pipe.append((cyc + p.pf_check + i, s.sq.popleft()))
            s.fetching = None
        while s.pf_pipe and s.pf_pipe[0][0] <= cyc:
            s.descs.append(s.pf_pipe.popleft()[1])
            s.inflight += 1
        if s.c2h:
            s._c2h(t, cyc)
        else:
            s._h2c(t, cyc, can_issue)
        # ---- retire: CQ entries in descriptor order
        while s.retire and s.d_left[s.retire[0]] == 0 and not s.wd_fifo.full():
            d = s.retire.popleft()
            del s.d_left[d]
            s.wd_fifo.push(t, 1)
            s.wh_fifo.push(t, ('cq', 1, 16))
            s.inflight -= 1
            break
        s.max_out = max(s.max_out, p.slots - s.slots_free)
        s.cyc += 1

    def _h2c(self, t, cyc, can_issue):
        s, p = self, self.par
        # read issue, continuous across descriptors
        if s.cur is None and s.descs:
            lines = s.descs.popleft()
            s.cur = [s.next_id, lines]
            s.d_left[s.next_id] = lines
            s.retire.append(s.next_id)
            s.next_id += 1
        if s.cur is None:
            s.stall['no_desc'] += 1
        elif can_issue:
            n = min(s.read_lines, s.cur[1])
            if not s.free:
                s.stall['no_tag'] += 1
            elif not s.slots_free:
                s.stall['no_slot'] += 1
            elif not s._admit(2 * n):
                s.stall['no_credit'] += 1
            else:
                tag = s._issue_read(t, 2 * n)
                s.order.append((tag, n, s.cur[0]))
                s.cur[1] -= n
                if s.cur[1] == 0:
                    s.cur = None
        # in-order drain: reorder RAM -> output FIFO, one line per cycle
        s.acc = min(s.acc + p.width_lines, 1.0)
        if s.drain is None and s.order:
            if s.bubble:
                s.bubble -= 1
            elif s.order[0][0] in s.done:
                tag, n, d = s.order.popleft()
                s.done.discard(tag)
                s.drain = [tag, n, d]
            else:
                s.stall['head_wait'] += 1
        if s.drain is not None and s.acc >= 1.0:
            if len(s.outq) + len(s.ram_pipe) < p.out_fifo:
                s.acc -= 1.0
                s.ram_pipe.append((cyc + p.ram_lat, s.drain[2]))
                s.drain[1] -= 1
                if s.drain[1] == 0:
                    s._free_slot(s.drain[0])
                    s.drain = None
                    s.bubble = p.tag_bubble
            else:
                s.stall['ddr'] += 1
        while s.ram_pipe and s.ram_pipe[0][0] <= cyc:
            s.outq.append(s.ram_pipe.popleft()[1])
        # DDR write and acknowledgements
        if s.ddr.wdone:
            s.d_left[s.ack.popleft()] -= 1
        if s.outq and s.ddr.ready():
            s.ack.append(s.outq.popleft())
            s.ddr.accept(cyc, True)
        s.ddr.step(cyc, False)

    def _c2h(self, t, cyc):
        s, p = self, self.par
        if s.c_issue is None and s.descs:
            lines = s.descs.popleft()
            s.c_issue = [s.next_id, lines]
            s.d_left[s.next_id] = lines
            s.retire.append(s.next_id)
            s.next_id += 1
        # DDR line reads, one per cycle, credited against staging space
        s.acc = min(s.acc + p.width_lines, 1.0)
        if s.c_issue is None:
            s.stall['no_desc'] += 1
        elif len(s.rd_meta) >= p.rd_credit:
            s.stall['stage_full'] += 1
        elif not s.ddr.ready():
            s.stall['ddr'] += 1
        elif s.acc >= 1.0:
            s.c_issue[1] -= 1
            s.rd_meta.append((s.c_issue[0], s.c_issue[1] == 0))
            s.ddr.accept(cyc, False)
            if s.c_issue[1] == 0:
                s.c_issue = None
        # responses into staging
        rtake = s.ddr.rvalid and len(s.stage) < p.stage_lines
        if rtake:
            s.stage.append(s.rd_meta.popleft())
        s.ddr.step(cyc, rtake)
        # staging -> packet FIFO: whole packets only, one line per cycle;
        # the header word follows the packet's last line.
        if s.stage and s.acc >= 1.0 - 1e-9:
            d = s.stage[0][0]
            left = s.d_left[d]
            need = min(s.pkt_lines, left + s.pk) - s.pk
            if s.pk == 0 and len(s.stage) < need:
                s.stall['stage_empty'] += 1
            elif s.wd_fifo.full():
                s.stall['txq_full'] += 1
            else:
                s.stage.popleft()
                s.wd_fifo.push(t, 1)
                s.pk += 1
                if need == 1:
                    s.wh_fifo.push(t, ('data', s.pk, 64 * s.pk))
                    s.pk = 0
                s.d_left[d] = left - 1
        elif not s.stage and s.rd_meta:
            s.stall['stage_empty'] += 1
        if s.c2h and s.acc >= 1.0:
            s.acc -= 1.0 if p.width_lines < 1.0 else 0.0


# --------------------------------------------------------------------------
# Bench: the +perf sequence of tests/goblindma/goblindma_engine_tb.sv
# --------------------------------------------------------------------------
def run(design, c2h, cfg, desc_bytes=262144, ndesc=1, fixed=True, par=None, max_ns=80_000_000,
        v1_knobs=None, ddr_factory=None):
    """Return dict(cycles200, bpc, gbps, plus counters). design: 'v1' or 'v2'."""
    ev_fifo = Xfifo(X_TO_ENG * ENG_NS)
    rd_fifo = Xfifo(X_TO_HIP * HIP_NS, 16)
    wh_fifo = Xfifo(X_TO_HIP * HIP_NS, 32)
    wd_fifo = Xfifo(X_TO_HIP * HIP_NS, 512)
    host = Host(cfg, ev_fifo)
    ddr = ddr_factory() if ddr_factory else Ddr(cfg, random.Random(cfg.seed + 1))
    fifos = (rd_fifo, wh_fifo, wd_fifo, ev_fifo)
    if design == 'v1':
        eng = EngineV1(cfg, c2h, fixed, host, fifos, ddr)
        k = v1_knobs or {}
        eng.lines_cap = k.get('lines_cap', 2)
        tx = EdgeTxV1(host, rd_fifo, wh_fifo, wd_fifo, k.get('settle', 4))
    else:
        par = par or V2Params()
        cfg.tags = par.tags
        wh_fifo.depth = 512
        wd_fifo.depth = par.txq_lines
        eng = EngineV2(cfg, par, c2h, host, fifos, ddr)
        tx = EdgeTxV2(host, rd_fifo, wh_fifo, wd_fifo, par.tx_idle)
    st = dict(submitted=0, completed=0, cq_seen=0, data=0)

    def on_write(kind, nbytes, t):
        if kind == 'cq':
            st['cq_seen'] += 1
        else:
            st['data'] += nbytes
    host.on_write = on_write
    t = 0
    t_end = None
    while t < max_ns:
        if t % ENG_NS == 0:
            # host poll and submit loop (clk200 processes of the bench)
            if st['cq_seen'] > st['completed']:
                st['completed'] += 1
                host.mmio()                      # CQ head doorbell
            if st['completed'] == ndesc:
                t_end = t
                break
            while st['submitted'] < ndesc and st['submitted'] - st['completed'] < 12:
                eng.submit(desc_bytes)
                st['submitted'] += 1
            eng.step(t)
        if t % HIP_NS == 0:
            host.step(t)
            tx.step(t)
        t += 1
    if t_end is None:
        raise RuntimeError('model did not finish: %s %s' % (design, 'c2h' if c2h else 'h2c'))
    cycles = t_end // ENG_NS
    total = desc_bytes * ndesc
    out = dict(cycles200=cycles, bpc=total / cycles, gbps=0.2 * total / cycles,
               tx_beats=tx.beats, hip_cycles=host.cycle, host=host.stats)
    if design == 'v1':
        out['ddr_stall'], out['ddr_active'] = eng.ddr_stall, eng.ddr_active
    if hasattr(ddr, 'stats'):
        out['ddr'] = ddr.stats()
    if design == 'v2':
        out['stall'] = dict(eng.stall)
        out['tx_stall'] = dict(tx.stall)
        out['max_tags'] = eng.max_out
    return out


def steady(design, c2h, cfg, fixed=True, par=None, a=262144, b=1048576, v1_knobs=None):
    """Steady-state bytes per engine cycle: difference of two descriptor sizes."""
    r1 = run(design, c2h, cfg, a, 1, fixed, par, v1_knobs=v1_knobs)
    r2 = run(design, c2h, cfg, b, 1, fixed, par, v1_knobs=v1_knobs)
    return (b - a) / (r2['cycles200'] - r1['cycles200'])


# --------------------------------------------------------------------------
# Link bounds (analytic)
# --------------------------------------------------------------------------
def link_bounds(mps, cpl_bytes=None, hdr4=True):
    """Gen3 x8 payload bounds in GB/s for one direction carrying only that traffic."""
    raw = 8e9 * 8 / 8 * 128 / 130 / 1e9            # 7.877 GB/s after 128b/130b
    frame = 4 + 4                                  # STP token + LCRC
    mwr = mps / (mps + (16 if hdr4 else 12) + frame)
    cpl = cpl_bytes or mps
    cpld = cpl / (cpl + 12 + frame)
    dllp = 0.98                                    # ACK/FC DLLPs and SKP, assumed 2 %
    st_mwr = mps / (32 * ((16 + mps + 31) // 32))  # 256-bit Avalon-ST, one TLP per sop beat
    st_cpl = cpl / (32 * ((16 + cpl + 31) // 32))
    return dict(raw=raw, link_mwr=raw * mwr * dllp, link_cpld=raw * cpld * dllp,
                st_mwr=8.0 * st_mwr, st_cpld=8.0 * st_cpl)
