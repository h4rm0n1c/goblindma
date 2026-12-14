#!/usr/bin/env python3
"""GoblinDMA cycle model runner, revision 2.

    python3 tools/goblindma_model/run.py               # gate, DDR model check, bounds, rev-2 predictions (about 6 minutes)
    python3 tools/goblindma_model/run.py --gate        # the v1 reproduction gate only (about 1 minute)
    python3 tools/goblindma_model/run.py --duplex      # the gate plus the both-directions v1.5 check (about 4 minutes)
    python3 tools/goblindma_model/run.py --first-pass  # also the 2026-11-14 first-pass v2 tables (adds 3 minutes)

Exit status 1 if the gate fails.
"""
import glob
import os
import re
import sys
from goblindma_model import Cfg, V2Params, run, steady, link_bounds
from goblindma_v2r2 import DdrCard, R2Params, run2, ddr_bench, REF_PERIOD, REF_BLOCK, LEASE_HOLD

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

# Verilator +perf results, bytes per 200 MHz cycle, seed 7.
# key: (fixed, mps, mrrs, lat, dir) -> (256 KiB x 1, 4 KiB x 64 or None)
# before the fix: build/vdma-perf.UKEekO/perf*.log
# after the fix:  build/vdma-v2-design/ref-after-*.log (unmodified bench and RTL)
REF = {
    (0, 128, 512, 40, 'h2c'): (13.03, 7.20), (0, 128, 512, 300, 'h2c'): (12.81, 4.21),
    (0, 128, 512, 40, 'c2h'): (15.87, 11.47), (0, 128, 512, 300, 'c2h'): (15.67, 7.23),
    (0, 128, 256, 40, 'h2c'): (12.56, None), (0, 128, 256, 300, 'h2c'): (12.30, None),
    (0, 128, 256, 40, 'c2h'): (15.87, None), (0, 128, 256, 300, 'c2h'): (15.67, None),
    (0, 256, 512, 40, 'h2c'): (13.05, None), (0, 256, 512, 300, 'h2c'): (12.81, None),
    (0, 256, 512, 40, 'c2h'): (15.86, None), (0, 256, 512, 300, 'c2h'): (15.67, None),
    (1, 128, 512, 40, 'h2c'): (15.38, 7.82), (1, 128, 512, 300, 'h2c'): (15.11, 4.34),
    (1, 128, 512, 40, 'c2h'): (17.61, 13.81), (1, 128, 512, 300, 'c2h'): (17.37, 8.14),
    (1, 128, 256, 40, 'h2c'): (15.53, 7.88), (1, 128, 256, 300, 'h2c'): (15.20, 4.37),
    (1, 128, 256, 40, 'c2h'): (17.62, 13.86), (1, 128, 256, 300, 'c2h'): (17.38, 8.13),
    (1, 256, 512, 40, 'h2c'): (15.41, 7.97), (1, 256, 512, 300, 'h2c'): (15.19, 4.39),
    (1, 256, 512, 40, 'c2h'): (24.29, 15.33), (1, 256, 512, 300, 'c2h'): (23.84, 8.61),
    (1, 256, 256, 40, 'h2c'): (15.62, 8.19), (1, 256, 256, 300, 'h2c'): (15.26, 4.41),
    (1, 256, 256, 40, 'c2h'): (24.30, 15.30), (1, 256, 256, 300, 'c2h'): (23.83, 8.61),
}
# Card before v1.5 (1HNa59 and the pre-fix image), MB/s, 16 MiB total, MPS 128 / MRRS 512 (docs/STATUS.md).
# key: (fixed, descriptor bytes, dir). Kept for the holdout rows of the first pass.
CARD = {
    (1, 4096, 'h2c'): 1220, (1, 4096, 'c2h'): 1954,
    (1, 65536, 'h2c'): 2641, (1, 65536, 'c2h'): 3459,
    (1, 1 << 24, 'h2c'): 2848, (1, 1 << 24, 'c2h'): 3497,
    (0, 4096, 'h2c'): 1137, (0, 4096, 'c2h'): 1677,
    (0, 1 << 24, 'h2c'): 2449, (0, 1 << 24, 'c2h'): 3167,
}
# Card, image 0CzORQ (v1.5), 2026-11-16, one direction at a time, 16 MiB total, median of 3:
# Source: card log (private archive), summarised in evidence/2026-11-16-goblindma/findings.json
# key: (descriptor bytes, dir) -> (MB/s, line-port stall, fast-path stall [cycles per 4 KiB page], active cycles per line)
CARD_V15 = {
    (4096, 'h2c'): (1230.0, 28.8, 23.9, 7.81), (4096, 'c2h'): (1953.3, 17.3, 11.4, 3.89),
    (65536, 'h2c'): (2632.5, 26.3, 19.1, 4.64), (65536, 'c2h'): (3495.5, 21.2, 12.9, 3.44),
    (1 << 20, 'h2c'): (2845.3, 27.0, 19.9, 4.46), (1 << 20, 'c2h'): (3506.5, 22.2, 15.7, 3.62),
    (1 << 24, 'h2c'): (2859.5, 27.1, 19.9, 4.45), (1 << 24, 'c2h'): (3506.0, 22.4, 16.0, 3.61),
}
CAL_DDR_PAGE_STALL = 38     # first pass, superseded: one fitted number, mechanism then unknown
CAL_HOST_LAT = 200          # B, host side: MRd to first completion, HIP cycles (0.80 us), unchanged
CAL_LEASE_HOLD = 11         # A', card side: stage-A hold at a page's first line. The admission answer on the
                            # card comes 8 to 10 cycles after the question (service state machine plus the
                            # bad-page-map probe); 9 gives a hold of 11. The other DdrCard constants are taken
                            # from the controller-in-the-loop simulation, not from card throughput.
