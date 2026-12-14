#!/usr/bin/env python3
"""GoblinDMA v2 revision 2: the card's DDR front end and the two-channel engine.

Standard library only. Companion to goblindma_model.py (v1 as built and the
2026-11-14 first-pass v2); the host, crossing and link pieces are reused.

DdrCard is the line port as the card presents it: goblindma_ddr_lease (stage A
with the page-lease lookup, two-entry output stage), ddr_line_fast_path (check
stage), ddr_emif_command_stage (two entries) and the UniPHY controller. Its
constants are not fitted to card throughput. They come from the
controller-in-the-loop simulation of Intel's generated controller and
sequencer behind our RTL (build/goblindma-v2-rev2/trk-sim/ctl-results.txt):

  REF_PERIOD   1560  tREFI = 6240 memory clocks = 1560 AFI cycles (controller parameter)
  REF_BLOCK     133  cycles the controller serves nothing per refresh: precharge-all,
                     tRFC (52), DQS tracking after every refresh (63), re-activate.
                     Simulated waitrequest burst: 128-135 at saturation.
  EMIF_QUEUE      5  commands the controller still accepts while blocked
                     (burst 113 instead of 133 with a line every 4 cycles)
  LEASE_HOLD      9  extra cycles stage A holds the first line of a page with the
                     admission answer 7 cycles after the question (simulated: 9.0 per
                     page at saturation). The card's counters fit 8 to 10; 11 is used
                     for card rows (see run.py).
  BANK_PEN        3  cycles at each 128-line bank change (simulated bursts of 3-4)
  SWITCH_PEN      4  cycles per read/write direction change (simulated 3.3-4.1)
  ROW_COLD/MID/WARM  8 / 6 / 3  extra per direction change when both streams sit in
                     the same bank on different rows: 8 when the turn that ended was
                     shorter than 4 lines (no look-ahead), 6 below 16 lines, 3 otherwise.
"""
import random
from collections import deque

from goblindma_model import (Cfg, Xfifo, Host, HIP_NS, ENG_NS, X_TO_HIP, X_TO_ENG, DOORBELL_ENG,
                             KO_CPLH, KO_CPLD)

REF_PERIOD, REF_BLOCK, EMIF_QUEUE = 1560, 133, 5
LEASE_HOLD, BANK_PEN, SWITCH_PEN, ROW_COLD, ROW_MID, ROW_WARM = 9, 3, 4, 8, 6, 3
RD_LAT = 8          # controller read latency once a read is served, cycles. The card value is UNKNOWN;
                    # it matters only for v1's per-descriptor cost at 4 KiB (C2H: 1,835 MB/s with 22,
                    # the first guess, against 1,953 measured). Stated as part of calibration A'.


