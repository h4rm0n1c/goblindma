# GoblinDMA v3: parked objectives (projected design)

Lessons from v1.5 through PR shell VERSION 4, and where the architecture hit
its limit: [GOBLINDMA_LESSONS_2026-11](GOBLINDMA_LESSONS_2026-11.md) (2026-11-24).
The revision plan that takes over from this list: [GOBLINDMA_3_PLAN](GOBLINDMA_3_PLAN.md).

Status (2026-11-19): **parked, not scheduled.** By user decision, GoblinDMA
2.5 closes lean (see the [plan](GOBLINDMA_PLAN.md)). Everything here was
part of the 2.5 or v1.5 plans and is kept for the day we want maximum
performance from the card, or a consumer needs more than 2.5 gives. Nothing
here has RTL, a fit or a card result. Numbers are the earlier models'
(INFERRED) unless marked.

## Why it is parked

- **Throughput already exceeds the known consumer.** AV1 1080p60 needs about
  0.19 GB/s of host DMA. `6LxBKR` does 2.83 / 3.09 GB/s one direction at
  4 KiB and 2.28 / 2.09 GB/s each way in 4 KiB duplex (CONFIRMED).
- **Logic is the encoder's binding resource.** GoblinDMA is about 13k ALMs
  with C3; the whole image about 27k against the 19.6k platform figure the
  AV1 budget assumes. More DMA logic comes straight out of encoder headroom.
- **The Phase C fits showed growth tips existing near-critical paths over**
  at 200 MHz (Phase C design note §11, C3).

## When to start v3

Start when one of these holds, and size the work by the consumer:

- a consumer needs more than about 2 GB/s each way in duplex, or more than
  2.8 / 3.1 GB/s one direction at small descriptors;
- the encoder is placed and fitted, and its leftover logic and RAM is known
  (so v3's area is a known cost);
- multi-process or kernel-driver use of the card is wanted.

## Objectives

### 1. Throughput: 2.5 steps 3-4 (from the 2.5 proposal §5.4, §6, §8)

- **Ready-line storage with strict credits:** a 128-line H2C ready FIFO and
  independently accounted C2H response/TX buffering, with explicit
  reservation, commit and reset states. Lets the line port hold long
  direction batches without starving.
- **512-bit bubble-free payload path:** one 512-bit line per AFI cycle,
  registered RAM reads and packet assembly.
- **Model:** with accepted batches of 64 lines, 4.1-4.7 GB/s each way in
  duplex with encoder reservations (T = 12 / 4 cycles per switch).
  Single-direction 4 KiB: H2C about 5.2-6.2, C2H about 6.3 GB/s.
- **Cost estimate:** about 61-72 M20K for the buffers (proposal §5.4), plus
  logic not yet estimated. Measure after each step.

### 2. Lease lookahead

Prefetch the next page's DDR lease so the lease adapter's 6-7 cycles per
4 KiB page are hidden (about 2.5 % at 4 KiB, CONFIRMED stall split). It
touches the memory service's trust boundary (`goblindma_ddr_lease`); do it
together with the AV1 platform's DDR scheduler if that is built first.
(Phase C design note §3.4.)

### 3. Host lifecycle beyond the lean set

- **Function-level reset:** find out whether our HIP advertises FLR;
  implement it or document the fallback. A secondary bus reset needs user
  approval each time. (v1.5 Phase D.)
- **Multiple open users / kernel driver:** per-process sessions beyond the
  single-user rule (review finding I8).

### 4. Full card validation (v1.5 Phase E remainder)

- Recovery: a hot reset under load (with approval).
- Fault injection: BME off mid-transfer.
- The second host, if available; cold boot from flash only on explicit
  instruction.
- Multi-hour soak (the lean set has about two hours).
- The 2.5 acceptance plan's full matrix (proposal §7): batch-length sweep,
  eight bank offsets, host-latency tails, at least ten repetitions per case.

### 5. Status mirror change detect (timing, found on the XZQhSD die map)

`word_mirror_cdc.sv` captures with `source_word != held_word` over a word
of more than 540 bits, so one wide compare drives every held bit's load
enable. C3 added the sequencer status to the word. On XZQhSD this mirror
holds 273 of the 300 worst AFI-clock paths (sources: `goblindma_seq_tp`,
engine, channel), worst +0.089 ns. On 6LxBKR it held 15, worst +0.229 ns
(CONFIRMED, `build/die-map/XZQhSD.tsv`, `6LxBKR.tsv`). It passes; it is
the first thing to fail when the DMA grows. Fix: register the compare (a
mirror one cycle late loses nothing) or split the word into chunks, each
with its own change flag. The image's single worst path (+0.010 ns,
channel `o_rd` to a channel RAM address) is separate.

The bad-page map's M20Ks moved out to columns X105/X115 in XZQhSD, because
C3's grant RAM filled the nearer columns. No critical path touches them;
the hot congestion bins beside them are a few long, relaxed hops.

### 6. Full reason counters

Per-layer stall-reason counters (2.5 proposal §4.3) if a v3 throughput
result is not explained by the existing arbitration counters.

## Not parked here

- **The shared DDR scheduler and QoS** (2.5 step 6) moved to AV1 platform
  integration: it is the memory service's arbiter, designed with the
  encoder's real clients.
- **The encode job protocol** (Phase C design note §9) is designed with the
  encoder.
- **GoblinDMA v2** (512-bit rebuild) stays superseded; v3 grows the 2.5
  engine instead (rationale in the [plan](GOBLINDMA_PLAN.md)).