# Controller-in-the-loop simulation (build/goblindma-v2-rev2/trk-sim/ctl-results.txt), lines per cycle
# per direction and stall per page at the line port / fast path where one direction runs.
CTL_SIM = (
    ('H2C, v1 cadence (1 line / 4 cycles)', dict(w_rate=1000, r_rate=0, w_period=4), 0.230, (22.5, 18.1)),
    ('C2H, v1 cadence (0.278 lines / cycle)', dict(w_rate=0, r_rate=278, r_period=2), 0.278, (21.1, 15.6)),
    ('writes, saturated', dict(w_rate=1000, r_rate=0), 0.788, (17.2, 8.2)),
    ('reads, saturated', dict(w_rate=0, r_rate=1000), 0.789, (17.1, 8.1)),
    ('writes at 6.4 GB/s', dict(w_rate=500, r_rate=0), 0.500, (19.1, 11.9)),
    ('both, turn 1, other bank', dict(w_rate=1000, r_rate=1000, batch=1), 0.092, None),
    ('both, turn 8, other bank', dict(w_rate=1000, r_rate=1000, batch=8), 0.276, None),
    ('both, turn 32, other bank', dict(w_rate=1000, r_rate=1000, batch=32), 0.363, None),
    ('both, turn 64, other bank', dict(w_rate=1000, r_rate=1000, batch=64), 0.3875, None),
    ('both, turn 256, other bank', dict(w_rate=1000, r_rate=1000, batch=256), 0.388, None),
    ('both, turn 1, same bank', dict(w_rate=1000, r_rate=1000, batch=1, same_bank=True), 0.038, None),
    ('both, turn 8, same bank', dict(w_rate=1000, r_rate=1000, batch=8, same_bank=True), 0.212, None),
    ('both, turn 32, same bank', dict(w_rate=1000, r_rate=1000, batch=32, same_bank=True), 0.337, None),
    ('both, turn 64, same bank', dict(w_rate=1000, r_rate=1000, batch=64, same_bank=True), 0.376, None),
)


def card_cfg(mps=128, mrrs=512, **kw):
    k = dict(rx_gap_pct=0, cpl_random=False, in_order=True, lat=CAL_HOST_LAT)
    k.update(kw)
    return Cfg(mps, mrrs, **k)


def pct(model, ref):
    return 100.0 * (model - ref) / ref


# Verilator +perf on today's RTL (v1.5, image 0CzORQ's source), unmodified bench, seed 7:
# build/goblindma-v2-rev2/ref/ref-v15-mps*-mrrs*.log (2026-11-16). Same key and value layout as REF.
REF_V15 = {
    (1, 128, 512, 40, 'h2c'): (15.41, 7.86), (1, 128, 512, 300, 'h2c'): (15.06, 4.36),
    (1, 128, 512, 40, 'c2h'): (17.63, 13.84), (1, 128, 512, 300, 'c2h'): (17.38, 8.13),
    (1, 128, 256, 40, 'h2c'): (15.64, 7.99), (1, 128, 256, 300, 'h2c'): (15.24, 4.33),
    (1, 128, 256, 40, 'c2h'): (17.62, 13.86), (1, 128, 256, 300, 'c2h'): (17.39, 8.12),
    (1, 256, 512, 40, 'h2c'): (15.52, 7.93), (1, 256, 512, 300, 'h2c'): (15.03, 4.42),
    (1, 256, 512, 40, 'c2h'): (24.29, 15.30), (1, 256, 512, 300, 'c2h'): (23.82, 8.60),
    (1, 256, 256, 40, 'h2c'): (15.59, 8.11), (1, 256, 256, 300, 'h2c'): (15.28, 4.46),
    (1, 256, 256, 40, 'c2h'): (24.29, 15.27), (1, 256, 256, 300, 'c2h'): (23.84, 8.61),
}


def _sim_table(title, ref, cache):
    print(title)
    print('rtl     MPS MRRS lat dir   256K sim  model   res%   4Kx64 sim  model   res%')
    worst = 0.0
    for key in sorted(ref):
        fixed, mps, mrrs, lat, d = key
        big, small = ref[key]
        c2h = d == 'c2h'
        if key not in cache:
            cache[key] = (run('v1', c2h, Cfg(mps, mrrs, lat), fixed=bool(fixed))['bpc'],
                          run('v1', c2h, Cfg(mps, mrrs, lat), 4096, 64, fixed=bool(fixed))['bpc'])
        m, m4 = cache[key]
        r = pct(m, big)
        worst = max(worst, abs(r))
        line = '%-6s %4d %4d %3d %s   %6.2f  %6.2f  %+5.1f' % ('after' if fixed else 'before', mps, mrrs, lat, d, big, m, r)
        if small is not None:
            r4 = pct(m4, small)
            worst = max(worst, abs(r4))
            line += '     %6.2f  %6.2f  %+5.1f' % (small, m4, r4)
        print(line)
    print('worst |residual| over %d configurations: %.1f %% (gate: 5 %%)' % (len(ref), worst))
    return worst