class DdrCard:
    """The DMA's DDR line port on the card. Interface as goblindma_model.Ddr
    (ready / accept / step / wdone / rvalid) so the v1 engine model runs on it."""

    def __init__(self, lease_hold=LEASE_HOLD, lease_prefetch=False, same_bank=False,
                 ref_block=REF_BLOCK, bank_off=(0, 4), phase=700, col0=0, always_conflict=False):
        self.lease_hold, self.lease_prefetch, self.same_bank = lease_hold, lease_prefetch, same_bank
        self.ref_block, self.phase = ref_block, phase
        self.a = None                   # stage A: [write, line, hold]
        self.o, self.sq, self.eq = deque(), deque(), deque()   # output stage 2, command stage 2, EMIF
        self.b = None                   # fast-path check stage
        self.inc = None
        self.idx = {True: 0, False: 0}  # sequential line counters per direction
        self.bank_off = {True: bank_off[0], False: bank_off[0] if same_bank else bank_off[1]}
        self.page = {True: -1, False: -1}
        self.srv_dir, self.srv_bank, self.turn = None, {True: None, False: None}, 0
        self.always_conflict = always_conflict   # worst case: every direction change also changes the row in one bank
        self.col0 = col0                # column (in lines) of line 0 inside its 128-line row segment
        self.row_conflicts = self.dir_changes = 0
        self.pen, self.pen_for = 0, None
        self.rq = deque()
        self.wdone, self.rvalid = 0, False
        self.lines = 0
        self.fp_stall = {True: 0, False: 0}
        self.emif_wait = self.lookups = self.served = 0
        self.burst, self.bursts = 0, []

    def ready(self):
        return self.a is None or (self.a[2] == 0 and len(self.o) < 2)

    def accept(self, cyc, write):
        line = self.idx[write]
        self.idx[write] += 1
        hold = 0
        if line // 64 != self.page[write]:
            if not (self.lease_prefetch and self.page[write] >= 0):
                hold = self.lease_hold
            self.page[write] = line // 64
            self.lookups += 1
        self.inc = [write, line, hold]
        self.lines += 1

    def step(self, cyc, rtake):
        blocked = (cyc + self.phase) % REF_PERIOD < self.ref_block
        o0, sq0, eq0, b0 = len(self.o), len(self.sq), len(self.eq), self.b
        self.wdone = 0
        # controller: one command per cycle, less refresh, bank changes and turnarounds
        if self.eq and not blocked:
            head = self.eq[0]
            if self.pen_for is not head:
                w, line = head[0], head[1]
                p = 0
                bank = ((line + self.col0) // 128 + self.bank_off[w]) % 8
                if self.srv_dir is not None and self.srv_dir != w:
                    p += SWITCH_PEN
                    self.dir_changes += 1
                    if self.always_conflict or self.srv_bank[not w] == bank:
                        # the other stream's row is open in this bank: precharge and activate
                        p += ROW_COLD if self.turn < 4 else ROW_MID if self.turn < 16 else ROW_WARM
                        self.row_conflicts += 1
                    self.turn = 0
                if self.srv_bank[w] is not None and self.srv_bank[w] != bank:
                    p += BANK_PEN
                self.srv_bank[w] = bank
                self.pen, self.pen_for = p, head
            if self.pen > 0:
                self.pen -= 1
            else:
                self.eq.popleft()
                self.srv_dir = head[0]
                self.turn += 1
                self.served += 1
                if not head[0]:
                    self.rq.append(cyc + RD_LAT)
        # command stage -> controller (Avalon: taken when the controller's queue has room)
        if sq0 and eq0 < EMIF_QUEUE:
            self.eq.append(self.sq.popleft())
            if self.burst:
                self.bursts.append(self.burst)
                self.burst = 0
        elif sq0:
            self.emif_wait += 1
            self.burst += 1
        # check stage -> command stage (registered full flag)
        b_moved = False
        if b0 is not None and sq0 < 2:
            self.sq.append(b0)
            self.b = None
            b_moved = True
            if b0[0]:
                self.wdone = 1          # write_complete at issue
        # output stage -> check stage
        if o0:
            if b0 is None or b_moved:
                self.b = self.o.popleft()
            else:
                self.fp_stall[self.o[0][0]] += 1     # BAR2 FASTPATH_STALL
        # stage A -> output stage
        if self.a is not None:
            if self.a[2] == 0 and o0 < 2:
                self.o.append(self.a)
                self.a = None
            elif self.a[2] > 0:
                self.a[2] -= 1
        if self.inc is not None:
            self.a, self.inc = self.inc, None
        # read responses
        was = self.rvalid
        if was and rtake:
            self.rvalid = False
        if (not was or rtake) and self.rq and self.rq[0] <= cyc:
            self.rq.popleft()
            self.rvalid = True

    def stats(self):
        return dict(fp_stall_w=self.fp_stall[True], fp_stall_r=self.fp_stall[False], emif_wait=self.emif_wait,
                    lookups=self.lookups, lines=self.lines)


def ddr_bench(w_rate, r_rate, w_period=1, r_period=1, batch=1 << 30, cycles=62400, sticky=0, **kw):
    """The line generator of the controller-in-the-loop bench (trk-sim/tb2.sv) on DdrCard.
    `sticky`: cycles the arbiter waits for the turn owner's next line before giving the turn away.
    Rates in lines per 1000 cycles (1000 = always wanting). Returns lines per cycle (W, R),
    stall per 4 KiB page at the line port and at the fast path, EMIF wait per refresh."""
    d = DdrCard(**kw)
    tok, acc, gap = {True: 0, False: 0}, {True: 0, False: 0}, {True: 0, False: 0}
    rate, period = {True: w_rate, False: r_rate}, {True: w_period, False: r_period}
    n, st = {True: 0, False: 0}, {True: 0, False: 0}
    valid, cur, bn, idle = None, True, 0, 0
    warm = 3 * REF_PERIOD
    for cyc in range(cycles + warm):
        meas = cyc >= warm
        if cyc == warm:
            d.fp_stall, d.emif_wait = {True: 0, False: 0}, 0
        for w in (True, False):
            acc[w] += rate[w]
            if acc[w] >= 1000:
                acc[w] -= 1000
                tok[w] = min(tok[w] + 1, 100000)
            if gap[w] > 0:
                gap[w] -= 1
        fire = valid is not None and d.ready()
        if valid is not None and not fire and meas:
            st[valid] += 1
        if fire:
            d.accept(cyc, valid)
            tok[valid] -= 1
            gap[valid] = period[valid] - 1
            bn += 1
            if meas:
                n[valid] += 1
            valid = None
        can = {w: (tok[w] > 0 or rate[w] >= 1000) and rate[w] > 0 and gap[w] == 0 for w in (True, False)}
        if valid is None:
            other = not cur
            if can[cur] and (bn < batch or not can[other]):
                valid, idle = cur, 0
            elif can[other] and bn < batch and idle < sticky:
                idle += 1               # sticky turn: wait a few cycles for the owner's next line
            elif can[other]:
                cur, bn, valid, idle = other, 0, other, 0
            elif can[cur]:
                valid = cur
        d.step(cyc, True)
    out = {}
    for w, k in ((True, 'w'), (False, 'r')):
        out[k + '_lpc'] = n[w] / cycles
        out[k + '_ln_stall'] = 64.0 * st[w] / n[w] if n[w] else 0.0
        out[k + '_fp_stall'] = 64.0 * d.fp_stall[w] / n[w] if n[w] else 0.0
    out['emif_wait_per_refresh'] = d.emif_wait / (cycles / REF_PERIOD)
    return out


# --------------------------------------------------------------------------
# Edge TX former, rev 2 (HIP clock): continuous, read records and posted
# packets alternate when both wait; data in 512-bit lines.
# --------------------------------------------------------------------------
class EdgeTxR2:
    def __init__(self, host, rd_fifo, wh_fifo, wd_fifo):
        self.host, self.rd, self.wh, self.wd = host, rd_fifo, wh_fifo, wd_fifo
        self.busy_until, self.prefer_rd = 0, False
        self.beats = self.idle_wait = 0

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
            nb = 1 if h[0] != 'data' else 2 * h[1] + 1
            self.host.tx(('wr', h[0], h[2]), nb)
            self.prefer_rd = True
        elif rd_ok:
            self.host.tx(('rd',) + self.rd.pop(), 1)
            nb = 1
            self.prefer_rd = False
        else:
            if h is not None:
                self.idle_wait += 1
            return
        self.beats += nb
        self.busy_until = c + nb


class R2Params:
    def __init__(self, **kw):
        self.tags = 32
        self.slots = 64              # reorder slots of 512 B
        self.issue_period = 2        # engine cycles per MRd (registered admission)
        self.ev_pipe = 2
        self.ram_lat = 3
        self.tag_bubble = 1
        self.out_fifo = 16           # H2C lines between the reorder RAM and the line port
        self.pf_batch = 8
        self.pf_fifo = 16
        self.pf_check = 4
        self.c2h_window = 320        # C2H lines read ahead: DDR responses + staging + TX line FIFO
        self.txq_lines = 512
        self.turn = 64               # DDR line-port turn: lines of one direction before the other may take over
        self.lease_prefetch = True   # next page's lease asked for ahead (adapter change, argued in the design)
        self.__dict__.update(kw)


class _Chan:
    def __init__(self, c2h):
        self.c2h = c2h
        self.sq, self.sq_pipe = deque(), deque()
        self.fetching = None         # (uid, n): descriptor fetch outstanding
        self.pf_pipe, self.descs = deque(), deque()
        self.inflight = 0            # fetched, CQ entry not yet pushed (CQ space is reserved for these)
        self.retire = deque()        # descriptor ids in order
        self.d_left = {}
        self.next_id = 0
        self.cur = None              # issue cursor: [desc id, lines left]
        self.done_bytes = 0


class EngineV2R2:
    """Both channels at once. Shared: tags, reorder slots, completion credit,
    the TX stream and the DDR line port (turn scheduler)."""

    def __init__(self, cfg, par, host, fifos, ddr, lines_per_desc):
        self.cfg, self.par, self.host, self.ddr = cfg, par, host, ddr
        self.rd_fifo, self.wh_fifo, self.wd_fifo, self.ev_fifo = fifos
        self.cyc = 0
        self.read_lines = {128: 2, 256: 4}.get(cfg.mrrs, 8)
        self.pkt_lines = 2 if cfg.mps == 128 else 4
        self.h, self.c = _Chan(False), _Chan(True)
        self.free = list(range(par.tags))
        self.slots_free = par.slots
        self.t = {}                  # tag -> [uid, rows, owner]
        self.u_hold = {}
        self.uid = 0
        self.cplh = self.cpld = 0
        self.last_issue = -9
        self.ev_pipe = deque()
        self.done = set()
        # H2C data path
        self.order = deque()         # (uid, lines, desc)
        self.drain, self.bubble = None, 0
        self.ram_pipe, self.outq, self.ack = deque(), deque(), deque()
        # C2H data path
        self.rd_meta, self.stage = deque(), deque()
        self.c_out = 0               # C2H lines issued to DDR and not yet handed to the edge
        self.pk = 0
        # DDR turn scheduler
        self.turn_w, self.turn_left = True, par.turn
        self.stall = dict(h_no_desc=0, h_no_tag=0, h_no_slot=0, h_no_credit=0, h_head_wait=0, h_ddr=0,
                          h_not_turn=0, c_no_desc=0, c_window=0, c_ddr=0, c_not_turn=0, c_stage_empty=0,
                          c_txq_full=0)
        self.max_slots = 0
        self.wr_lines = 0            # H2C lines acknowledged by DDR
        self.active = 0

    def submit(self, ch, nlines):
        ch.sq_pipe.append((self.cyc + DOORBELL_ENG, nlines))
        self.host.mmio()

    def _admit(self, rows):
        return self.cplh + (rows + 1) // 2 <= KO_CPLH and self.cpld + 2 * rows <= KO_CPLD

    def _issue(self, t, rows, owner):
        tag = self.free.pop(0)
        self.slots_free -= 1
        self.uid += 1
        self.t[tag] = [self.uid, rows, owner]
        self.cplh += (rows + 1) // 2
        self.cpld += 2 * rows
        self.rd_fifo.push(t, (tag, 0, 32 * rows))
        self.last_issue = self.cyc
        return self.uid

    def step(self, t):
        s, p, cyc = self, self.par, self.cyc
        for ch in (s.h, s.c):
            while ch.sq_pipe and ch.sq_pipe[0][0] <= cyc:
                ch.sq.append(ch.sq_pipe.popleft()[1])
        # ---- completion events: credit back and tag reusable at the last completion
        ev = s.ev_fifo.head(t)
        if ev is not None:
            s.ev_fifo.pop()
            s.ev_pipe.append((cyc + p.ev_pipe, ev))
        while s.ev_pipe and s.ev_pipe[0][0] <= cyc:
            _, (tag, first, rows, last) = s.ev_pipe.popleft()
            if last:
                uid, trows, owner = s.t.pop(tag)
                s.cplh -= (trows + 1) // 2
                s.cpld -= 2 * trows
                s.done.add(uid)
                s.free.append(tag)
        # ---- one MRd per issue period: descriptor fetch first when a FIFO runs low, else H2C data
        can_issue = cyc - s.last_issue >= p.issue_period and not s.rd_fifo.full()
        for ch in (s.h, s.c):
            if ch.fetching is not None and ch.fetching[0] in s.done:
                uid, n = ch.fetching
                s.done.discard(uid)
                s.slots_free += 1
                for i in range(n):
                    ch.pf_pipe.append((cyc + p.pf_check + i, ch.sq.popleft()))
                ch.fetching = None
            while ch.pf_pipe and ch.pf_pipe[0][0] <= cyc:
                ch.descs.append(ch.pf_pipe.popleft()[1])
                ch.inflight += 1
        for ch in (s.c, s.h):
            if can_issue and ch.fetching is None and ch.sq:
                room = p.pf_fifo - len(ch.descs) - len(ch.pf_pipe)
                n = min(len(ch.sq), p.pf_batch, room)
                if n > 0 and len(ch.descs) <= p.pf_fifo // 2 and s.free and s.slots_free and s._admit(n):
                    ch.fetching = (s._issue(t, n, 'pf'), n)
                    can_issue = False
        s._h2c(t, cyc, can_issue)
        s._c2h(t, cyc)
        s._ddr(t, cyc)
        # ---- retire: CQ entries in descriptor order, per channel
        for ch, kind in ((s.h, 'cqh'), (s.c, 'cqc')):
            if ch.retire and ch.d_left[ch.retire[0]] == 0 and not s.wd_fifo.full():
                del ch.d_left[ch.retire.popleft()]
                s.wd_fifo.push(t, 1)
                s.wh_fifo.push(t, (kind, 1, 16))
                ch.inflight -= 1
        s.max_slots = max(s.max_slots, p.slots - s.slots_free)
        if s.h.cur or s.c.cur or s.order or s.rd_meta or s.outq or s.stage:
            s.active += 1
        s.cyc += 1

    def _next_desc(self, ch):
        if ch.cur is None and ch.descs:
            lines = ch.descs.popleft()
            ch.cur = [ch.next_id, lines]
            ch.d_left[ch.next_id] = lines
            ch.retire.append(ch.next_id)
            ch.next_id += 1

    def _h2c(self, t, cyc, can_issue):
        s, p, ch = self, self.par, self.h
        s._next_desc(ch)
        if ch.cur is None:
            if ch.sq or ch.fetching:
                s.stall['h_no_desc'] += 1
        elif can_issue:
            n = min(s.read_lines, ch.cur[1])
            if not s.free:
                s.stall['h_no_tag'] += 1
            elif not s.slots_free:
                s.stall['h_no_slot'] += 1
            elif not s._admit(2 * n):
                s.stall['h_no_credit'] += 1
            else:
                s.order.append((s._issue(t, 2 * n, 'h'), n, ch.cur[0]))
                ch.cur[1] -= n
                if ch.cur[1] == 0:
                    ch.cur = None
        # in-order drain: reorder RAM -> output FIFO, one line per cycle
        if s.drain is None and s.order:
            if s.bubble:
                s.bubble -= 1
            elif s.order[0][0] in s.done:
                uid, n, d = s.order.popleft()
                s.done.discard(uid)
                s.drain = [uid, n, d]
            else:
                s.stall['h_head_wait'] += 1
        if s.drain is not None:
            if len(s.outq) + len(s.ram_pipe) < p.out_fifo:
                s.ram_pipe.append((cyc + p.ram_lat, s.drain[2]))
                s.drain[1] -= 1
                if s.drain[1] == 0:
                    s.slots_free += 1
                    s.drain = None
                    s.bubble = p.tag_bubble
            else:
                s.stall['h_ddr'] += 1
        while s.ram_pipe and s.ram_pipe[0][0] <= cyc:
            s.outq.append(s.ram_pipe.popleft()[1])

    def _c2h(self, t, cyc):
        s, p, ch = self, self.par, self.c
        s._next_desc(ch)
        # DDR responses into staging; staging -> TX line FIFO, whole packets, one line per cycle
        rtake = s.ddr.rvalid and len(s.stage) < 16
        if rtake:
            s.stage.append(s.rd_meta.popleft())
        s.rtake = rtake
        if s.stage:
            d = s.stage[0]
            left = ch.d_left[d]
            need = min(s.pkt_lines, left + s.pk) - s.pk
            if s.pk == 0 and len(s.stage) < need and len(s.stage) < 16:
                s.stall['c_stage_empty'] += 1
            elif s.wd_fifo.full():
                s.stall['c_txq_full'] += 1
            else:
                s.stage.popleft()
                s.wd_fifo.push(t, 1)
                s.c_out -= 1
                s.pk += 1
                if need == 1:
                    s.wh_fifo.push(t, ('data', s.pk, 64 * s.pk))
                    s.pk = 0
                ch.d_left[d] = left - 1

    def _ddr(self, t, cyc):
        """Line port: turns of up to `turn` lines per direction."""
        s, p = self, self.par
        if s.ddr.wdone:
            d = s.ack.popleft()
            s.h.d_left[d] -= 1
            s.wr_lines += 1
        w_want = bool(s.outq)
        r_want = s.c.cur is not None and s.c_out + len(s.wd_fifo) < p.c2h_window
        if s.c.cur is None and (s.c.sq or s.c.fetching):
            s.stall['c_no_desc'] += 1
        elif s.c.cur is not None and not r_want:
            s.stall['c_window'] += 1
        cur_want, oth_want = (w_want, r_want) if s.turn_w else (r_want, w_want)
        if oth_want and (not cur_want or s.turn_left == 0):
            s.turn_w, s.turn_left = not s.turn_w, p.turn
        elif s.turn_left == 0:
            s.turn_left = p.turn
        if s.turn_w and w_want:
            if s.ddr.ready():
                s.ack.append(s.outq.popleft())
                s.ddr.accept(cyc, True)
                s.turn_left -= 1
            else:
                s.stall['h_ddr'] += 1
            if r_want:
                s.stall['c_not_turn'] += 1
        elif not s.turn_w and r_want:
            if s.ddr.ready():
                ch = s.c
                ch.cur[1] -= 1
                s.rd_meta.append(ch.cur[0])
                s.c_out += 1
                s.ddr.accept(cyc, False)
                s.turn_left -= 1
                if ch.cur[1] == 0:
                    ch.cur = None
            else:
                s.stall['c_ddr'] += 1
            if w_want:
                s.stall['h_not_turn'] += 1
        s.ddr.step(cyc, s.rtake)


class IdealDdr:
    """A DDR port that takes a line every cycle (the bench with +perf)."""
    def __init__(self):
        self.rq, self.wdone, self.rvalid, self.wq = deque(), 0, False, deque()

    def ready(self):
        return True

    def accept(self, cyc, write):
        (self.wq if write else self.rq).append(cyc + (5 if write else 12))

    def step(self, cyc, rtake):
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

    def stats(self):
        return {}


def run2(cfg, par=None, h2c=True, c2h=True, desc_bytes=4096, ddr='card', same_bank=False, window=32,
         ns=1_000_000, warm_ns=250_000, lease_hold=LEASE_HOLD):
    """Steady-state rates with one or both channels kept busy for `ns`.
    Returns GB/s per direction measured after `warm_ns`, stall counters per 4 KiB page, and peaks."""
    par = par or R2Params()
    cfg.tags = par.tags
    ev_fifo = Xfifo(X_TO_ENG * ENG_NS)
    rd_fifo = Xfifo(X_TO_HIP * HIP_NS, 16)
    wh_fifo = Xfifo(X_TO_HIP * HIP_NS, 512)
    wd_fifo = Xfifo(X_TO_HIP * HIP_NS, par.txq_lines)
    host = Host(cfg, ev_fifo)
    d = DdrCard(lease_hold=lease_hold, lease_prefetch=par.lease_prefetch, same_bank=same_bank,
                always_conflict=same_bank) if ddr == 'card' else IdealDdr()
    eng = EngineV2R2(cfg, par, host, (rd_fifo, wh_fifo, wd_fifo, ev_fifo), d, desc_bytes // 64)
    tx = EdgeTxR2(host, rd_fifo, wh_fifo, wd_fifo)
    st = dict(sub_h=0, sub_c=0, done_h=0, done_c=0, seen_h=0, seen_c=0, c_bytes=0)

    def on_write(kind, nbytes, t):
        if kind == 'cqh':
            st['seen_h'] += 1
        elif kind == 'cqc':
            st['seen_c'] += 1
        else:
            st['c_bytes'] += nbytes
    host.on_write = on_write
    lines = desc_bytes // 64
    t_e = t_h = 0
    mark = None
    while True:
        t = min(t_e, t_h)
        if t >= ns:
            break
        if mark is None and t >= warm_ns:
            mark = (t, eng.wr_lines, st['c_bytes'], dict(eng.stall), eng.active,
                    dict(d.fp_stall) if ddr == 'card' else None, d.lookups if ddr == 'card' else 0)
        if t == t_e:
            for k, ch, on in (('h', eng.h, h2c), ('c', eng.c, c2h)):
                if not on:
                    continue
                if st['seen_' + k] > st['done_' + k]:
                    st['done_' + k] += 1
                    host.mmio()
                while st['sub_' + k] - st['done_' + k] < window:
                    eng.submit(ch, lines)
                    st['sub_' + k] += 1
            eng.step(t)
            t_e += ENG_NS
        if t == t_h:
            host.step(t)
            tx.step(t)
            t_h += HIP_NS
    span = (ns - mark[0]) * 1e-9
    cyc = (ns - mark[0]) / ENG_NS
    out = dict(h2c=(eng.wr_lines - mark[1]) * 64 / span / 1e9, c2h=(st['c_bytes'] - mark[2]) / span / 1e9,
               max_slots=eng.max_slots, cpl=host.stats['cpl'], cpl_bytes=host.stats['cpl_bytes'],
               tx_util=tx.beats / host.cycle)
    hp = max((eng.wr_lines - mark[1]) / 64.0, 1e-9)
    cp = max((st['c_bytes'] - mark[2]) / 4096.0, 1e-9)
    out['stall'] = {k: (v - mark[3][k]) / (cp if k[0] == 'c' else hp) for k, v in eng.stall.items()}
    if ddr == 'card':
        out['fp_w'] = (d.fp_stall[True] - mark[5][True]) / hp
        out['fp_r'] = (d.fp_stall[False] - mark[5][False]) / cp
        out['lookups'] = d.lookups - mark[6]
    return out


# --------------------------------------------------------------------------
# v1 / v1.5 with both channels at once (the card's --duplex test)
# --------------------------------------------------------------------------
class _TagShift:
    """The C2H engine instance's read records and events use tags 100.."""
    def __init__(self, fifo):
        self.f = fifo

    def full(self):
        return self.f.full()

    def push(self, t, item):
        self.f.push(t, (item[0] + 100,) + tuple(item[1:]))


class _CqName:
    def __init__(self, fifo):
        self.f = fifo

    def full(self):
        return self.f.full()

    def push(self, t, item):
        self.f.push(t, ('cq1',) + tuple(item[1:]) if item[0] == 'cq' else item)


class _EvRoute:
    def __init__(self, ev_h, ev_c):
        self.h, self.c = ev_h, ev_c

    def push(self, t, ev):
        if ev[0] >= 100:
            self.c.push(t, (ev[0] - 100,) + tuple(ev[1:]))
        else:
            self.h.push(t, ev)


class _LinePort:
    """goblindma_engine.sv line arbiter. arb = (turn, sticky): turn 1 is the RTL as built
    (l_pick: alternate whenever both offer a line); a longer turn with `sticky` idle cycles is
    the step-1 arbiter of the design."""
    def __init__(self, ddr, arb=(1, 0)):
        self.ddr, self.turn, self.sticky = ddr, arb[0], arb[1]
        self.owner, self.left, self.idle = 0, arb[0], 0
        self.pick, self.fired, self.rtake = None, False, False

    def choose(self, valid):
        """valid: (H2C offers, C2H offers) at the start of the cycle."""
        o = self.owner
        if valid[o] and (self.left > 0 or not valid[1 - o]):
            self.pick = o
        elif valid[1 - o] and self.left > 0 and self.idle < self.sticky:
            self.pick = None                 # wait for the turn owner's next line
            self.idle += 1
        elif valid[1 - o]:
            self.owner, self.left, self.idle = 1 - o, self.turn, 0
            self.pick = 1 - o
        else:
            self.pick = None
        self.fired = False


class _PortSide:
    def __init__(self, port, me):
        self.p, self.me = port, me

    def ready(self):
        return self.p.pick == self.me and self.p.ddr.ready()

    def accept(self, cyc, write):
        p = self.p
        p.ddr.accept(cyc, write)
        p.fired = True
        p.left -= 1
        p.idle = 0
        if p.left <= 0 and p.turn == 1:
            p.owner, p.left = 1 - self.me, 1     # as built: the other channel is preferred next

    def step(self, cyc, rtake):
        if self.me == 1:
            self.p.rtake = rtake

    wdone = property(lambda s: s.p.ddr.wdone if s.me == 0 else 0)
    rvalid = property(lambda s: s.p.ddr.rvalid if s.me == 1 else False)


def run_duplex_v1(cfg, desc_bytes, total=16 << 20, same_bank=False, arb=(1, 0), window=48, lease_hold=LEASE_HOLD,
                  col0=64, fixed=True, max_ns=400_000_000, c2h_delay_ns=0):
    """goblindma-tool --duplex on the v1.5 engine: H2C to region A while C2H from region B.
    Returns MB/s per direction (from t0 to that direction's last CQ entry) and the card's counters."""
    from goblindma_model import EngineV1, EdgeTxV1
    ev_h, ev_c = Xfifo(X_TO_ENG * ENG_NS), Xfifo(X_TO_ENG * ENG_NS)
    rd_fifo = Xfifo(X_TO_HIP * HIP_NS, 16)
    wh_fifo = Xfifo(X_TO_HIP * HIP_NS, 32)
    wd_fifo = Xfifo(X_TO_HIP * HIP_NS, 512)
    host = Host(cfg, _EvRoute(ev_h, ev_c))
    ddr = DdrCard(lease_hold=lease_hold, same_bank=same_bank, col0=col0)
    port = _LinePort(ddr, arb)
    eh = EngineV1(cfg, False, fixed, host, (rd_fifo, wh_fifo, wd_fifo, ev_h), _PortSide(port, 0))
    ec = EngineV1(cfg, True, fixed, host, (_TagShift(rd_fifo), _CqName(wh_fifo), wd_fifo, ev_c), _PortSide(port, 1))
    eh.post_lock = ec.post_lock = [None]
    tx = EdgeTxV1(host, rd_fifo, wh_fifo, wd_fifo)
    n = total // desc_bytes
    st = dict(sub=[0, 0], done=[0, 0], seen=[0, 0], t_end=[None, None])

    def on_write(kind, nbytes, t):
        if kind == 'cq':
            st['seen'][0] += 1
        elif kind == 'cq1':
            st['seen'][1] += 1
    host.on_write = on_write
    t_e = t_h = 0
    stall = active = 0
    while st['t_end'][0] is None or st['t_end'][1] is None:
        t = min(t_e, t_h)
        if t > max_ns:
            raise RuntimeError('duplex model did not finish')
        if t == t_e:
            for k, eng in ((0, eh), (1, ec)):
                if st['seen'][k] > st['done'][k]:
                    st['done'][k] += 1
                    host.mmio()
                    if st['done'][k] == n:
                        st['t_end'][k] = t
                while st['sub'][k] < n and st['sub'][k] - st['done'][k] < window and (k == 0 or t >= c2h_delay_ns):
                    eng.submit(desc_bytes)
                    st['sub'][k] += 1
            valid = (eh.ln_valid, ec.ln_valid)
            port.choose(valid)
            eh.step(t)
            ec.step(t)
            if (valid[0] or valid[1]) and not port.fired:
                stall += 1
            if eh.state == eh.DATA or ec.state == ec.DATA:
                active += 1
            ddr.step(t // ENG_NS, port.rtake)
            port.rtake = False
            t_e += ENG_NS
        if t == t_h:
            host.step(t)
            tx.step(t)
            t_h += HIP_NS
    pages = 2 * total / 4096.0
    return dict(h2c=total / (st['t_end'][0] * 1e-9) / 1e6, c2h=total / (st['t_end'][1] * 1e-9) / 1e6,
                stall_per_page=stall / pages, fp_per_page=(ddr.fp_stall[True] + ddr.fp_stall[False]) / pages,
                active_per_line=active / (pages * 64), row_conflicts=ddr.row_conflicts, dir_changes=ddr.dir_changes)