def _card_rate(size, c2h, ddr_factory, fixed=True, cfg=None):
    """v1 on the card: MB/s, DDR_STALL and FASTPATH_STALL per 4 KiB page, active cycles per line."""
    mk = cfg or card_cfg
    if size >= 1 << 20:
        a = run('v1', c2h, mk(), 262144, 1, fixed, ddr_factory=ddr_factory)
        b = run('v1', c2h, mk(), 1048576 + 262144, 1, fixed, ddr_factory=ddr_factory)
        nbytes = 1048576
    else:
        n1, n2 = (8, 72) if size == 4096 else (2, 18)
        a = run('v1', c2h, mk(), size, n1, fixed, ddr_factory=ddr_factory)
        b = run('v1', c2h, mk(), size, n2, fixed, ddr_factory=ddr_factory)
        nbytes = size * (n2 - n1)
    pages = nbytes / 4096.0
    out = dict(mbps=200.0 * nbytes / (b['cycles200'] - a['cycles200']),
               ln=(b['ddr_stall'] - a['ddr_stall']) / pages,
               act=(b['ddr_active'] - a['ddr_active']) / (pages * 64))
    if 'ddr' in b:
        k = 'fp_stall_r' if c2h else 'fp_stall_w'
        out['fp'] = (b['ddr'][k] - a['ddr'][k]) / pages
    return out


def gate():
    cache = {}
    print('== 1. Gate: v1 model against the Verilator +perf bench (bytes per 200 MHz cycle) ==')
    w0 = _sim_table('-- 1a. first-pass references (RTL before and after the 2026-11-14 mover fix)', REF, cache)
    print()
    w1 = _sim_table('-- 1b. today\'s RTL (v1.5), re-run 2026-11-16: build/goblindma-v2-rev2/ref/ref-v15-*.log', REF_V15, cache)
    ok_sim = max(w0, w1) <= 5.0

    print()
    print('== 1c. Card, image 0CzORQ (v1.5), one direction at a time, MPS 128 / MRRS 512 ==')
    print('Calibration B (host side): MRd-to-completion latency %d HIP cycles, oldest read first, MPS-sized completions' % CAL_HOST_LAT)
    print('Calibration A\' (card side): the DdrCard front end; refresh block %d of every %d cycles and the other constants are from'
          % (REF_BLOCK, REF_PERIOD))
    print('  the controller-in-the-loop simulation, the lease hold (%d cycles) from the admission path. Nothing is fitted to card MB/s.' % CAL_LEASE_HOLD)
    print('  (The first pass used A = %d stall cycles per page, fitted on one throughput number.)' % CAL_DDR_PAGE_STALL)
    print('desc   dir   card MB/s  no-DDR-stall  res%   DdrCard  res%  | stall/page line port: card model | fast path: card model | active/line: card model')
    worst_big = worst_big_raw = worst_all = worst_stall = 0.0
    for key in sorted(CARD_V15, key=lambda k: (k[0], k[1] == 'c2h')):
        size, d = key
        c2h = d == 'c2h'
        card, ln, fp, act = CARD_V15[key]
        raw = _card_rate(size, c2h, None)
        cal = _card_rate(size, c2h, lambda: DdrCard(lease_hold=CAL_LEASE_HOLD))
        r0, r1 = pct(raw['mbps'], card), pct(cal['mbps'], card)
        worst_all = max(worst_all, abs(r1))
        if size >= 1 << 20:
            worst_big = max(worst_big, abs(r1))
            worst_big_raw = max(worst_big_raw, abs(r0))
            worst_stall = max(worst_stall, abs(cal['ln'] - ln), abs(cal['fp'] - fp))
        print('%-6s %s   %7.0f     %7.0f    %+5.1f   %7.0f  %+5.1f  |        %5.1f %5.1f           |    %5.1f %5.1f      |     %5.2f %5.2f' % (
            '%dK' % (size // 1024), d, card, raw['mbps'], r0, cal['mbps'], r1, ln, cal['ln'], fp, cal['fp'], act, cal['act']))
    print('>= 1 MiB worst |residual|: no DDR stall %.1f %%, DdrCard %.1f %% (gate: 10 %%); all sizes with DdrCard %.1f %%'
          % (worst_big_raw, worst_big, worst_all))
    print('>= 1 MiB stall counters: worst |model - card| %.1f cycles per page' % worst_stall)
    print()
    print('-- 1d. holdout from the first pass: the pre-fix image (card 2,449 / 3,167 MB/s at 16 MiB) with the same DdrCard')
    for d, card in (('h2c', 2449), ('c2h', 3167)):
        m = _card_rate(1 << 24, d == 'c2h', lambda: DdrCard(lease_hold=CAL_LEASE_HOLD), fixed=False)
        print('before 16M %s  card %5d  model %7.0f  %+5.1f %%' % (d, card, m['mbps'], pct(m['mbps'], card)))
        worst_big = max(worst_big, abs(pct(m['mbps'], card)))
    return ok_sim and worst_big <= 10.0


def ddr_check():
    print()
    print('== 1e. DdrCard against the controller-in-the-loop simulation (Intel controller + sequencer behind our RTL) ==')
    print('case                                    lines/cycle per direction: sim  model  res%   stall/page line port, fast path: sim | model')
    worst = 0.0
    for name, kw, ref, stall in CTL_SIM:
        o = ddr_bench(**kw)
        k = 'w' if kw.get('w_rate') else 'r'
        v = o[k + '_lpc']
        r = pct(v, ref)
        worst = max(worst, abs(r))
        line = '%-40s                         %.3f  %.3f  %+5.1f' % (name, ref, v, r)
        if stall:
            line += '      %5.1f %5.1f | %5.1f %5.1f' % (stall[0], stall[1], o[k + '_ln_stall'], o[k + '_fp_stall'])
        print(line)
    print('worst |residual| %.1f %% (accepted up to 10 %%: DdrCard is a queue model of the controller, not a port of it)' % worst)
    return worst <= 10.0


def bounds():
    print()
    print('== 2a. Link and interface bounds, GB/s per direction ==')
    print('MPS  cpl   link MWr  link CplD  ST256 MWr  ST256 CplD')
    for mps, cpl in ((128, 128), (128, 64), (256, 256), (256, 64)):
        b = link_bounds(mps, cpl)
        print('%3d  %3d    %5.2f     %5.2f     %5.2f      %5.2f' % (mps, cpl, b['link_mwr'], b['link_cpld'], b['st_mwr'], b['st_cpld']))
    print('raw Gen3 x8 after 128b/130b: %.3f GB/s; 2 %% assumed for DLLPs and SKP' % link_bounds(128)['raw'])
    print('Completion buffer (Low preset: CplD 773 x 16 B = 12,368 B not yet received):')
    for lat in (40, 160, 300, 600, 1200):
        print('  host latency %4d HIP cycles (%.2f us): reads outstanding cap %.1f GB/s' % (lat, lat * 0.004, 12368 / (lat * 4e-9) / 1e9))
    print('DDR: 64 B per AFI cycle = 12.8 GB/s for both directions together (EMIF, before refresh and turnaround)')
    print('Bench (+perf as written): RX driver idles 25 %% of cycles, completions split at random RCB multiples')
    for gap, rnd in ((25, True), (0, True), (0, False)):
        row = []
        for mps in (128, 256):
            p = V2Params(tags=64, slots=512, out_fifo=64)
            row.append(0.2 * steady('v2', False, Cfg(mps, 512, 40, rx_gap_pct=gap, cpl_random=rnd), par=p))
        print('  rx idle %2d %%, %s completions: H2C supply ceiling %.2f (MPS 128) / %.2f (MPS 256) GB/s'
              % (gap, 'random' if rnd else 'MPS-sized', row[0], row[1]))


def ranking():
    print()
    print('== 2b. v1 limits, steady state at MPS 128 / MRRS 512 (GB/s) ==')
    c = lambda **k: Cfg(128, 512, 40, **k)
    g = lambda x: 0.2 * x
    print('H2C v1 as built                                   %.2f' % g(steady('v1', False, c())))
    print('H2C + line window 2 -> 8 (release loop)           %.2f' % g(steady('v1', False, c(), v1_knobs=dict(lines_cap=8))))
    print('H2C + bench RX idle 25 %% -> 0                     %.2f  (per-tag pop bubble: 20 cycles per 16 rows)'
          % g(steady('v1', False, c(rx_gap_pct=0), v1_knobs=dict(lines_cap=8))))
    print('H2C 256-bit row path, no bubbles                  6.40  (analytic)')
    print('C2H v1 as built (edge former: beats + 4 idle)     %.2f' % g(steady('v1', True, c())))
    print('C2H + edge former back to back                    %.2f  (posted FSM: rows + 2 cycles per packet)'
          % g(steady('v1', True, c(), v1_knobs=dict(settle=0))))
    print('C2H 256-bit row path, no bubbles                  6.40  (analytic; equals the ST256 bound, no headroom)')
    for lat in (40, 160, 300):
        a = run('v1', False, Cfg(128, 512, lat), 4096, 16)
        b = run('v1', False, Cfg(128, 512, lat), 4096, 64)
        a1 = run('v1', True, Cfg(128, 512, lat), 4096, 16)
        b1 = run('v1', True, Cfg(128, 512, lat), 4096, 64)
        ch = (b['cycles200'] - a['cycles200']) / 48 - 4096 / 16.0
        cc = (b1['cycles200'] - a1['cycles200']) / 48 - 4096 / 17.78
        print('per-descriptor serial cost at latency %3d: H2C %.2f us, C2H %.2f us' % (lat, ch * 0.005, cc * 0.005))


def v2():
    print()
    print('== 3. First-pass v2 (2026-11-14) predictions (GB/s). Targets: 5.5 at MPS 128, 6.0 at MPS 256, 4.0 at 4 KiB, 0.2 us per descriptor ==')
    benches = (('+perf as written (RX idle 25 %)', dict(rx_gap_pct=25)),
               ('+perf with RX idle 0 %', dict(rx_gap_pct=0)),
               ('RX idle 0 %, MPS-sized completions', dict(rx_gap_pct=0, cpl_random=False)))
    for name, kw in benches:
        print('-- bench: %s' % name)
        print('MPS MRRS lat   H2C steady  256Kx1  4Kx64  us/desc   C2H steady  256Kx1  4Kx64  us/desc')
        for mps, mrrs in ((128, 512), (256, 512), (128, 256), (256, 256)):
            for lat in (40, 300):
                row = []
                for c2h in (False, True):
                    cfg = lambda: Cfg(mps, mrrs, lat, **kw)
                    par = V2Params(slots=64 if mrrs == 512 else 128)
                    st = steady('v2', c2h, cfg(), par=par)
                    big = run('v2', c2h, cfg(), par=par)['gbps']
                    a = run('v2', c2h, cfg(), 4096, 64, par=par)
                    b = run('v2', c2h, cfg(), 4096, 256, par=par)
                    per = (b['cycles200'] - a['cycles200']) / 192.0
                    row += [0.2 * st, big, a['gbps'], (per - 4096 / st) * 0.005]
                print('%3d %4d %3d     %5.2f     %5.2f  %5.2f   %+5.2f       %5.2f     %5.2f  %5.2f   %+5.2f'
                      % ((mps, mrrs, lat) + tuple(row)))
    print()
    print('== 3b. v2 sensitivity, steady state GB/s, RX idle 0 %, random completions, MRRS 512 ==')
    print('host latency (HIP cycles):        40    160    300    450    600    900')
    for mps in (128, 256):
        print('H2C MPS %3d                    ' % mps + ' '.join(
            '%6.2f' % (0.2 * steady('v2', False, Cfg(mps, 512, lat, rx_gap_pct=0))) for lat in (40, 160, 300, 450, 600, 900)))
    variants = (
        ('chosen (512-bit @200, 32 tags, 64 slots)', V2Params(), {}),
        ('credit returned per completion event', V2Params(credit='event'), {}),
        ('tags = slots = 32, tag held until drained', V2Params(slots=32, early_tag=False), {}),
        ('  + v1 credit release (when drained)', V2Params(slots=32, early_tag=False, credit='drain'), {}),
        ('64 tags (HIP option), 64 slots', V2Params(tags=64), {}),
        ('edge former with 1 idle beat per packet', V2Params(tx_idle=1), {}),
        ('alt C: 256-bit engine path at 200 MHz', V2Params(width_lines=0.5), {}),
        ('DDR stall 38 cycles per page (card fit)', V2Params(), dict(ddr_page_stall=CAL_DDR_PAGE_STALL)),
        ('alt C with the DDR stall', V2Params(width_lines=0.5), dict(ddr_page_stall=CAL_DDR_PAGE_STALL)),
        ('no descriptor prefetch (4 KiB x 64)', V2Params(prefetch=False), {}),
    )
    print('variant, latency 300                        H2C 128  H2C 256  C2H 128  C2H 256')
    for name, par, kw in variants:
        row = []
        for c2h in (False, True):
            for mps in (128, 256):
                cfg = Cfg(mps, 512, 300, rx_gap_pct=0, **kw)
                if par.prefetch:
                    row.append(0.2 * steady('v2', c2h, cfg, par=par))
                else:
                    row.append(run('v2', c2h, cfg, 4096, 64, par=par)['gbps'])
        print('%-42s  %6.2f   %6.2f   %6.2f   %6.2f' % ((name,) + tuple(row)))
    print()
    print('== 3c. v2 on the card (calibrations A and B; host: oldest read first; GB/s steady, 4 KiB in brackets) ==')
    print('MPS MRRS completion   H2C            C2H')
    for mps, mrrs, cpl in ((128, 512, 128), (128, 512, 64), (256, 512, 256), (256, 256, 256), (256, 512, 64)):
        row = []
        for c2h in (False, True):
            par = V2Params(slots=64 if mrrs == 512 else 128)
            cfg = lambda: card_cfg(mps, mrrs, ddr_page_stall=CAL_DDR_PAGE_STALL, cpl_max=cpl)
            row.append(0.2 * steady('v2', c2h, cfg(), par=par))
            row.append(run('v2', c2h, cfg(), 4096, 64, par=par)['gbps'])
        print('%3d %4d   %3d B     %5.2f (%4.2f)    %5.2f (%4.2f)' % ((mps, mrrs, cpl) + tuple(row)))
    r = run('v2', False, Cfg(128, 512, 300, rx_gap_pct=0), 1048576)
    print('stall attribution, H2C MPS 128 latency 300, RX idle 0 %% (of %d engine cycles): %s; reorder slots peak %d'
          % (r['cycles200'], r['stall'], r['max_tags']))


# ---------------------------------------------------------------------------------------------
# Both directions at once on v1.5 (card step A, 2026-11-16)
# ---------------------------------------------------------------------------------------------
# Card, image 0CzORQ, goblindma-tool --duplex, 16 MiB per direction, 3 runs per case:
# Source: card log (private archive), summarised in evidence/2026-11-16-goblindma/findings.json
# key: (descriptor bytes, placement) -> (H2C MB/s runs, C2H MB/s runs, DDR_STALL per lease lookup runs)
CARD_DUPLEX = {
    (4096, 'other'): ((741.8, 740.0, 742.0), (823.4, 819.0, 827.1), (277.8, 280.5, 277.0)),
    (4096, 'same'): ((743.5, 729.1, 740.2), (826.4, 802.9, 824.5), (274.9, 288.9, 277.2)),
    (1 << 20, 'other'): ((1039.4, 1096.5, 1003.0), (1039.4, 1096.4, 1002.9), (327.6, 307.2, 342.4)),
    (1 << 20, 'same'): ((831.1, 850.9, 784.8), (831.0, 850.8, 784.8), (425.6, 415.3, 456.1)),
}
# RTL bench (build/goblindma-v2-rev2/duplex-sim/RESULTS.txt): the v1.5 RTL as in the tree, the lease adapter,
# fast path, memory service and Intel's controller and sequencer, root-port model serving the oldest read first
# with 128 B completions. (H2C MB/s, C2H MB/s, stall per lookup). Not fitted to anything.
RTL_DUPLEX = {      # host latency 200 HIP cycles (calibration B), 16 MiB per direction
    (4096, 'other'): (951.1, 1211.7, 141.0), (4096, 'same'): (952.5, 1213.7, 140.3),
    (1 << 20, 'other'): (984.2, 986.4, 350.9), (1 << 20, 'same'): (1015.2, 1017.4, 338.2),
}
RTL_DUPLEX_LAT = (  # 4 KiB, other bank, 4 MiB: host latency (HIP cycles) -> (H2C, C2H, stall per lookup)
    (160, 664.2, 679.6, 397.6), (165, 608.4, 610.5, 453.7), (170, 605.5, 607.6, 455.0), (171, 793.2, 874.0, 271.8),
    (172, 606.7, 608.8, 454.3), (173, 601.8, 603.9, 455.0), (175, 837.0, 942.7, 237.0), (180, 945.8, 1129.7, 167.4),
    (200, 952.1, 1212.3, 141.0), (240, 915.1, 1226.6, 123.8), (280, 885.2, 1220.6, 104.1),
)
RTL_ONE_DIR = ((4096, 'h2c', 1219.4, 26.2), (4096, 'c2h', 1863.4, 22.8), (1 << 20, 'h2c', 2890.0, 26.0), (1 << 20, 'c2h', 3547.5, 21.4))
# RTL bench with a simulation copy of goblindma_engine.sv carrying the step-1 line arbiter (turn, wait):
# (turn, wait) -> ((4 KiB H2C, C2H), (1 MiB H2C, C2H) other bank, (1 MiB H2C, C2H) same bank or None)
RTL_STEP1 = {
    (1, 0): ((951.1, 1211.7), (984.2, 986.4), (1015.2, 1017.4)),
    (2, 8): ((1106.9, 1510.4), (1551.2, 1558.2), (1929.3, 1940.5)),
    (3, 8): ((1146.2, 1612.0), (2113.2, 2123.8), (2254.3, 2266.7)),
    (4, 8): ((1159.2, 1642.4), (2349.8, 2363.0), (2391.5, 2403.7)),
    (6, 8): ((1148.1, 1622.8), (2233.9, 2246.3), (2236.6, 2247.1)),
    (8, 8): ((1106.5, 1627.9), (2140.3, 2154.3), (2141.2, 2155.2)),
    (16, 8): ((1090.9, 1595.8), (2007.7, 2020.5), (2010.1, 2022.4)),
    (64, 8): ((1217.5, 1219.8), (1928.4, 1935.6), (1928.7, 1935.9)),
    (64, 4): ((1045.4, 1802.2), (738.5, 3448.2), (739.5, 3447.6)),
}
CAL_HOST_LAT_DUPLEX = 168   # B2: host latency used for the both-directions card rows (0.67 us). See duplex().


def _dup_job(a):
    from goblindma_v2r2 import run_duplex_v1
    size, same, lat, arb, total = a
    o = run_duplex_v1(card_cfg(lat=lat), size, total=total, same_bank=same, arb=arb, lease_hold=CAL_LEASE_HOLD)
    return a, o


def duplex():
    from multiprocessing import Pool
    med = lambda v: sorted(v)[1]
    cases = [(4096, 'other'), (4096, 'same'), (1 << 20, 'other'), (1 << 20, 'same')]
    jobs = [(sz, pl == 'same', lat, (1, 0), 16 << 20) for lat in (CAL_HOST_LAT, CAL_HOST_LAT_DUPLEX) for sz, pl in cases]
    jobs += [(4096, False, lat, (1, 0), 4 << 20) for lat in (160, 164, 166, 170, 172, 176, 180)]
    jobs += [(sz, False, CAL_HOST_LAT, arb, 4 << 20) for arb in ((4, 8), (8, 8), (64, 8)) for sz in (4096, 1 << 20)]
    with Pool(8) as pool:
        res = dict(pool.map(_dup_job, jobs))
    print()
    print('== 1f. Both directions at once, v1.5 (goblindma-tool --duplex): model, RTL bench and card, MB/s H2C / C2H ==')
    print('-- model against the RTL bench (host latency %d, nothing fitted): stall = line-port stall cycles per lease lookup' % CAL_HOST_LAT)
    print('desc   placement   RTL bench            model                res% H2C  C2H   stall: bench model')
    worst_sim = 0.0
    for sz, pl in cases:
        b = RTL_DUPLEX[(sz, pl)]
        o = res[(sz, pl == 'same', CAL_HOST_LAT, (1, 0), 16 << 20)]
        r = (pct(o['h2c'], b[0]), pct(o['c2h'], b[1]))
        worst_sim = max(worst_sim, abs(r[0]), abs(r[1]))
        print('%-6s %-9s  %6.0f / %6.0f      %6.0f / %6.0f      %+5.1f %+5.1f        %5.0f %5.0f'
              % ('%dK' % (sz // 1024), pl, b[0], b[1], o['h2c'], o['c2h'], r[0], r[1], b[2], o['stall_per_page']))
    print('worst |residual| %.1f %% (gate 5 %%)' % worst_sim)
    print()
    print('-- the two regimes: 4 KiB, other bank, against the host latency (HIP cycles; 4 MiB per direction)')
    print('RTL bench:  ' + '  '.join('%d: %.0f/%.0f (%.0f)' % r for r in RTL_DUPLEX_LAT))
    print('model:      ' + '  '.join('%d: %.0f/%.0f (%.0f)' % (lat, res[(4096, False, lat, (1, 0), 4 << 20)]['h2c'],
                                                         res[(4096, False, lat, (1, 0), 4 << 20)]['c2h'],
                                                         res[(4096, False, lat, (1, 0), 4 << 20)]['stall_per_page'])
                                     for lat in (160, 164, 166, 170, 172, 176, 180)))
    print('Below about 170 (bench: 174) the two channels lock page for page: every line alternates with a line of the other')
    print('direction. Above about 180 they run in anti-phase. The card sits in the narrow band between.')
    print()
    print('-- card rows (median of 3 runs; range in brackets). B: host latency %d as for one direction. B2: %d, chosen inside the' % (CAL_HOST_LAT, CAL_HOST_LAT_DUPLEX))
    print('   transition band on the 4 KiB rows only (bench equivalent: 171). The 1 MiB rows are not fitted.')
    print('desc   placement   card H2C / C2H [H2C range]      model B          res%          model B2         res%          stall: card B2')
    worst = {}
    for sz, pl in cases:
        h, c, st = CARD_DUPLEX[(sz, pl)]
        row = '%-6s %-9s  %6.0f / %6.0f [%4.0f-%4.0f]   ' % ('%dK' % (sz // 1024), pl, med(h), med(c), min(h), max(h))
        for lat in (CAL_HOST_LAT, CAL_HOST_LAT_DUPLEX):
            o = res[(sz, pl == 'same', lat, (1, 0), 16 << 20)]
            r = (pct(o['h2c'], med(h)), pct(o['c2h'], med(c)))
            worst[(sz, pl, lat)] = max(abs(r[0]), abs(r[1]))
            row += '%6.0f / %6.0f  %+5.1f %+5.1f   ' % (o['h2c'], o['c2h'], r[0], r[1])
        row += '   %5.0f %5.0f' % (med(st), res[(sz, pl == 'same', CAL_HOST_LAT_DUPLEX, (1, 0), 16 << 20)]['stall_per_page'])
        print(row)
    w4 = max(v for (sz, pl, lat), v in worst.items() if sz == 4096 and lat == CAL_HOST_LAT_DUPLEX)
    wo = worst[(1 << 20, 'other', CAL_HOST_LAT_DUPLEX)]
    ws = worst[(1 << 20, 'same', CAL_HOST_LAT_DUPLEX)]
    print('with B2: 4 KiB worst %.1f %%; 1 MiB other bank %.1f %%; 1 MiB same bank %.1f %% (gate 10 %%)' % (w4, wo, ws))
    ok = worst_sim <= 5.0 and w4 <= 10.0
    print('DUPLEX CHECK: model against the RTL bench %s; card 4 KiB rows %s; card 1 MiB other bank %s; card 1 MiB same bank %s'
          % ('PASS' if worst_sim <= 5.0 else 'FAIL', 'PASS (B2)' if w4 <= 10.0 else 'FAIL',
             'PASS' if wo <= 10.0 else 'FAIL', 'PASS' if ws <= 10.0 else 'FAIL (unexplained, see the design, section 12)'))
    print()
    print('== 1g. Step-1 build: v1.5 engine with a turn arbiter at the line port (turn lines, wait cycles), both directions ==')
    print('RTL bench with a simulation copy of the engine (host latency %d). MB/s H2C / C2H.' % CAL_HOST_LAT)
    print('turn wait   4 KiB            1 MiB other bank    1 MiB same bank')
    for (turn, wait), (a, b, c) in sorted(RTL_STEP1.items()):
        print('%4d %4d   %5.0f / %5.0f    %5.0f / %5.0f       %s' % (turn, wait, a[0], a[1], b[0], b[1],
                                                              '%5.0f / %5.0f' % c if c else '-'))
    print('model (same arbiter): ' + '; '.join(
        '(%d, %d) 4 KiB %.0f/%.0f, 1 MiB %.0f/%.0f' % (arb + (res[(4096, False, CAL_HOST_LAT, arb, 4 << 20)]['h2c'],
                                                           res[(4096, False, CAL_HOST_LAT, arb, 4 << 20)]['c2h'],
                                                           res[(1 << 20, False, CAL_HOST_LAT, arb, 4 << 20)]['h2c'],
                                                           res[(1 << 20, False, CAL_HOST_LAT, arb, 4 << 20)]['c2h']))
        for arb in ((4, 8), (8, 8), (64, 8))))
    print('Chosen for step 1: turn 4, wait 8 (the 2026-11-16 design said 64 and 8).')
    return ok


def rev2():
    g = lambda **k: card_cfg(**k)
    lats = (100, 200, 400, 600)
    print()
    print('== 4. Rev 2 predictions, GB/s (steady state over 0.75 ms after 0.25 ms warm-up; host: oldest read first, no RX idle) ==')
    print('Design point: 512-bit engine at 200 MHz, 32 tags, 64 slots, descriptor prefetch, DDR turns of 64 lines, lease prefetch.')
    print('Columns: H2C / C2H. "no stall": a DDR port that takes a line every cycle. "card": DdrCard, streams in different banks.')
    print('"same bank": worst case, every direction change also changes the row in one bank (a floor; the streams do not stay aligned).')
    print()
    print('-- 4a. PRIMARY: 4 KiB descriptors, both directions at once, MPS 128 / MRRS 512')
    print('completion  latency us    no stall        card          card, same bank')
    prim = {}
    for cpl in (64, 128):
        for lat in lats:
            a = run2(g(cpl_max=cpl, lat=lat), ddr='ideal')
            b = run2(g(cpl_max=cpl, lat=lat))
            c = run2(g(cpl_max=cpl, lat=lat), same_bank=True)
            prim[(cpl, lat)] = b
            print('  %3d B       %.1f       %5.2f / %5.2f   %5.2f / %5.2f   %5.2f / %5.2f'
                  % (cpl, lat * 0.004, a['h2c'], a['c2h'], b['h2c'], b['c2h'], c['h2c'], c['c2h']))
    print()
    print('-- 4b. 4 KiB descriptors, one direction at a time')
    print('completion  latency us    H2C no stall  H2C card')
    single = {}
    for cpl in (64, 128):
        for lat in lats:
            a = run2(g(cpl_max=cpl, lat=lat), c2h=False, ddr='ideal')
            b = run2(g(cpl_max=cpl, lat=lat), c2h=False)
            single[(cpl, lat)] = b
            print('  %3d B       %.1f          %5.2f        %5.2f' % (cpl, lat * 0.004, a['h2c'], b['h2c']))
    a = run2(g(), h2c=False, ddr='ideal')
    b = run2(g(), h2c=False)
    print('C2H alone (no host read latency in the path): no stall %.2f, card %.2f' % (a['c2h'], b['c2h']))
    c_single = b
    print()
    print('-- 4c. 1 MiB descriptors')
    print('completion  latency us    both no stall   both card      H2C alone card   C2H alone card')
    for cpl in (64, 128):
        for lat in (200, 600):
            a = run2(g(cpl_max=cpl, lat=lat), desc_bytes=1 << 20, ddr='ideal')
            b = run2(g(cpl_max=cpl, lat=lat), desc_bytes=1 << 20)
            c = run2(g(cpl_max=cpl, lat=lat), desc_bytes=1 << 20, c2h=False)
            d = run2(g(cpl_max=cpl, lat=lat), desc_bytes=1 << 20, h2c=False)
            print('  %3d B       %.1f       %5.2f / %5.2f   %5.2f / %5.2f       %5.2f            %5.2f'
                  % (cpl, lat * 0.004, a['h2c'], a['c2h'], b['h2c'], b['c2h'], c['h2c'], d['c2h']))
    print()
    print('-- 4d. Decisions by number: 4 KiB, both directions, 128 B completions, latency 0.8 us, card')
    variants = (
        ('chosen: turn 64, lease prefetch, 64 slots', R2Params(), {}),
        ('DDR turn 1 (v1 arbiter: alternate lines)', R2Params(turn=1), {}),
        ('DDR turn 8', R2Params(turn=8), {}),
        ('DDR turn 16', R2Params(turn=16), {}),
        ('DDR turn 256', R2Params(turn=256), {}),
        ('no lease prefetch (adapter unchanged)', R2Params(lease_prefetch=False), {}),
        ('no lease prefetch, turn 1', R2Params(lease_prefetch=False, turn=1), {}),
        ('128 slots', R2Params(slots=128), {}),
        ('64 tags (HIP option, UNVERIFIED)', R2Params(tags=64), {}),
        ('C2H read-ahead window 96 lines', R2Params(c2h_window=96), {}),
        ('H2C output FIFO 64 lines', R2Params(out_fifo=64), {}),
        ('MPS 256', R2Params(), dict(mps=256)),
    )
    print('variant                                      different bank    same bank')
    for name, par, kw in variants:
        b = run2(g(**kw), par=par)
        c = run2(g(**kw), par=par, same_bank=True)
        print('%-42s  %5.2f / %5.2f   %5.2f / %5.2f' % (name, b['h2c'], b['c2h'], c['h2c'], c['c2h']))
    print()
    print('-- 4e. Predicted counters for card validation (cycles per 4 KiB page of that direction; 128 B completions, 0.8 us)')
    for name, r in (('4 KiB both directions', prim[(128, 200)]), ('4 KiB H2C alone', single[(128, 200)]), ('4 KiB C2H alone', c_single)):
        st = r['stall']
        print('%s: H2C %.2f C2H %.2f GB/s; reorder slots peak %d; TX beats used %.0f %%' % (name, r['h2c'], r['c2h'], r['max_slots'], 100 * r['tx_util']))
        print('   H2C: no slot %.1f, no completion space %.1f, no tag %.1f, head slot incomplete %.1f, DDR not ready %.1f, not its turn %.1f; fast path %.1f'
              % (st['h_no_slot'], st['h_no_credit'], st['h_no_tag'], st['h_head_wait'], st['h_ddr'], st['h_not_turn'], r.get('fp_w', 0)))
        print('   C2H: read window full %.1f, DDR not ready %.1f, not its turn %.1f, staging short %.1f, line FIFO full %.1f; fast path %.1f'
              % (st['c_window'], st['c_ddr'], st['c_not_turn'], st['c_stage_empty'], st['c_txq_full'], r.get('fp_r', 0)))


if __name__ == '__main__':
    ok = gate()
    print('GATE %s' % ('PASS' if ok else 'FAIL'))
    if '--duplex' in sys.argv:
        duplex()
        sys.exit(0 if ok else 1)
    if '--gate' not in sys.argv:
        ok_ddr = ddr_check()
        print('DDR MODEL CHECK %s' % ('PASS' if ok_ddr else 'FAIL'))
        duplex()
        bounds()
        ranking()
        if '--first-pass' in sys.argv:
            v2()
        rev2()
    sys.exit(0 if ok else 1)
