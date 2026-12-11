/*
 * goblindma-tool: libgoblindma front end (docs/GOBLINDMA_HOST.md).
 *
 *   goblindma-tool --selftest              offline: the library against a software
 *                                     model of the card (part of make check)
 *   goblindma-tool --inspect BDF           read-only snapshot over VFIO: single
 *                                     32-bit loads, no writes of any kind
 *   goblindma-tool --live BDF [BYTES [CHUNK]]
 *                                     hardware test: allocate card pages, move
 *                                     BYTES (default 64 KiB) host -> card ->
 *                                     host in CHUNK-byte descriptors (default
 *                                     4 KiB), compare, report rates
 *   goblindma-tool --reset-trial BDF [ROUNDS]
 *                                     hardware test: channel and engine
 *                                     resets under load (default 60 rounds),
 *                                     every cookie accounted once, then a
 *                                     verified round trip
 *
 *   goblindma-tool --faults BDF          hardware test: the lean-validation fault
 *                                     tests (unmapped host buffer, unowned card
 *                                     page, corrupted ring configuration, MSI
 *                                     disabled), each followed by recovery
 *   goblindma-tool --events BDF          hardware test: the platform event
 *                                     interrupt (2.5 step 6): self-test events
 *                                     raise exactly one MSI each on the chosen
 *                                     vector, none with the enable off
 *   goblindma-tool --pr-load BDF RBF [ROLE_ID]
 *                                     hardware test: load a persona into the
 *                                     PR shell's role region (volatile; a SOF
 *                                     load or power cycle restores the base)
 *                                     with DMA round trips during the freeze
 *   goblindma-tool --role-script BDF SCRIPT
 *   goblindma-tool --role-ddr-test BDF BASE_LINE LINES [check|read|write]
 *   goblindma-tool --pr-load-drain BDF ROLD_RBF
 *                                     hardware test: load ROLD over a ROLD
 *                                     that has DDR reads in flight, then
 *                                     check the new ROLD on the same pages
 *   goblindma-tool --role-ddr-live BDF [ROUNDS]
 *                                     hardware test: ROLD write/check on its
 *                                     own allocated pages while GoblinDMA
 *                                     moves 16 MiB each way, then a refused
 *                                     read-only run on page 0
 *                                     hardware test: replay a role window
 *                                     script (golden/gen-chain.c) on the
 *                                     active persona and compare every read
 *   goblindma-tool --soak BDF SECONDS [SEED]
 *                                     hardware test: both rings and the
 *                                     sequencer at once, random sizes, every
 *                                     byte checked, for SECONDS
 *
 * --inspect and --live need the endpoint bound to vfio-pci, alone in its
 * IOMMU group, running a CATAPULT_GOBLINDMA=1 image. Neither writes flash,
 * EEPROM or I2C. On an uncertain stop (the card might still reference host
 * memory) the process keeps its mappings and waits to be isolated.
 */
#define _GNU_SOURCE
#include "goblindma.h"
#include "goblindma_model.h"

#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <poll.h>
#include <sys/eventfd.h>

static void quarantine(const char *why)
{
	sigset_t all;
	fprintf(stderr,
		"UNCERTAIN FAIL-STOP: %s; this process keeps its VFIO mappings and host "
		"buffers. Do not kill it, reset or unbind the endpoint; reload the FPGA "
		"image with the endpoint isolated, then end this process.\n", why);
	fflush(stderr);
	sigfillset(&all);
	sigdelset(&all, SIGKILL);
	(void)sigprocmask(SIG_BLOCK, &all, NULL);
	for (;;)
		pause();
}

static void fill(uint8_t *p, size_t n, uint32_t seed)
{
	uint32_t x = seed ? seed : 0x9e3779b9U;
	for (size_t i = 0; i < n; i += 4) {
		x ^= x << 13; x ^= x >> 17; x ^= x << 5;
		memcpy(p + i, &x, 4);
	}
}

static uint64_t now_ns(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (uint64_t)t.tv_sec * 1000000000ULL + (uint64_t)t.tv_nsec;
}

/* Submit every chunk, polling as the ring allows; returns 0 when all
 * completed with status ok. pause_us lets the card advance (model) or
 * waits (live). Errors are returned with the first bad completion. */
static int run_channel(struct goblindma *v, int ch, uint64_t host, uint64_t card, uint32_t bytes,
		       uint32_t chunk, void (*wait)(void *), void *wait_ctx, struct goblindma_completion *bad)
{
	uint32_t submitted = 0, done = 0;
	uint16_t cookie = 1;
	unsigned spins = 0;
	while (done < bytes) {
		int queued = 0;
		while (submitted < bytes) {
			uint32_t n = bytes - submitted < chunk ? bytes - submitted : chunk;
			int r = goblindma_submit(v, ch, host + submitted, card + submitted, n, 0, cookie, 0);
			if (r == -EAGAIN)
				break;
			if (r < 0)
				return r;
			submitted += n;
			cookie++;
			queued = 1;
		}
		if (queued)
			goblindma_kick(v, ch);
		struct goblindma_completion c[16];
		int got = goblindma_poll(v, ch, c, 16);
		if (got < 0)
			return got;
		for (int i = 0; i < got; ++i) {
			if (c[i].status) {
				*bad = c[i];
				return -EPIPE;
			}
			done += c[i].bytes;
		}
		if (!got) {
			if (++spins > 2000000U)
				return -ETIMEDOUT;
			wait(wait_ctx);
		} else {
			spins = 0;
		}
	}
	return 0;
}

/* ---------------- selftest ---------------- */

static unsigned failures;
#define EXPECT(cond, ...) do { if (!(cond)) { failures++; fprintf(stderr, "SELFTEST FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); } } while (0)

/* The host waits; the model card advances meanwhile. */
static struct model *current_model;
static void model_wait(void *ctx)
{
	(void)ctx;
	model_ops()->pause_us(current_model, 10);
}

static struct goblindma *open_model(struct model **mp)
{
	struct goblindma *v = NULL;
	*mp = current_model = model_new();
	if (!*mp || goblindma_open_ops(&v, model_ops(), *mp) < 0)
		abort();
	return v;
}

static int reset_trial_run(struct goblindma *v, unsigned rounds, void (*wait)(void *), void *wait_ctx);

static int selftest(void)
{
	struct model *m;
	struct goblindma *v;
	struct goblindma_completion bad = {0};
	/* The legacy model has no v1.5 reset protocol. Do not continue after
	 * failed attach: the old tests assume every subsequent setup succeeds. */
	v = open_model(&m);
	if (goblindma_attach(v) != 0) {
		fprintf(stderr, "SELFTEST FAIL: model does not implement v1.5: %s\n", goblindma_error(v));
		(void)goblindma_close(v);
		model_free(m);
		return 1;
	}
	(void)goblindma_close(v);
	model_free(m);

	/* Identity checks, read only. */
	v = open_model(&m);
	model_fault(m, 0, MODEL_FAULT_WRONG_ID);
	EXPECT(goblindma_attach(v) == -ENODEV, "foreign image accepted");
	model_fault(m, 0, MODEL_FAULT_NONE);
	model_fault(m, 0, MODEL_FAULT_DDR_NOT_READY);
	EXPECT(goblindma_attach(v) == -EAGAIN, "DDR not ready not reported");
	model_fault(m, 0, MODEL_FAULT_NONE);
	model_fault(m, 0, MODEL_FAULT_DEAD);
	EXPECT(goblindma_attach(v) == -EIO && goblindma_dead(v), "dead endpoint not detected");
	EXPECT(goblindma_close(v) == 0, "close of a never-started dead handle");
	EXPECT(model_errors(m) == 0, "model violations in identity checks");
	model_free(m);

    /* A weights-only caller still gets start's default batching policy. */
    v = open_model(&m);
    EXPECT(goblindma_attach(v) == 0 && goblindma_set_line_weights(v, 8, 8, 1) == 0 &&
           goblindma_start(v) == 0, "weights-only start");
    EXPECT(goblindma_reg(v, GOBLINDMA_REG_EXT_POLICY) & GOBLINDMA_POLICY_BATCH, "weights-only default batching");
    EXPECT(goblindma_reg(v, GOBLINDMA_REG_EXT_BATCH) == 8 &&
           goblindma_reg(v, GOBLINDMA_REG_C2H_BATCH) == 8 &&
           goblindma_reg(v, GOBLINDMA_REG_ROLE_BATCH) == 1, "weights-only start changed weights");
    EXPECT(goblindma_close(v) == 0 && model_errors(m) == 0, "weights-only close");
    model_free(m);

	/* Normal operation: SQ 8 entries, CQ 4 (smaller than the SQ, so the card
	 * waits on CQ_HEAD), 64 descriptors per direction: many wraps, phase flips
	 * and full rings. */
	v = open_model(&m);
	EXPECT(goblindma_attach(v) == 0, "attach: %s", goblindma_error(v));
	const uint32_t bytes = 64U * 4096U;
	uint32_t pages[64];
	int contiguous = 0;
	EXPECT(goblindma_card_alloc(v, pages, 64, &contiguous) == 0 && contiguous, "card allocation");
	struct goblindma_buf src, dst;
	EXPECT(goblindma_buf_alloc(v, bytes, GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE, &src) == 0 && goblindma_buf_alloc(v, bytes, GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE, &dst) == 0, "buffers");
	EXPECT(goblindma_channel_setup(v, GOBLINDMA_H2C, 3, 2, 0) == 0, "setup h2c: %s", goblindma_error(v));
	EXPECT(goblindma_channel_setup(v, GOBLINDMA_C2H, 3, 2, 1) == 0, "setup c2h: %s", goblindma_error(v));
	/* 2.5 line policy: range checked, taken before start, refused once live. */
	EXPECT(goblindma_set_line_policy(v, 1, 0, 8) == -EINVAL && goblindma_set_line_policy(v, 1, 129, 8) == -EINVAL &&
	       goblindma_set_line_policy(v, 2, 4, 8) == -EINVAL && goblindma_set_line_policy(v, 1, 4, 256) == -EINVAL,
	       "line policy range");
	EXPECT(goblindma_set_line_policy(v, 1, 16, 4) == 0 && goblindma_reg(v, GOBLINDMA_REG_EXT_BATCH) == 16 &&
	       goblindma_reg(v, GOBLINDMA_REG_EXT_IDLE) == 4 && goblindma_reg(v, GOBLINDMA_REG_EXT_POLICY) == 1,
	       "line policy: %s", goblindma_error(v));
	EXPECT(goblindma_set_line_weights(v, 0, 4, 4) == -EINVAL &&
           goblindma_set_line_weights(v, 4, 129, 4) == -EINVAL &&
           goblindma_set_line_weights(v, 4, 4, 129) == -EINVAL, "weight range");
    EXPECT(goblindma_set_line_weights(v, 16, 8, 1) == 0 &&
           goblindma_reg(v, GOBLINDMA_REG_C2H_BATCH) == 8 &&
           goblindma_reg(v, GOBLINDMA_REG_ROLE_BATCH) == 1, "three line weights");
	EXPECT(goblindma_start(v) == 0, "start: %s", goblindma_error(v));
	EXPECT(goblindma_reg(v, GOBLINDMA_REG_EXT_BATCH) == 16 && goblindma_reg(v, GOBLINDMA_REG_EXT_IDLE) == 4,
	       "start overrode the chosen line policy");
    EXPECT(goblindma_reg(v, GOBLINDMA_REG_ROLE_BATCH) == 1 &&
           goblindma_reg(v, GOBLINDMA_REG_C2H_BATCH) == 8 &&
           goblindma_set_line_weights(v, 4, 4, 4) == -EINVAL, "start/live weight contract");
	EXPECT(goblindma_set_line_policy(v, 0, 4, 8) == -EINVAL, "line policy accepted while live");
	{
		uint32_t arb[GOBLINDMA_ARB_COUNTERS];
		EXPECT(goblindma_arb_counters(v, arb) == 0, "arbitration counters");
	}
	fill(src.va, bytes, 7);
	uint64_t card = (uint64_t)pages[0] * 4096U;
	unsigned reads_before = model_bar2_reads(m);
	EXPECT(run_channel(v, GOBLINDMA_H2C, src.iova, card, bytes, 4096, model_wait, v, &bad) == 0, "h2c stream");
	EXPECT(run_channel(v, GOBLINDMA_C2H, dst.iova, card, bytes, 4096, model_wait, v, &bad) == 0, "c2h stream");
	EXPECT(model_bar2_reads(m) == reads_before, "fast path read %u card registers",
	       model_bar2_reads(m) - reads_before);
	EXPECT(!memcmp(src.va, dst.va, bytes), "round trip data differ");
	EXPECT(model_completed(m, 0) == 64 && model_completed(m, 1) == 64, "completion counts");

	/* Full ring: 7 descriptors fit in an 8-entry SQ, the 8th waits. */
	for (int i = 0; i < 7; ++i)
		EXPECT(goblindma_submit(v, GOBLINDMA_H2C, src.iova, card, 4096, 0, 100, 0) == 0, "fill %d", i);
	EXPECT(goblindma_submit(v, GOBLINDMA_H2C, src.iova, card, 4096, 0, 100, 0) == -EAGAIN, "full SQ accepted");
	EXPECT(goblindma_buf_free(v, &src) == -EBUSY, "buffer freed with descriptors outstanding");
	goblindma_kick(v, GOBLINDMA_H2C);
	{
		struct goblindma_completion c[8];
		unsigned got = 0;
		for (unsigned i = 0; i < 1000 && got < 7; ++i) {
			int r = goblindma_poll(v, GOBLINDMA_H2C, c, 8);
			got += r > 0 ? (unsigned)r : 0;
			model_wait(v);
		}
		EXPECT(got == 7 && goblindma_sq_space(v, GOBLINDMA_H2C) == 7, "drain after full ring");
	}

	/* Host-side rejection: nothing reaches the card. */
	EXPECT(goblindma_submit(v, GOBLINDMA_H2C, src.iova + 256, card, 4096, 0, 1, 1) == -EINVAL, "misaligned host");
	EXPECT(goblindma_submit(v, GOBLINDMA_H2C, src.iova, card, 100, 0, 1, 1) == -EINVAL, "length not 256-multiple");
	EXPECT(goblindma_submit(v, GOBLINDMA_H2C, 0x7000000000ULL, card, 4096, 0, 1, 1) == -EINVAL, "unmapped host range");

	/* Card errors: DDR error stops the channel; channel reset recovers. */
	model_fault(m, GOBLINDMA_H2C, MODEL_FAULT_DDR);
	EXPECT(run_channel(v, GOBLINDMA_H2C, src.iova, card, 8192, 4096, model_wait, v, &bad) == -EPIPE &&
	       bad.status == GOBLINDMA_E_DDR && bad.cookie == 1, "DDR error not reported (status %u cookie %u)",
	       bad.status, bad.cookie);
	EXPECT(goblindma_channel_stopped(v, GOBLINDMA_H2C), "channel not stopped");
	EXPECT(goblindma_submit(v, GOBLINDMA_H2C, src.iova, card, 4096, 0, 1, 1) == -EPIPE, "submit to a stopped channel");
	EXPECT(goblindma_channel_reset(v, GOBLINDMA_H2C) == 0, "channel reset: %s", goblindma_error(v));
	EXPECT(run_channel(v, GOBLINDMA_H2C, src.iova, card, bytes, 8192, model_wait, v, &bad) == 0, "after channel reset");

	/* A page the DMA client does not own: the card refuses it (DDR error). */
	EXPECT(goblindma_submit(v, GOBLINDMA_C2H, dst.iova, 4096ULL * 600, 4096, 0, 1, 1) == -EINVAL, "unowned page not refused");
	EXPECT(goblindma_channel_reset(v, GOBLINDMA_C2H) == 0, "c2h reset");

	/* Starvation: engine reset recovers both channels. */
	model_fault(m, GOBLINDMA_C2H, MODEL_FAULT_STARVE);
	EXPECT(run_channel(v, GOBLINDMA_C2H, dst.iova, card, 4096, 4096, model_wait, v, &bad) == -EPIPE &&
	       bad.status == GOBLINDMA_E_STARVED && bad.cookie == 0, "starvation not reported");
	EXPECT(GOBLINDMA_STATUS_USABLE_TAGS(goblindma_reg(v, GOBLINDMA_REG_STATUS)) == 0, "quarantine not visible");
	EXPECT(goblindma_engine_reset(v) == 0, "engine reset: %s", goblindma_error(v));
	memset(dst.va, 0, bytes);
	EXPECT(run_channel(v, GOBLINDMA_C2H, dst.iova, card, 4096, 4096, model_wait, v, &bad) == -EPIPE && bad.status == GOBLINDMA_E_STARVED, "quarantine persists after engine reset");

	/* Orderly stop: bus mastering off, then everything released. */
	EXPECT(goblindma_stop(v) == 0, "stop: %s", goblindma_error(v));
	EXPECT(goblindma_buf_free(v, &src) == 0, "free after stop");
	EXPECT(goblindma_close(v) == 0, "close");
	EXPECT(model_mapped(m) == 0, "%u IOVA mappings left after close", model_mapped(m));
	EXPECT(model_errors(m) == 0, "%u model violations", model_errors(m));
	model_free(m);

	/* Uncertain stop: the engine never reports idle. Nothing is unmapped. */
	v = open_model(&m);
	struct goblindma_buf b;
	EXPECT(goblindma_attach(v) == 0 && goblindma_buf_alloc(v, 4096, GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE, &b) == 0 &&
	       goblindma_channel_setup(v, GOBLINDMA_H2C, 2, 2, -1) == 0 && goblindma_start(v) == 0, "setup");
	model_fault(m, 0, MODEL_FAULT_NEVER_IDLE);
	EXPECT(goblindma_stop(v) == -EIO && goblindma_uncertain(v), "never-idle engine not uncertain");
	EXPECT(goblindma_buf_free(v, &b) == -EBUSY, "buffer released while uncertain");
	EXPECT(goblindma_close(v) == -EBUSY && model_mapped(m) == 3, "mappings released while uncertain");
	EXPECT(model_errors(m) == 0, "%u model violations", model_errors(m));
	/* v and m are deliberately leaked: an uncertain handle keeps its memory. */

	/* Dead endpoint while running: close refuses to release. */
	v = open_model(&m);
	EXPECT(goblindma_attach(v) == 0 && goblindma_channel_setup(v, GOBLINDMA_H2C, 2, 2, -1) == 0 && goblindma_start(v) == 0, "setup");
	model_fault(m, 0, MODEL_FAULT_DEAD);
	(void)goblindma_reg(v, GOBLINDMA_REG_STATUS);
	EXPECT(goblindma_dead(v) && goblindma_close(v) == -EBUSY && model_mapped(m) == 2, "dead endpoint released memory");

	/* v1.5 reset, ownership, corruption, directions, MSI and diagnostics. */
	v = open_model(&m);
	uint32_t p; struct goblindma_buf rb, wb; uint16_t aborted[4]; struct goblindma_completion one;
	EXPECT(!goblindma_attach(v) && !goblindma_card_alloc(v,&p,1,NULL), "v15 attach/pages");
	EXPECT(!goblindma_buf_alloc(v,4096,GOBLINDMA_DEV_READ,&rb) && !goblindma_buf_alloc(v,4096,GOBLINDMA_DEV_WRITE,&wb), "v15 buffers");
	EXPECT(goblindma_channel_setup(v,0,3,3,4)==-EINVAL, "MSI vector limit");
	EXPECT(!goblindma_channel_setup(v,0,3,3,1), "v15 setup");
	int ev[2] = {eventfd(0, EFD_NONBLOCK), eventfd(0, EFD_NONBLOCK)};
	EXPECT(ev[0]>=0 && ev[1]>=0, "eventfds");
	EXPECT(goblindma_irq_enable(v,ev,1)==-EINVAL && !goblindma_irq_enable(v,ev,2), "MSI count");
	model_reset_delay(m,3,0); EXPECT(!goblindma_start(v), "delayed reset ack");
	EXPECT(goblindma_submit(v,0,wb.iova,(uint64_t)p*4096,4096,0,1,0)==-EINVAL, "direction rejection");
	EXPECT(!goblindma_submit(v,0,rb.iova,(uint64_t)p*4096,4096,0,77,0), "aborted submit");
	EXPECT(!goblindma_channel_reset(v,0) && goblindma_take_aborted(v,0,aborted,4)==1 && aborted[0]==77 && !goblindma_take_aborted(v,0,aborted,4), "aborted once");
	EXPECT(!goblindma_submit(v,0,rb.iova,(uint64_t)p*4096,4096,GOBLINDMA_DESC_IRQ,78,1) && goblindma_wait(v,0,&one,1,100)==1, "wait with MSI");
	model_set_fault(m,0,2); EXPECT(goblindma_channel_fault(v,0)==2 && goblindma_wait(v,0,&one,1,0)==-EIO, "fault reporting");
	EXPECT(!goblindma_channel_reset(v,0) && !goblindma_channel_fault(v,0), "soft fault reset");
	EXPECT(!goblindma_stop(v) && !goblindma_close(v), "v15 close"); model_free(m); close(ev[0]); close(ev[1]);
	v = open_model(&m); EXPECT(!goblindma_attach(v) && !goblindma_card_alloc(v,&p,1,NULL) && !goblindma_buf_alloc(v,4096,3,&rb) && !goblindma_channel_setup(v,0,3,3,-1) && !goblindma_start(v), "poll wait setup");
	EXPECT(!goblindma_submit(v,0,rb.iova,(uint64_t)p*4096,4096,0,79,1) && goblindma_wait(v,0,&one,1,100)==1 && goblindma_wait(v,0,&one,1,0)==-ETIMEDOUT, "wait without MSI");
	EXPECT(!goblindma_stop(v) && !goblindma_close(v), "poll wait close"); model_free(m);
	/* Phase C: prefetch and the stop record. A DDR error on the first of four
	 * H2C descriptors with prefetch on: the next one had started (partial),
	 * the other two never did. Without prefetch none had started. A reset
	 * that finds the head descriptor mid-transfer reports it partial. */
	for (int pf = 1; pf >= 0; pf--) {
		struct goblindma_aborted ab[8]; uint32_t pp[4]; struct goblindma_buf sb;
		v = open_model(&m);
		EXPECT(!goblindma_attach(v) && !goblindma_card_alloc(v,pp,4,NULL) && !goblindma_buf_alloc(v,16384,GOBLINDMA_DEV_READ,&sb) &&
		       !goblindma_channel_setup(v,0,3,3,-1), "prefetch setup");
		EXPECT(goblindma_set_prefetch(v, 2) == -EINVAL && !goblindma_set_prefetch(v, (unsigned)pf) && !goblindma_start(v), "prefetch start");
		EXPECT(!!(goblindma_reg(v, GOBLINDMA_REG_EXT_POLICY) & GOBLINDMA_POLICY_PREFETCH(0)) == pf &&
		       !(goblindma_reg(v, GOBLINDMA_REG_EXT_POLICY) & GOBLINDMA_POLICY_PREFETCH(1)), "prefetch policy bits");
		EXPECT(goblindma_set_prefetch(v, 1) == -EINVAL, "prefetch changed while live");
		fill(sb.va, 16384, 0x77);
		memset(model_card(m, (uint64_t)pp[0] * 4096U, 16384), 0, 16384);
		model_fault(m, 0, MODEL_FAULT_DDR);
		for (unsigned i = 0; i < 4; i++)
			EXPECT(!goblindma_submit(v, 0, sb.iova + 4096U * i, (uint64_t)pp[i] * 4096U, 4096, 0, (uint16_t)(10 + i), i == 3), "prefetch submit");
		EXPECT(goblindma_wait(v,0,&one,1,100) == 1 && one.status == GOBLINDMA_E_DDR && one.cookie == 10, "prefetch DDR error");
		EXPECT(!goblindma_channel_reset(v,0) && goblindma_take_aborted_ex(v,0,ab,8) == 3 && ab[0].cookie == 11 && ab[0].partial == pf &&
		       ab[1].cookie == 12 && !ab[1].partial && ab[2].cookie == 13 && !ab[2].partial && !goblindma_take_aborted_ex(v,0,ab,8),
		       "stop record classification (prefetch %d)", pf);
		EXPECT((memcmp(model_card(m, (uint64_t)pp[1] * 4096U, 2048), (uint8_t *)sb.va + 4096, 2048) == 0) == pf, "partial write visible");
		/* abort with the head descriptor mid-transfer */
		for (unsigned i = 0; i < 2; i++)
			EXPECT(!goblindma_submit(v, 0, sb.iova, (uint64_t)pp[0] * 4096U, 4096, 0, (uint16_t)(20 + i), i == 1), "abort submit");
		model_abort_midway(m, 0);
		EXPECT(!goblindma_channel_reset(v,0) && goblindma_take_aborted_ex(v,0,ab,8) == 2 && ab[0].cookie == 20 && ab[0].partial &&
		       ab[1].cookie == 21 && !ab[1].partial, "abort mid-transfer classification");
		EXPECT(!goblindma_submit(v, 0, sb.iova, (uint64_t)pp[0] * 4096U, 4096, 0, 30, 1) && goblindma_wait(v,0,&one,1,100) == 1 &&
		       !one.status && !(goblindma_reg(v, GOBLINDMA_REG_EXT_STOP(0)) & 1U), "record cleared on restart");
		EXPECT(!goblindma_stop(v) && !goblindma_close(v) && model_errors(m) == 0, "prefetch close (%u violations)", model_errors(m));
		model_free(m);
	}
	/* Phase C sequencer input against the model: a grant, the BAR2 test
	 * producer, every refusal reason, and an error in a sequencer descriptor
	 * stopping the channel without a CQ entry until a reset. */
	{
		uint32_t pp[2]; struct goblindma_buf sb; struct goblindma_seq_status st;
		int contig = 0;
		v = open_model(&m);
		EXPECT(!goblindma_attach(v) && !goblindma_card_alloc(v,pp,2,&contig) && contig &&
		       !goblindma_buf_alloc(v,16384,GOBLINDMA_DEV_READ|GOBLINDMA_DEV_WRITE,&sb) && !goblindma_channel_setup(v,0,3,3,-1), "seq setup");
		struct goblindma_grant gr = {5, 0x1111, sb.iova, sb.iova + 16384, (uint64_t)pp[0] * 4096U, (uint64_t)pp[0] * 4096U + 8192};
		struct goblindma_grant wide = {5, 0x1111, sb.iova, sb.iova + 16384, 0, 1ULL << 32};
		EXPECT(goblindma_seq_grant(v,0,4,&gr) == -EINVAL && goblindma_set_seq(v,4,0) == -EINVAL, "seq argument checks");
		EXPECT(!goblindma_seq_grant(v,0,0,&gr) && !goblindma_seq_grant(v,0,2,&wide) && !goblindma_seq_grant(v,0,1,NULL), "grants");
		EXPECT(!goblindma_set_seq(v,1,1) && !goblindma_start(v), "seq start");
		EXPECT((goblindma_reg(v, GOBLINDMA_REG_EXT_POLICY) & (GOBLINDMA_POLICY_SEQ(0) | GOBLINDMA_POLICY_SEQ(1) | GOBLINDMA_POLICY_TP)) ==
		       (GOBLINDMA_POLICY_SEQ(0) | GOBLINDMA_POLICY_TP), "seq policy bits");
		EXPECT(goblindma_seq_grant(v,0,0,&gr) == -EBUSY && goblindma_set_seq(v,0,0) == -EINVAL, "seq configuration while live");
		fill(sb.va, 16384, 0x5a);
		struct goblindma_tp_desc d = {sb.iova, pp[0] * 4096U, 4096, 0, 41, 0, 2, 5, 0x1111, 0xb0b, 7};
		EXPECT(!goblindma_tp_offer(v,0,&d) && !goblindma_seq_status(v,0,&st) && st.records == 1 && st.last_status == 0 &&
		       st.last_bytes == 4096 && st.last_sequence == 7 && st.last_job == 0xb0b && st.last_context == 5 &&
		       st.last_source == 2 && st.last_epoch == 0x1111 && !st.refused, "test producer accepted");
		EXPECT(!memcmp(model_card(m, (uint64_t)pp[0] * 4096U, 4096), sb.va, 4096), "test producer data");
		for (unsigned r = 1; r <= 5; r++) {
			struct goblindma_tp_desc e = d;
			if (r == 1) e.grant = 1;                       /* not valid */
			if (r == 2) e.epoch = 0x1112;
			if (r == 3) e.len = 100;
			if (r == 4) e.host = sb.iova + 16384;
			if (r == 5) e.card = pp[0] * 4096U + 8192;     /* past the grant's card end */
			EXPECT(!goblindma_tp_offer(v,0,&e) && !goblindma_seq_status(v,0,&st) && st.last_status == GOBLINDMA_SEQ_REFUSED &&
			       st.last_reason == r && st.refused == r && !st.last_bytes, "refusal reason %u", r);
		}
		/* inside the wide grant but on a page the DMA does not own: DDR error */
		struct goblindma_tp_desc bad = d; bad.grant = 2; bad.card = (pp[0] + 64U) * 4096U; bad.sequence = 9;
		EXPECT(!goblindma_tp_offer(v,0,&bad) && !goblindma_seq_status(v,0,&st) && st.last_status == GOBLINDMA_E_DDR &&
		       st.stop_source == 1 && (goblindma_reg(v, 0x128U) & 7U) == GOBLINDMA_E_DDR, "sequencer error stops the channel");
		uint32_t go0 = goblindma_reg(v, GOBLINDMA_REG_TP_GO);
		EXPECT(goblindma_tp_offer(v,0,&d) == -ETIMEDOUT && ((goblindma_reg(v, GOBLINDMA_REG_TP_GO) ^ go0) & 0xffff00U) == 0,
		       "stopped channel leaves the offer pending");
		EXPECT(!goblindma_channel_reset(v,0) && ((goblindma_reg(v, GOBLINDMA_REG_TP_GO) >> 16) - (go0 >> 16)) % 256U == 1U,
		       "reset cancels the pending offer");
		EXPECT(!goblindma_tp_offer(v,0,&d) && !goblindma_seq_status(v,0,&st) && st.last_status == 0,
		       "sequencer after reset");
		EXPECT(!goblindma_submit(v,0,sb.iova,(uint64_t)pp[1]*4096U,4096,0,42,1) && goblindma_wait(v,0,&one,1,100) == 1 && !one.status &&
		       one.cookie == 42, "host descriptor beside the sequencer");
		EXPECT(!goblindma_stop(v) && !goblindma_close(v) && model_errors(m) == 0, "seq close (%u violations)", model_errors(m));
		model_free(m);
	}
	/* Card page pool: the allocator never frees, so a later session reuses the
	 * pages an earlier one was granted; a reloaded card discards the pool. */
	{
		char dir[] = "/tmp/goblindma-pool-XXXXXX", path[64];
		EXPECT(mkdtemp(dir) != NULL, "pool temp dir");
		snprintf(path, sizeof(path), "%s/pages", dir);
		struct goblindma *a = NULL, *b = NULL, *c = NULL;
		uint32_t p1[4], p2[6], p3[4];
		unsigned reused, fresh, pooled;
		struct model *pm = model_new();
		EXPECT(pm && !goblindma_open_ops(&a, model_ops(), pm) && !goblindma_attach(a) && !goblindma_set_page_pool(a, path) &&
		       !goblindma_card_alloc(a, p1, 4, NULL), "pool session 1");
		goblindma_page_pool_stats(a, &reused, &fresh, &pooled);
		EXPECT(reused == 0 && fresh == 4 && pooled == 4 && !goblindma_close(a), "pool session 1 grants 4 fresh pages");
		EXPECT(!goblindma_open_ops(&b, model_ops(), pm) && !goblindma_attach(b) && !goblindma_set_page_pool(b, path) &&
		       !goblindma_card_alloc(b, p2, 6, NULL), "pool session 2");
		goblindma_page_pool_stats(b, &reused, &fresh, &pooled);
		EXPECT(reused == 4 && fresh == 2 && pooled == 6 && !memcmp(p1, p2, sizeof(p1)), "pool session 2 reuses 4, adds 2 (%u/%u/%u)",
		       reused, fresh, pooled);
		EXPECT(goblindma_set_page_pool(b, path) == -EINVAL && !goblindma_close(b), "pool path fixed after first use");
		model_free(pm);
		pm = model_new();   /* the FPGA reloaded: the allocator starts again */
		EXPECT(pm && !goblindma_open_ops(&c, model_ops(), pm) && !goblindma_attach(c) && !goblindma_set_page_pool(c, path) &&
		       !goblindma_card_alloc(c, p3, 4, NULL), "pool after reload");
		goblindma_page_pool_stats(c, &reused, &fresh, &pooled);
		EXPECT(reused == 0 && fresh == 4 && pooled == 4 && !goblindma_close(c), "pool discarded after reload (%u/%u/%u)",
		       reused, fresh, pooled);
		model_free(pm);
		unlink(path);
		rmdir(dir);
	}
	for (int kind=MODEL_CQ_HEAD; kind<=MODEL_CQ_ERROR_BYTES; kind++) {
		v=open_model(&m); EXPECT(!goblindma_attach(v) && !goblindma_card_alloc(v,&p,1,NULL) && !goblindma_buf_alloc(v,4096,3,&rb) && !goblindma_channel_setup(v,0,3,3,-1) && !goblindma_start(v), "corrupt setup");
		model_corrupt(m,(enum model_corruption)kind);
		EXPECT(!goblindma_submit(v,0,rb.iova,(uint64_t)p*4096,4096,0,80,1), "corrupt submit"); model_wait(v);
		EXPECT(goblindma_poll(v,0,&one,1)==-EPROTO && goblindma_uncertain(v) && goblindma_sq_space(v,0)==6 && goblindma_buf_free(v,&rb)==-EBUSY, "corrupt %d retained",kind);
	}
	v=open_model(&m); EXPECT(!goblindma_attach(v) && !goblindma_channel_setup(v,0,3,3,-1) && !goblindma_start(v), "hard fault setup");
	model_set_fault(m,0,4); EXPECT(goblindma_channel_reset(v,0)==-ETIMEDOUT && goblindma_uncertain(v), "hard fault never acknowledged");
	v=open_model(&m); EXPECT(!goblindma_attach(v) && !goblindma_channel_setup(v,0,3,3,-1), "timeout setup"); model_reset_delay(m,0,1);
	EXPECT(goblindma_start(v)==-ETIMEDOUT && goblindma_uncertain(v) && goblindma_close(v)==-EBUSY, "never ack retains mappings");

	{
		/* The diagnostic dump reads registers and ring state, nothing else. */
		v = open_model(&m);
		EXPECT(!goblindma_attach(v) && !goblindma_channel_setup(v, 1, 3, 3, -1) && !goblindma_start(v), "dump setup");
		char *txt = NULL; size_t len = 0;
		FILE *f = open_memstream(&txt, &len);
		EXPECT(f != NULL, "dump memstream");
		if (f) {
			goblindma_debug_dump(v, f);
			fclose(f);
			EXPECT(txt && strstr(txt, "DIAG regs: 000=") && strstr(txt, "DIAG ch1 sw: configured=1 stopped=0") &&
			       strstr(txt, " cqe[0]="), "dump content");
			free(txt);
		}
		EXPECT(!goblindma_stop(v) && !goblindma_close(v), "dump close");
		EXPECT(model_errors(m) == 0, "model violations in the dump");
		model_free(m);
	}
	{
		/* The hardware reset trial against the model (fewer rounds). */
		v = open_model(&m);
		EXPECT(reset_trial_run(v, 12, model_wait, v) == 0, "reset trial on the model");
		EXPECT(model_errors(m) == 0, "model violations in the reset trial");
		model_free(m);
	}
	if (failures) {
		fprintf(stderr, "GOBLINDMA_SELFTEST_FAIL failures=%u\n", failures);
		return 1;
	}
	printf("GOBLINDMA_SELFTEST_PASS stream=2x%u bytes rings=8/4 recoveries=channel,engine uncertain=kept dead=kept reset_ack=normal,delayed,never aborted=once cq_corrupt=checked direction=checked msi=checked wait=msi,poll fault=soft,hard ranges=checked unmap_retry=adversarial reset_trial=model diag_dump=checked prefetch=on,off stop_record=checked sequencer=grants,refusals,error page_pool=reuse,reload\n",
	       bytes);
	return 0;
}

/* ---------------- hardware ---------------- */

static int inspect(const char *bdf)
{
	struct goblindma *v;
	int r = goblindma_open_vfio(&v, bdf);
	if (r < 0) {
		fprintf(stderr, "open %s: %s (vfio-pci binding, isolated IOMMU group)\n", bdf, strerror(-r));
		return 2;
	}
	static const uint32_t regs[] = {0x000, 0x004, 0x008, 0x00c, 0x010, 0x014, 0x018, 0x01c,
					0x020, 0x024, 0x028, 0x02c, 0x030, 0x034, 0x038, 0x03c, 0x040, 0x044, 0x048, 0x04c, 0x050,
					0x054, 0x058, 0x05c, 0x060, 0x064, 0x068};
	for (unsigned i = 0; i < sizeof(regs) / sizeof(regs[0]) && !goblindma_dead(v); ++i)
		printf("BAR2+0x%03x=0x%08x\n", regs[i], goblindma_reg(v, regs[i]));
	if (!goblindma_dead(v) && (goblindma_reg(v, GOBLINDMA_REG_FEATURES) & GOBLINDMA_FEATURE_ECC_CSR)) {
		uint32_t st = goblindma_reg(v, GOBLINDMA_REG_ECC_STATUS), reader = goblindma_reg(v, GOBLINDMA_REG_ECC_READER);
		printf("ECC reader=%s%s sweeps=%u control=0x%08x sbe=%u dbe=%u dropped=%u sticky[sbe,dbe,drop]=%u%u%u "
		       "last_addr=0x%08x\n", (reader >> 16) & 1U ? "valid" : "no-data",
		       (reader >> 17) & 1U ? ",TIMEOUT" : "", reader & 0xffffU, goblindma_reg(v, GOBLINDMA_REG_ECC_CONTROL), (st >> 8) & 0xffU, (st >> 16) & 0xffU,
		       st >> 24, st & 1U, (st >> 1) & 1U, (st >> 2) & 1U, goblindma_reg(v, GOBLINDMA_REG_ECC_ERR_ADDR));
	}
	for (int ch = 0; ch < GOBLINDMA_CHANNELS && !goblindma_dead(v); ++ch)
		for (uint32_t off = 0; off <= 0x34 && !goblindma_dead(v); off += 4)
			printf("BAR2+0x%03x=0x%08x\n", GOBLINDMA_REG_CH(ch, off), goblindma_reg(v, GOBLINDMA_REG_CH(ch, off)));
	for (uint32_t off = 0; off < 32 && !goblindma_dead(v); off += 4)
		printf("BAR0+0x%03x=0x%08x\n", off, goblindma_bar0(v, off));
	if (!goblindma_dead(v))
		printf("BAR0+0x300=0x%08x\n", goblindma_bar0(v, 0x300));
	int dead = goblindma_dead(v);
	if (dead)
		fprintf(stderr, "%s\n", goblindma_error(v));
	(void)goblindma_close(v); /* nothing was started */
	return dead ? 3 : 0;
}

static void live_wait(void *ctx)
{
	(void)ctx;
	struct timespec t = {0, 2000};
	nanosleep(&t, NULL);
}

/* Transparent-huge-page backing of this process, in KiB (-1 if unknown). */
static long huge_kib(void)
{
	char line[256];
	long kib = -1;
	FILE *f = fopen("/proc/self/smaps_rollup", "r");
	if (!f)
		return -1;
	while (fgets(line, sizeof(line), f))
		if (sscanf(line, "AnonHugePages: %ld kB", &kib) == 1)
			break;
	fclose(f);
	return kib;
}

/* --no-prefetch (before the mode): run --live / --duplex with descriptor
 * prefetch off, for comparison on Phase C images (the library default is on). */
static int opt_no_prefetch;

/* Prefetch bits in force, read after start: -1 when the image has none. */
static int prefetch_state(struct goblindma *v)
{
	if (!(goblindma_reg(v, GOBLINDMA_REG_EXT_CAPS) & GOBLINDMA_EXT_CAP_PREFETCH))
		return -1;
	return (int)((goblindma_reg(v, GOBLINDMA_REG_EXT_POLICY) >> 8) & 3U);
}

static int live(const char *bdf, uint32_t bytes, uint32_t chunk)
{
	struct goblindma *v;
	struct goblindma_completion bad = {0};
	if (!bytes || bytes % 4096U || bytes > (16U << 20)) {
		fprintf(stderr, "BYTES must be a multiple of 4096 up to 16 MiB\n");
		return 2;
	}
	if (!chunk || chunk % 4096U || chunk > bytes) {
		fprintf(stderr, "CHUNK must be a multiple of 4096, at most BYTES\n");
		return 2;
	}
	int r = goblindma_open_vfio(&v, bdf);
	if (r < 0) {
		fprintf(stderr, "open %s: %s\n", bdf, strerror(-r));
		return 2;
	}
	if ((r = goblindma_attach(v)) < 0) {
		fprintf(stderr, "attach: %s\n", goblindma_error(v));
		(void)goblindma_close(v);
		return r == -EIO ? 3 : 1;
	}
	unsigned n = bytes / 4096U;
	uint32_t *pages = calloc(n, sizeof(*pages));
	int contiguous = 0;
	struct goblindma_buf src, dst;
	if (!pages || goblindma_card_alloc(v, pages, n, &contiguous) < 0 || !contiguous ||
	    goblindma_buf_alloc(v, bytes, GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE, &src) < 0 || goblindma_buf_alloc(v, bytes, GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE, &dst) < 0 ||
	    goblindma_channel_setup(v, GOBLINDMA_H2C, 6, 6, -1) < 0 || goblindma_channel_setup(v, GOBLINDMA_C2H, 6, 6, -1) < 0) {
		fprintf(stderr, "setup failed%s: %s\n", contiguous ? "" : " (card pages not contiguous)",
			goblindma_error(v));
		(void)goblindma_close(v);
		return 1;
	}
	if (opt_no_prefetch && goblindma_set_prefetch(v, 0) < 0) {
		fprintf(stderr, "prefetch off: %s\n", goblindma_error(v));
		(void)goblindma_close(v);
		return 1;
	}
	fill(src.va, bytes, (uint32_t)now_ns());
	uint64_t card = (uint64_t)pages[0] * 4096U;
	/* DDR counters (BAR2 0x040..0x050) before, between and after the two
	 * directions, so each direction's stalls can be read on their own. */
	uint32_t counters[5], mid[5], after[5];
	for (unsigned i=0;i<5;i++) counters[i] = goblindma_reg(v, GOBLINDMA_REG_DDR_LINES + 4*i);
	int ok = goblindma_start(v) == 0;
	int pf = ok ? prefetch_state(v) : -1;
	uint64_t t0 = now_ns();
	ok = ok && run_channel(v, GOBLINDMA_H2C, src.iova, card, bytes, chunk, live_wait, NULL, &bad) == 0;
	uint64_t t1 = now_ns();
	for (unsigned i=0;i<5;i++) mid[i] = goblindma_reg(v, GOBLINDMA_REG_DDR_LINES + 4*i);
	ok = ok && run_channel(v, GOBLINDMA_C2H, dst.iova, card, bytes, chunk, live_wait, NULL, &bad) == 0;
	uint64_t t2 = now_ns();
	if (!ok)
		fprintf(stderr, "transfer failed: %s (status %u %s, cookie %u)\n", goblindma_error(v), bad.status,
			goblindma_status_name(bad.status), bad.cookie);
	if (!ok)
		goblindma_debug_dump(v, stderr);
	int same = ok && !memcmp(src.va, dst.va, bytes);
	for (unsigned i=0;i<5;i++) after[i] = goblindma_reg(v, GOBLINDMA_REG_DDR_LINES + 4*i);
	long hk = huge_kib(); /* before close releases the buffers */
	unsigned pr, pf_, pp;
	goblindma_page_pool_stats(v, &pr, &pf_, &pp);
	if (goblindma_stop(v) < 0 || goblindma_close(v) < 0) {
		goblindma_debug_dump(v, stderr);
		quarantine(goblindma_error(v));
	}
	if (ok)
		printf("GOBLINDMA_LIVE_%s bytes=%u chunk=%u h2c=%.1f MB/s c2h=%.1f MB/s card_page=0x%x host_huge_kib=%ld ddr_lines=%u ddr_stall=%u ddr_active=%u lease_lookups=%u fastpath_stall=%u prefetch=%d pool_reused=%u pool_fresh=%u pool_pages=%u\n",
		       same ? "PASS" : "MISMATCH", bytes, chunk, bytes * 1e3 / (double)(t1 - t0), bytes * 1e3 / (double)(t2 - t1), pages[0], hk, after[0]-counters[0], after[1]-counters[1], after[2]-counters[2], (after[3]-counters[3]) & 0xffffU, after[4]-counters[4], pf, pr, pf_, pp);
	if (ok) /* the same counters, per direction: [lines, stall, active, lookups, fastpath_stall] */
		printf("GOBLINDMA_LIVE_DDR h2c=%u,%u,%u,%u,%u c2h=%u,%u,%u,%u,%u\n",
		       mid[0]-counters[0], mid[1]-counters[1], mid[2]-counters[2], (mid[3]-counters[3]) & 0xffffU, mid[4]-counters[4],
		       after[0]-mid[0], after[1]-mid[1], after[2]-mid[2], (after[3]-mid[3]) & 0xffffU, after[4]-mid[4]);
	free(pages);
	return same ? 0 : 1;
}

/*
 * --duplex: both directions at once (docs/GOBLINDMA_V2_DESIGN_REV2.md,
 * section 10 step A). H2C writes host buffer A to card region A while C2H
 * reads card region B (filled beforehand, untimed) into host buffer B. The
 * placement sets the card distance between the regions: "same" puts them
 * equal mod 64 KiB (same DDR bank, other row), "other" 32 KiB apart mod
 * 64 KiB (another bank). Both regions are checked afterwards.
 * POLICY (2.5 extension images only) sets the DDR line-port arbitration
 * before start: "v15", "BATCH,IDLE", or "H2C,C2H,ROLE,IDLE" (batching, for
 * example "4,8"). Without it the library default runs (batching 4/8). The 2.5
 * arbitration counters are printed as deltas over the timed interval.
 */
struct duplex_side {
	int ch;
	uint64_t host, card;
	uint32_t submitted, done;
	uint16_t cookie;
	uint64_t t_end;
};

static int duplex_step(struct goblindma *v, struct duplex_side *d, uint32_t bytes, uint32_t chunk,
		       struct goblindma_completion *bad, int *progress)
{
	int queued = 0;
	while (d->submitted < bytes) {
		uint32_t n = bytes - d->submitted < chunk ? bytes - d->submitted : chunk;
		int r = goblindma_submit(v, d->ch, d->host + d->submitted, d->card + d->submitted, n, 0, d->cookie, 0);
		if (r == -EAGAIN)
			break;
		if (r < 0)
			return r;
		d->submitted += n;
		d->cookie++;
		queued = 1;
	}
	if (queued)
		goblindma_kick(v, d->ch);
	struct goblindma_completion c[16];
	int got = goblindma_poll(v, d->ch, c, 16);
	if (got < 0)
		return got;
	for (int i = 0; i < got; ++i) {
		if (c[i].status) {
			*bad = c[i];
			return -EPIPE;
		}
		d->done += c[i].bytes;
	}
	if (got)
		*progress = 1;
	if (d->done >= bytes && !d->t_end)
		d->t_end = now_ns();
	return 0;
}

static int duplex(const char *bdf, uint32_t bytes, uint32_t chunk, int same_bank, const char *policy)
{
	unsigned pol_en = 0, pol_batch = 4, pol_idle = 8, pol_c2h = 4, pol_role = 4;
    int three_weights = 0;
	if (policy && strcmp(policy, "v15")) {
		char tail;
		three_weights = sscanf(policy, "%u,%u,%u,%u%c", &pol_batch, &pol_c2h, &pol_role, &pol_idle, &tail) == 4;
        if ((!three_weights && sscanf(policy, "%u,%u%c", &pol_batch, &pol_idle, &tail) != 2) || !pol_batch || pol_batch > 128 ||
		    pol_idle > 255 || (three_weights && (!pol_c2h || pol_c2h > 128 || !pol_role || pol_role > 128))) {
			fprintf(stderr, "POLICY must be v15, BATCH,IDLE or H2C,C2H,ROLE,IDLE (weights 1..128, idle 0..255)\n");
			return 2;
		}
		pol_en = 1;
	}
	struct goblindma *v;
	struct model *wmodel = NULL;
	struct goblindma_completion bad = {0};
	if (!bytes || bytes % 65536U || bytes > (16U << 20)) {
		fprintf(stderr, "BYTES must be a multiple of 64 KiB up to 16 MiB\n");
		return 2;
	}
	if (!chunk || chunk % 4096U || chunk > bytes) {
		fprintf(stderr, "CHUNK must be a multiple of 4096, at most BYTES\n");
		return 2;
	}
	int r;
	if (bdf) {
		r = goblindma_open_vfio(&v, bdf);
		if (r < 0) {
			fprintf(stderr, "open %s: %s\n", bdf, strerror(-r));
			return 2;
		}
	} else {
		v = open_model(&wmodel); /* host-only check of this mode */
	}
	void (*wait)(void *) = bdf ? live_wait : model_wait;
	if ((r = goblindma_attach(v)) < 0) {
		fprintf(stderr, "attach: %s\n", goblindma_error(v));
		(void)goblindma_close(v);
		return r == -EIO ? 3 : 1;
	}
	/* Region A, then region B at A + bytes (+ 32 KiB for another bank). */
	uint32_t gap = same_bank ? 0U : 32768U;
	unsigned n = (2U * bytes + gap) / 4096U;
	uint32_t *pages = calloc(n, sizeof(*pages));
	int contiguous = 0;
	struct goblindma_buf src_a, dst_b, seed_b, back_a;
	unsigned dir = GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE;
	if (!pages || goblindma_card_alloc(v, pages, n, &contiguous) < 0 || !contiguous ||
	    goblindma_buf_alloc(v, bytes, dir, &src_a) < 0 || goblindma_buf_alloc(v, bytes, dir, &dst_b) < 0 ||
	    goblindma_buf_alloc(v, bytes, dir, &seed_b) < 0 || goblindma_buf_alloc(v, bytes, dir, &back_a) < 0 ||
	    goblindma_channel_setup(v, GOBLINDMA_H2C, 6, 6, -1) < 0 || goblindma_channel_setup(v, GOBLINDMA_C2H, 6, 6, -1) < 0) {
		fprintf(stderr, "setup failed%s: %s\n", contiguous ? "" : " (card pages not contiguous)",
			goblindma_error(v));
		(void)goblindma_close(v);
		return 1;
	}
	int have_ext = goblindma_arb_counters(v, (uint32_t[GOBLINDMA_ARB_COUNTERS]){0}) == 0;
	if (policy && goblindma_set_line_policy(v, pol_en, pol_batch, pol_idle) < 0) {
		fprintf(stderr, "line policy: %s\n", goblindma_error(v));
		(void)goblindma_close(v);
		return 1;
	}
    if (three_weights && goblindma_set_line_weights(v, pol_batch, pol_c2h, pol_role) < 0) {
        fprintf(stderr, "line weights: %s\n", goblindma_error(v));
        (void)goblindma_close(v); return 1;
    }
	if (opt_no_prefetch && goblindma_set_prefetch(v, 0) < 0) {
		fprintf(stderr, "prefetch off: %s\n", goblindma_error(v));
		(void)goblindma_close(v);
		return 1;
	}
	uint32_t seed = (uint32_t)now_ns();
	fill(src_a.va, bytes, seed);
	fill(seed_b.va, bytes, seed ^ 0x5a5a5a5aU);
	uint64_t card_a = (uint64_t)pages[0] * 4096U, card_b = card_a + bytes + gap;
	int ok = goblindma_start(v) == 0;
	uint32_t weights[3] = {0, 0, 0};
	uint32_t rp[3] = {0, 0, 0};   /* policy in force, read back after start */
	if (ok && have_ext) {
		for (unsigned i = 0; i < 3; i++) rp[i] = goblindma_reg(v, GOBLINDMA_REG_EXT_POLICY + 4 * i);
		weights[0] = weights[1] = rp[1];
		if (goblindma_reg(v, GOBLINDMA_REG_EXT_CAPS) & GOBLINDMA_EXT_CAP_ROLE) {
			weights[1] = goblindma_reg(v, GOBLINDMA_REG_C2H_BATCH);
			weights[2] = goblindma_reg(v, GOBLINDMA_REG_ROLE_BATCH);
		}
	}
	int pf = ok ? prefetch_state(v) : -1;
	/* Fill region B (untimed). */
	ok = ok && run_channel(v, GOBLINDMA_H2C, seed_b.iova, card_b, bytes, chunk, wait, NULL, &bad) == 0;
	uint32_t c0[5], c1[5];
	uint32_t a0[GOBLINDMA_ARB_COUNTERS] = {0}, a1[GOBLINDMA_ARB_COUNTERS] = {0};
	for (unsigned i = 0; i < 5; i++) c0[i] = goblindma_reg(v, GOBLINDMA_REG_DDR_LINES + 4 * i);
	if (have_ext) (void)goblindma_arb_counters(v, a0);
	struct duplex_side h = {GOBLINDMA_H2C, src_a.iova, card_a, 0, 0, 1, 0};
	struct duplex_side c = {GOBLINDMA_C2H, dst_b.iova, card_b, 0, 0, 1, 0};
	uint64_t t0 = now_ns();
	unsigned spins = 0;
	while (ok && (h.done < bytes || c.done < bytes)) {
		int progress = 0;
		if (h.done < bytes && duplex_step(v, &h, bytes, chunk, &bad, &progress) < 0)
			ok = 0;
		if (ok && c.done < bytes && duplex_step(v, &c, bytes, chunk, &bad, &progress) < 0)
			ok = 0;
		if (!ok)
			break;
		if (!progress) {
			if (++spins > 2000000U) {
				fprintf(stderr, "duplex: no progress\n");
				ok = 0;
				break;
			}
			wait(NULL);
		} else {
			spins = 0;
		}
	}
	for (unsigned i = 0; i < 5; i++) c1[i] = goblindma_reg(v, GOBLINDMA_REG_DDR_LINES + 4 * i);
	if (have_ext) (void)goblindma_arb_counters(v, a1);
	/* Read region A back (untimed) and check both regions. */
	ok = ok && run_channel(v, GOBLINDMA_C2H, back_a.iova, card_a, bytes, chunk, wait, NULL, &bad) == 0;
	if (!ok) {
		fprintf(stderr, "transfer failed: %s (status %u %s, cookie %u)\n", goblindma_error(v), bad.status,
			goblindma_status_name(bad.status), bad.cookie);
		goblindma_debug_dump(v, stderr);
	}
	int same_b = ok && !memcmp(seed_b.va, dst_b.va, bytes);
	int same_a = ok && !memcmp(src_a.va, back_a.va, bytes);
	long hk = huge_kib();
	if (goblindma_stop(v) < 0 || goblindma_close(v) < 0) {
		goblindma_debug_dump(v, stderr);
		quarantine(goblindma_error(v));
	}
	if (ok) {
		uint64_t th = h.t_end - t0, tc = c.t_end - t0, tall = th > tc ? th : tc;
		uint32_t lookups = (c1[3] - c0[3]) & 0xffffU;
		printf("GOBLINDMA_DUPLEX_%s bytes=%u chunk=%u placement=%s h2c=%.1f MB/s c2h=%.1f MB/s total=%.1f MB/s "
		       "h2c_us=%.1f c2h_us=%.1f card_a=0x%llx card_b=0x%llx host_huge_kib=%ld ddr_lines=%u ddr_stall=%u "
		       "ddr_active=%u lease_lookups=%u fastpath_stall=%u stall_per_page=%.1f fastpath_per_page=%.1f\n",
		       same_a && same_b ? "PASS" : "MISMATCH", bytes, chunk, same_bank ? "same" : "other",
		       bytes * 1e3 / (double)th, bytes * 1e3 / (double)tc, 2.0 * bytes * 1e3 / (double)tall,
		       th / 1e3, tc / 1e3, (unsigned long long)card_a, (unsigned long long)card_b, hk,
		       c1[0] - c0[0], c1[1] - c0[1], c1[2] - c0[2], lookups, c1[4] - c0[4],
		       lookups ? (double)(c1[1] - c0[1]) / lookups : 0.0, lookups ? (double)(c1[4] - c0[4]) / lookups : 0.0);
		if (have_ext) {
			uint32_t d[GOBLINDMA_ARB_COUNTERS], lines = c1[0] - c0[0];
			for (unsigned i = 0; i < GOBLINDMA_ARB_COUNTERS; i++) d[i] = a1[i] - a0[i];
			printf("GOBLINDMA_ARB policy=%s batch=%u idle=%u switches=%u wr_lines=%u both_offer=%u both_active=%u "
			       "gap_h2c=%u gap_c2h=%u hold=%u limit_switches=%u lines_per_switch=%.1f prefetch=%d weights=%u/%u/%u\n",
			       rp[0] & 1U ? "batch" : "v15", rp[1], rp[2],
			       d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7], d[0] ? (double)lines / d[0] : 0.0, pf, weights[0], weights[1], weights[2]);
		}
	}
	free(pages);
	if (wmodel)
		model_free(wmodel);
	return ok && same_a && same_b ? 0 : 1;
}

/*
 * --reset-trial: hardware test of the v1.5 acknowledged resets under load.
 * Each round fills both rings with 4 KiB descriptors (H2C host -> card, C2H
 * card -> a scratch buffer), lets them run for a varying time, then resets:
 * channel 0, channel 1 or the engine in turn. Every cookie must come back
 * exactly once, as a completion or as aborted. Afterwards a full verified
 * round trip proves the data path, and STATUS must show no quarantine.
 */
static int reset_trial_run(struct goblindma *v, unsigned rounds, void (*wait)(void *), void *wait_ctx)
{
	const uint32_t bytes = 1U << 20, chunk = 4096U;
	int r;
	if ((r = goblindma_attach(v)) < 0) {
		fprintf(stderr, "attach: %s\n", goblindma_error(v)); (void)goblindma_close(v); return r == -EIO ? 3 : 1;
	}
	unsigned n = bytes / 4096U;
	uint32_t *pages = calloc(n, sizeof(*pages));
	int contiguous = 0;
	struct goblindma_buf src, dst, scratch;
	if (!pages || goblindma_card_alloc(v, pages, n, &contiguous) < 0 || !contiguous ||
	    goblindma_buf_alloc(v, bytes, GOBLINDMA_DEV_READ, &src) < 0 ||
	    goblindma_buf_alloc(v, bytes, GOBLINDMA_DEV_WRITE, &dst) < 0 ||
	    goblindma_buf_alloc(v, bytes, GOBLINDMA_DEV_WRITE, &scratch) < 0 ||
	    goblindma_channel_setup(v, GOBLINDMA_H2C, 6, 6, -1) < 0 || goblindma_channel_setup(v, GOBLINDMA_C2H, 6, 6, -1) < 0) {
		fprintf(stderr, "setup failed: %s\n", goblindma_error(v)); (void)goblindma_close(v); return 1;
	}
	uint64_t card = (uint64_t)pages[0] * 4096U;
	fill(src.va, bytes, (uint32_t)now_ns());
	static uint8_t seen[2][65536];
	unsigned submitted_total = 0, completed_total = 0, aborted_total = 0, resets[3] = {0, 0, 0};
	int ok = goblindma_start(v) == 0;
	uint16_t cookie = 1;
	for (unsigned k = 0; ok && k < rounds; ++k) {
		uint16_t first = cookie;
		unsigned sub = 0;
		memset(seen, 0, sizeof(seen));
		for (int ch = 0; ch < GOBLINDMA_CHANNELS && ok; ++ch) {
			uint64_t host = ch == GOBLINDMA_H2C ? src.iova : scratch.iova;
			for (uint32_t off = 0; off < bytes; off += chunk) {
				if (cookie == 0) cookie = 1;
				int s = goblindma_submit(v, ch, host + off, card + off, chunk, 0, cookie, 0);
				if (s == -EAGAIN) break;
				if (s < 0) { ok = 0; fprintf(stderr, "round %u submit: %s\n", k, goblindma_error(v)); break; }
				seen[ch][cookie] = 1; cookie++; sub++;
			}
			goblindma_kick(v, ch);
		}
		/* let it run for 0..~200 us, polling, so resets land in different states */
		uint64_t until = now_ns() + (uint64_t)(k % 41) * 5000U;
		struct goblindma_completion c[64];
		unsigned done = 0;
		do {
			for (int ch = 0; ch < GOBLINDMA_CHANNELS && ok; ++ch) {
				int got = goblindma_poll(v, ch, c, 64);
				if (got < 0) { ok = 0; fprintf(stderr, "round %u poll: %s\n", k, goblindma_error(v)); break; }
				for (int i = 0; i < got; ++i) {
					if (c[i].status || seen[ch][c[i].cookie] != 1) {
						ok = 0; fprintf(stderr, "round %u ch%d: status %u cookie %u\n", k, ch, c[i].status, c[i].cookie);
					}
					seen[ch][c[i].cookie] = 2; done++;
				}
			}
			if (wait != live_wait) wait(wait_ctx);   /* the model advances only when waited on */
		} while (ok && now_ns() < until);
		int which = (int)(k % 3);   /* 0: channel 0, 1: channel 1, 2: engine */
		if (ok) {
			r = which == 2 ? goblindma_engine_reset(v) : goblindma_channel_reset(v, which);
			if (r < 0) { ok = 0; fprintf(stderr, "round %u reset %d: %s (%d)\n", k, which, goblindma_error(v), r); }
			else resets[which]++;
		}
		/* the channel that was not reset keeps running: drain it */
		for (int ch = 0; ok && ch < GOBLINDMA_CHANNELS; ++ch) {
			unsigned spins = 0;
			for (;;) {
				unsigned outstanding = 0;
				for (unsigned q = 1; q < 65536; ++q) if (seen[ch][q] == 1) outstanding++;
				uint16_t ab[64];
				int a = goblindma_take_aborted(v, ch, ab, 64);
				for (int i = 0; i < a; ++i) {
					if (seen[ch][ab[i]] != 1) { ok = 0; fprintf(stderr, "round %u ch%d: aborted cookie %u twice or unknown\n", k, ch, ab[i]); }
					seen[ch][ab[i]] = 3; aborted_total++;
				}
				if (a > 0) continue;
				if (!outstanding) break;
				int got = goblindma_poll(v, ch, c, 64);
				if (got < 0) { ok = 0; fprintf(stderr, "round %u drain poll: %s\n", k, goblindma_error(v)); break; }
				for (int i = 0; i < got; ++i) {
					if (c[i].status || seen[ch][c[i].cookie] != 1) { ok = 0; fprintf(stderr, "round %u ch%d drain: status %u cookie %u\n", k, ch, c[i].status, c[i].cookie); }
					seen[ch][c[i].cookie] = 2; done++;
				}
				if (!got && ++spins > 2000000U) { ok = 0; fprintf(stderr, "round %u ch%d: %u cookies never accounted\n", k, ch, outstanding); goblindma_debug_dump(v, stderr); break; }
				if (!got) wait(wait_ctx);
			}
		}
		completed_total += done; submitted_total += sub;
		(void)first;
	}
	struct goblindma_completion bad = {0};
	uint32_t st = goblindma_reg(v, GOBLINDMA_REG_STATUS);
	uint32_t f0 = goblindma_channel_fault(v, 0), f1 = goblindma_channel_fault(v, 1);
	uint32_t gens = goblindma_reg(v, GOBLINDMA_REG_RESET_STATUS);
	/* the data path afterwards: a verified round trip */
	memset(dst.va, 0, bytes);
	if (ok) ok = run_channel(v, GOBLINDMA_H2C, src.iova, card, bytes, chunk, wait, wait_ctx, &bad) == 0 &&
		     run_channel(v, GOBLINDMA_C2H, dst.iova, card, bytes, chunk, wait, wait_ctx, &bad) == 0;
	int same = ok && !memcmp(src.va, dst.va, bytes);
	if (!ok) { fprintf(stderr, "reset trial failed: %s\n", goblindma_error(v)); goblindma_debug_dump(v, stderr); }
	if (goblindma_stop(v) < 0 || goblindma_close(v) < 0) {
		goblindma_debug_dump(v, stderr);
		quarantine(goblindma_error(v));
	}
	printf("GOBLINDMA_RESET_TRIAL_%s rounds=%u submitted=%u completed=%u aborted=%u resets_ch0=%u resets_ch1=%u resets_engine=%u reset_status=0x%08x status=0x%08x quarantined=%u fault0=0x%x fault1=0x%x verify=%s\n",
	       same && !GOBLINDMA_STATUS_QUARANTINED(st) && !f0 && !f1 ? "PASS" : "FAIL", rounds, submitted_total, completed_total,
	       aborted_total, resets[0], resets[1], resets[2], gens, st, GOBLINDMA_STATUS_QUARANTINED(st), f0, f1, same ? "ok" : "bad");
	free(pages);
	return same && !GOBLINDMA_STATUS_QUARANTINED(st) && !f0 && !f1 ? 0 : 1;
}

static int reset_trial(const char *bdf, unsigned rounds)
{
	struct goblindma *v;
	int r = goblindma_open_vfio(&v, bdf);
	if (r < 0) { fprintf(stderr, "open %s: %s\n", bdf, strerror(-r)); return 2; }
	return reset_trial_run(v, rounds, live_wait, NULL);
}

/*
 * --seq-live: the Phase C sequencer input on the card through the BAR2 test
 * producer (docs/GOBLINDMA_PHASE_C_DESIGN.md, C3). H2C (channel 0) takes a
 * grant in slot 0, C2H (channel 1) one in slot 3 with its own context and
 * epoch, so a grant read from the wrong channel or slot is refused. Each
 * channel moves ROUNDS descriptors of 4 KiB over a 16 KiB card window; the
 * C2H data is compared with what H2C wrote. Then every refusal reason on
 * both channels, a host descriptor beside the sequencer, and finally an error
 * in a sequencer descriptor (a card page the DMA does not own, inside a wide
 * grant) which must stop channel 0 without a CQ entry until a reset.
 */
/* The sink's records and refused counters are 16 bits wide and count from
 * the FPGA load, so a long session wraps them. */
#define SEQ16(now, before) (((now) - (before)) & 0xffffU)
static int seq_wait(struct goblindma *v, int ch, const struct goblindma_seq_status *before, struct goblindma_seq_status *st)
{
	uint64_t t0 = now_ns();
	do {
		if (goblindma_seq_status(v, ch, st) < 0)
			return -EIO;
		if (st->records != before->records || st->refused != before->refused)
			return 0;
		live_wait(NULL);
	} while (now_ns() - t0 < 1000000000ULL);
	return -ETIMEDOUT;
}

static int seq_live(const char *bdf, unsigned rounds)
{
	struct goblindma *v;
	unsigned bad = 0, refusals = 0;
	uint64_t t0 = 0, t1 = 0;
	struct model *sm = NULL;
#define SEQ_CHECK(c, ...) do { if (!(c)) { bad++; fprintf(stderr, "SEQ_LIVE FAIL: " __VA_ARGS__); fputc('\n', stderr); goto out; } } while (0)
	int r = 0;
	if (bdf) {
		r = goblindma_open_vfio(&v, bdf);
		if (r < 0) {
			fprintf(stderr, "open %s: %s\n", bdf, strerror(-r));
			return 2;
		}
	} else {
		v = open_model(&sm); /* host-only check of this mode (--seq-model) */
	}
	if ((r = goblindma_attach(v)) < 0) {
		fprintf(stderr, "attach: %s\n", goblindma_error(v));
		(void)goblindma_close(v);
		return r == -EIO ? 3 : 1;
	}
	if (!(goblindma_reg(v, GOBLINDMA_REG_EXT_CAPS) & GOBLINDMA_EXT_CAP_SEQ)) {
		fprintf(stderr, "image has no sequencer input (EXT_CAPS 0x%x)\n", goblindma_reg(v, GOBLINDMA_REG_EXT_CAPS));
		(void)goblindma_close(v);
		return 2;
	}
	uint32_t pages[4];
	int contiguous = 0;
	struct goblindma_buf src, dst;
	struct goblindma_seq_status st, b0;
	struct goblindma_completion one;
	unsigned taken[2] = {0, 0};
	if (goblindma_card_alloc(v, pages, 4, &contiguous) < 0 || !contiguous ||
	    goblindma_buf_alloc(v, 16384, GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE, &src) < 0 ||
	    goblindma_buf_alloc(v, 16384, GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE, &dst) < 0 ||
	    goblindma_channel_setup(v, GOBLINDMA_H2C, 6, 6, -1) < 0 || goblindma_channel_setup(v, GOBLINDMA_C2H, 6, 6, -1) < 0) {
		fprintf(stderr, "setup failed%s: %s\n", contiguous ? "" : " (card pages not contiguous)", goblindma_error(v));
		(void)goblindma_close(v);
		return 1;
	}
	uint64_t card = (uint64_t)pages[0] * 4096U;
	const uint32_t ep0 = 0x51000001U, ep1 = 0x52000003U;
	struct goblindma_grant g0 = {0x21, ep0, src.iova, src.iova + 16384, card, card + 16384};
	struct goblindma_grant g1 = {0x93, ep1, dst.iova, dst.iova + 16384, card, card + 16384};
	struct goblindma_grant wide = {0x21, ep0, src.iova, src.iova + 16384, 0, 1ULL << 32};
	SEQ_CHECK(!goblindma_seq_grant(v, 0, 0, &g0) && !goblindma_seq_grant(v, 0, 2, &wide) && !goblindma_seq_grant(v, 1, 3, &g1) &&
		  !goblindma_set_seq(v, 3, 1) && !goblindma_start(v), "grants and start: %s", goblindma_error(v));
	fill(src.va, 16384, (uint32_t)now_ns());
	memset(dst.va, 0, 16384);
	t0 = now_ns();
	for (unsigned i = 0; i < rounds; i++) {
		for (int ch = 0; ch < 2; ch++) {
			uint32_t off = (i % 4U) * 4096U;
			struct goblindma_tp_desc d = {ch ? dst.iova + off : src.iova + off, (uint32_t)(card + off), 4096, 0,
						      (uint16_t)i, ch ? 3U : 0U, (uint8_t)(ch + 1), ch ? 0x93 : 0x21,
						      ch ? ep1 : ep0, 0x10000U * (unsigned)ch + i / 4U, i};
			SEQ_CHECK(!goblindma_seq_status(v, ch, &b0) && !goblindma_tp_offer(v, ch, &d) && !seq_wait(v, ch, &b0, &st),
				  "ch%d round %u: offer or record (%s)", ch, i, goblindma_error(v));
			SEQ_CHECK(SEQ16(st.records, b0.records) == 1U && SEQ16(st.refused, b0.refused) == 0U && st.last_status == 0 && st.last_bytes == 4096 &&
				  st.last_sequence == i && st.last_job == d.job && st.last_context == d.context && st.last_source == d.source &&
				  st.last_epoch == d.epoch,
				  "ch%d round %u: record status %u reason %u bytes %u seq %u job 0x%x ctx 0x%x src %u epoch 0x%x refused %u",
				  ch, i, st.last_status, st.last_reason, st.last_bytes, st.last_sequence, st.last_job, st.last_context,
				  st.last_source, st.last_epoch, SEQ16(st.refused, b0.refused));
			taken[ch]++;
		}
		/* C2H read back the window H2C wrote in this round */
		SEQ_CHECK(!memcmp((uint8_t *)dst.va + (i % 4U) * 4096U, (uint8_t *)src.va + (i % 4U) * 4096U, 4096),
			  "round %u: C2H data differs from what H2C wrote", i);
	}
	t1 = now_ns();
	/* refusals: 1 grant, 2 context/epoch, 3 format, 4 host range, 5 card range,
	 * on both channels; slot 3 is empty on channel 0 and slot 0 on channel 1 */
	for (int ch = 0; ch < 2; ch++) {
		for (unsigned why = 1; why <= 5; why++) {
			struct goblindma_tp_desc e = {ch ? dst.iova : src.iova, (uint32_t)card, 4096, 0, 900, ch ? 3U : 0U,
						      (uint8_t)(ch + 1), ch ? 0x93 : 0x21, ch ? ep1 : ep0, 0xdead, 1000 + why};
			if (why == 1) e.grant = ch ? 0U : 3U;
			if (why == 2) e.epoch ^= 1U;
			if (why == 3) e.len = 100;
			if (why == 4) e.host = (ch ? dst.iova : src.iova) + 16384;
			if (why == 5) e.card = (uint32_t)(card + 16384);
			SEQ_CHECK(!goblindma_seq_status(v, ch, &b0) && !goblindma_tp_offer(v, ch, &e) && !seq_wait(v, ch, &b0, &st),
				  "ch%d refusal %u: offer or record (%s)", ch, why, goblindma_error(v));
			SEQ_CHECK(st.last_status == GOBLINDMA_SEQ_REFUSED && st.last_reason == why && SEQ16(st.refused, b0.refused) == 1U && !st.last_bytes,
				  "ch%d refusal %u: status %u reason %u refused +%u bytes %u", ch, why, st.last_status, st.last_reason,
				  SEQ16(st.refused, b0.refused), st.last_bytes);
			refusals++;
		}
		/* context mismatch alone (reason 2 as well) */
		struct goblindma_tp_desc c = {ch ? dst.iova : src.iova, (uint32_t)card, 4096, 0, 901, ch ? 3U : 0U,
					      (uint8_t)(ch + 1), ch ? 0x21 : 0x93, ch ? ep1 : ep0, 0xdead, 1010};
		SEQ_CHECK(!goblindma_seq_status(v, ch, &b0) && !goblindma_tp_offer(v, ch, &c) && !seq_wait(v, ch, &b0, &st) &&
			  st.last_status == GOBLINDMA_SEQ_REFUSED && st.last_reason == 2, "ch%d context refusal: status %u reason %u",
			  ch, st.last_status, st.last_reason);
		refusals++;
	}
	/* a host descriptor beside the sequencer */
	SEQ_CHECK(!goblindma_submit(v, GOBLINDMA_H2C, src.iova, card, 4096, 0, 77, 1) && goblindma_wait(v, GOBLINDMA_H2C, &one, 1, 1000) == 1 &&
		  !one.status && one.cookie == 77, "host descriptor beside the sequencer: %s", goblindma_error(v));
	/* an error in a sequencer descriptor: inside the wide grant, a page the DMA does not own */
	uint32_t tail = goblindma_reg(v, GOBLINDMA_REG_CH(0, GOBLINDMA_CH_CQ_TAIL));
	/* above every page granted to the DMA since the load (the pool keeps
	 * earlier sessions' pages owned) */
	uint32_t unowned = (uint32_t)goblindma_page_pool_top(v) + 64U;
	struct goblindma_tp_desc x = {src.iova, unowned * 4096U, 4096, 0, 902, 2, 1, 0x21, ep0, 0xe, 2000};
	SEQ_CHECK(!goblindma_seq_status(v, 0, &b0) && !goblindma_tp_offer(v, 0, &x) && !seq_wait(v, 0, &b0, &st),
		  "error offer: %s", goblindma_error(v));
	SEQ_CHECK(st.last_status == GOBLINDMA_E_DDR && st.stop_source == 1 && (goblindma_reg(v, GOBLINDMA_REG_CH(0, GOBLINDMA_CH_ERROR)) & 7U) == GOBLINDMA_E_DDR,
		  "sequencer error: status %u stop_source %u ERROR 0x%x", st.last_status, st.stop_source,
		  goblindma_reg(v, GOBLINDMA_REG_CH(0, GOBLINDMA_CH_ERROR)));
	SEQ_CHECK(goblindma_reg(v, GOBLINDMA_REG_CH(0, GOBLINDMA_CH_CQ_TAIL)) == tail, "sequencer error moved CQ_TAIL");
	/* a stopped channel does not take an offer; the reset below cancels it */
	uint32_t go0 = goblindma_reg(v, GOBLINDMA_REG_TP_GO);
	int ro = goblindma_tp_offer(v, 0, &x);
	SEQ_CHECK(ro == -ETIMEDOUT && ((goblindma_reg(v, GOBLINDMA_REG_TP_GO) ^ go0) & 0xffff00U) == 0,
		  "stopped channel: offer returned %d, TP_GO 0x%x -> 0x%x", ro, go0, goblindma_reg(v, GOBLINDMA_REG_TP_GO));
	struct goblindma_tp_desc ok0 = {src.iova, (uint32_t)card, 4096, 0, 903, 0, 1, 0x21, ep0, 0xf, 2001};
	SEQ_CHECK(!goblindma_channel_reset(v, 0) && ((goblindma_reg(v, GOBLINDMA_REG_TP_GO) >> 16) - (go0 >> 16)) % 256U == 1U &&
		  ((goblindma_reg(v, GOBLINDMA_REG_TP_GO) >> 8) & 0xffU) == ((go0 >> 8) & 0xffU),
		  "reset did not cancel the pending offer: TP_GO 0x%x -> 0x%x", go0, goblindma_reg(v, GOBLINDMA_REG_TP_GO));
	SEQ_CHECK(!goblindma_seq_status(v, 0, &b0) && !goblindma_tp_offer(v, 0, &ok0) &&
		  !seq_wait(v, 0, &b0, &st) && st.last_status == 0, "sequencer after reset: status %u (%s)", st.last_status, goblindma_error(v));
out:
	if (goblindma_stop(v) < 0 || goblindma_close(v) < 0) {
		goblindma_debug_dump(v, stderr);
		quarantine(goblindma_error(v));
	}
	if (sm) {
		if (model_errors(sm)) {
			fprintf(stderr, "SEQ_LIVE FAIL: %u model violations\n", model_errors(sm));
			bad++;
		}
		model_free(sm);
	}
	if (!bad)
		printf("GOBLINDMA_SEQ_LIVE_PASS rounds=%u h2c=%u c2h=%u refusals=%u offer_rate=%.0f/s card_page=0x%x\n", rounds,
		       taken[0], taken[1], refusals, 2.0 * rounds * 1e9 / (double)(t1 - t0 ? t1 - t0 : 1), pages[0]);
	return bad ? 1 : 0;
#undef SEQ_CHECK
}

/*
 * --faults: the lean-validation fault tests the tool can do without config
 * space or bus actions (docs/GOBLINDMA_PLAN.md, order of work step 5). Each
 * fault is injected through the library's fault-test hooks, its outcome is
 * checked against docs/GOBLINDMA_SPEC.md section 8 and docs/GOBLINDMA_CTRL.md,
 * the channel is reset, and a byte-checked round trip proves recovery.
 *  - unmapped host buffer (a freed buffer's IOVA): H2C gets an UR completion
 *    (status 2) and keeps its tags; C2H's posted writes are dropped by the
 *    IOMMU and the descriptor completes (host kernel logs a DMAR fault);
 *  - a card page the DMA does not own, both directions: status 4;
 *  - corrupted ring configuration: SQ size 0 at enable (FAULT 1), SQ_TAIL and
 *    CQ_HEAD doorbells outside the ring (FAULT 2, 3), no CQ entry; SQ base on
 *    an unmapped IOVA (the fetch gets UR: status 2, cookie 0);
 *  - MSI: an error entry interrupts without the descriptor's flag; with the
 *    channel's MSI disabled a flagged completion does not; a reset restores it.
 * Lengths are 256 bytes where a fault might cost tags (one read request).
 */
static int fault_wait(struct goblindma *v, int ch, struct goblindma_completion *c, unsigned ms, struct model *sm)
{
	uint64_t t0 = now_ns();
	do {
		int n = goblindma_poll(v, ch, c, 1);
		if (n)
			return n;
		if (sm) model_ops()->pause_us(sm, 10); else live_wait(NULL);
	} while (now_ns() - t0 < (uint64_t)ms * 1000000ULL);
	return 0;
}

static uint64_t evcount(int fd)
{
	uint64_t n = 0;
	if (fd < 0 || read(fd, &n, sizeof(n)) != (ssize_t)sizeof(n))
		return 0;
	return n;
}

/* The host's interrupt counts for this device (/proc/interrupts), to tell
 * an MSI the card never sent from one the eventfd missed. */
static void irq_lines(const char *bdf, const char *when)
{
	char line[1024];
	FILE *f = fopen("/proc/interrupts", "r");
	if (!f) return;
	while (fgets(line, sizeof(line), f))
		if (strstr(line, bdf) || strstr(line, bdf + 5)) {
			unsigned long long total = 0, n;
			char *p = strchr(line, ':'), *e;
			for (p = p ? p + 1 : line; (n = strtoull(p, &e, 10)), e != p; p = e) total += n;
			char *name = strrchr(line, ' ');
			printf("GOBLINDMA_IRQ %s %s total=%llu %s", when, strtok(line, ":"), total, name ? name + 1 : "\n");
		}
	fclose(f);
}

static int faults(const char *bdf)
{
	struct goblindma *v;
	struct model *sm = NULL;
	unsigned bad = 0, passed = 0;
	int efd[2] = {-1, -1}, msi = 0;
#define FCHECK(c, ...) do { if (!(c)) { bad++; fprintf(stderr, "FAULTS FAIL: " __VA_ARGS__); fputc('\n', stderr); goto out; } } while (0)
	/* interrupt checks are recorded and the test goes on, so a missing MSI
	 * does not hide the DMA outcomes */
	unsigned irq_bad = 0;
#define ICHECK(c, ...) do { if (!(c)) { irq_bad++; fprintf(stderr, "FAULTS IRQ FAIL: " __VA_ARGS__); fputc('\n', stderr); } } while (0)
	int r;
	if (bdf) {
		if ((r = goblindma_open_vfio(&v, bdf)) < 0) { fprintf(stderr, "open %s: %s\n", bdf, strerror(-r)); return 2; }
	} else {
		v = open_model(&sm);
	}
	if ((r = goblindma_attach(v)) < 0) {
		fprintf(stderr, "attach: %s\n", goblindma_error(v));
		(void)goblindma_close(v);
		return r == -EIO ? 3 : 1;
	}
	uint32_t pages[4];
	int contiguous = 0;
	struct goblindma_buf src, dst, gone;
	struct goblindma_completion c;
	if (goblindma_card_alloc(v, pages, 4, &contiguous) < 0 || !contiguous ||
	    goblindma_buf_alloc(v, 16384, GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE, &src) < 0 ||
	    goblindma_buf_alloc(v, 16384, GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE, &dst) < 0 ||
	    goblindma_buf_alloc(v, 16384, GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE, &gone) < 0 ||
	    goblindma_channel_setup(v, GOBLINDMA_H2C, 6, 6, 0) < 0 || goblindma_channel_setup(v, GOBLINDMA_C2H, 6, 6, 1) < 0) {
		fprintf(stderr, "setup failed%s: %s\n", contiguous ? "" : " (card pages not contiguous)", goblindma_error(v));
		(void)goblindma_close(v);
		return 1;
	}
	const uint64_t hole = gone.iova;     /* mapped once, freed below: an IOVA the IOMMU no longer maps */
	const uint64_t card = (uint64_t)pages[0] * 4096U;
	const uint64_t unowned = ((uint64_t)goblindma_page_pool_top(v) + 64U) * 4096U;
	FCHECK(goblindma_buf_free(v, &gone) == 0, "free: %s", goblindma_error(v));
	efd[0] = eventfd(0, EFD_NONBLOCK);
	efd[1] = eventfd(0, EFD_NONBLOCK);
	r = goblindma_irq_enable(v, efd, 2);
	msi = r == 0;
	if (!msi) fprintf(stderr, "MSI not available (%s): the interrupt checks are skipped\n", strerror(-r));
	FCHECK(goblindma_start(v) == 0, "start: %s", goblindma_error(v));
	if (bdf) irq_lines(bdf, "start");
	uint16_t ck = 100;

	/* a verified H2C + C2H round trip of n bytes through card page 1 */
#define ROUND_TRIP(what) do { \
		fill(src.va, 8192, (uint32_t)now_ns() ^ ck); memset(dst.va, 0, 8192); \
		FCHECK(!goblindma_submit(v, GOBLINDMA_H2C, src.iova, card + 4096, 8192, 0, ++ck, 1) && \
		       fault_wait(v, GOBLINDMA_H2C, &c, 1000, sm) == 1 && !c.status && c.cookie == ck, \
		       "%s: recovery H2C status %u (%s)", what, c.status, goblindma_error(v)); \
		FCHECK(!goblindma_submit(v, GOBLINDMA_C2H, dst.iova, card + 4096, 8192, 0, ++ck, 1) && \
		       fault_wait(v, GOBLINDMA_C2H, &c, 1000, sm) == 1 && !c.status && c.cookie == ck, \
		       "%s: recovery C2H status %u (%s)", what, c.status, goblindma_error(v)); \
		FCHECK(!memcmp(src.va, dst.va, 8192), "%s: recovery data differs", what); \
		passed++; printf("GOBLINDMA_FAULT %s: ok\n", what); fflush(stdout); \
	} while (0)
#define TAGS() GOBLINDMA_STATUS_USABLE_TAGS(goblindma_reg(v, GOBLINDMA_REG_STATUS))
	ROUND_TRIP("baseline");
	(void)evcount(efd[0]); (void)evcount(efd[1]);

	/* 1. unmapped host buffer, H2C: UR, status 2, tags kept, MSI without the flag */
	unsigned tags = TAGS();
	FCHECK(!goblindma_submit_unchecked(v, GOBLINDMA_H2C, hole, card, 256, 0, ++ck, 1) &&
	       fault_wait(v, GOBLINDMA_H2C, &c, 1000, sm) == 1, "unmapped H2C: no completion (%s)", goblindma_error(v));
	FCHECK(c.status == GOBLINDMA_E_COMPLETION && goblindma_channel_stopped(v, GOBLINDMA_H2C),
	       "unmapped H2C: status %u cookie %u", c.status, c.cookie);
	FCHECK(TAGS() == tags, "unmapped H2C: usable tags %u -> %u", tags, TAGS());
	if (!sm) usleep(2000);   /* the MSI follows the CQ entry over the link */
	if (msi) ICHECK(evcount(efd[0]) >= 1, "unmapped H2C: the error entry raised no MSI");
	FCHECK(goblindma_channel_reset(v, GOBLINDMA_H2C) == 0, "reset: %s", goblindma_error(v));
	ROUND_TRIP("unmapped host H2C (status 2, tags kept)");

	/* 2. unmapped host buffer, C2H: posted writes dropped, the descriptor completes */
	FCHECK(!goblindma_submit_unchecked(v, GOBLINDMA_C2H, hole, card, 256, 0, ++ck, 1) &&
	       fault_wait(v, GOBLINDMA_C2H, &c, 1000, sm) == 1 && c.status == 0 && c.cookie == ck,
	       "unmapped C2H: status %u (%s)", c.status, goblindma_error(v));
	ROUND_TRIP("unmapped host C2H (writes dropped, completes)");

	/* 3. a card page the DMA does not own, both directions: status 4 */
	for (int ch = 0; ch < 2; ch++) {
		uint32_t lease0 = goblindma_reg(v, GOBLINDMA_REG_LEASE);
		FCHECK(!goblindma_submit_unchecked(v, ch, ch ? dst.iova : src.iova, unowned, 4096, 0, ++ck, 1) &&
		       fault_wait(v, ch, &c, 1000, sm) == 1 && c.status == GOBLINDMA_E_DDR && goblindma_channel_stopped(v, ch),
		       "unowned card page ch%d: status %u (%s)", ch, c.status, goblindma_error(v));
		if (!sm) FCHECK(GOBLINDMA_LEASE_REFUSALS(goblindma_reg(v, GOBLINDMA_REG_LEASE)) != GOBLINDMA_LEASE_REFUSALS(lease0),
				"unowned card page ch%d: lease refusals did not move", ch);
		FCHECK(goblindma_channel_reset(v, ch) == 0, "reset: %s", goblindma_error(v));
	}
	ROUND_TRIP("card page not owned (status 4, both directions)");

	/* 4. corrupted ring configuration: soft faults, no CQ entry */
	static const struct { uint32_t off, value; unsigned code; const char *what; } bad_cfg[] = {
		{GOBLINDMA_CH_SQ_SIZE, 0, 1, "ring: SQ size 0 at enable (FAULT 1)"},
		{GOBLINDMA_CH_SQ_TAIL, 64, 2, "ring: SQ_TAIL outside the ring (FAULT 2)"},
		{GOBLINDMA_CH_CQ_HEAD, 64, 3, "ring: CQ_HEAD outside the ring (FAULT 3)"},
	};
	for (unsigned i = 0; i < 3; i++) {
		int ch = (int)(i & 1U);
		uint32_t cq0 = goblindma_reg(v, GOBLINDMA_REG_CH(ch, GOBLINDMA_CH_CQ_TAIL));
		FCHECK(!goblindma_fault_write(v, ch, bad_cfg[i].off, bad_cfg[i].value), "%s: write", bad_cfg[i].what);
		uint32_t f = 0;
		for (unsigned t = 0; t < 1000 && !(f & 0xfU); t++) { f = goblindma_channel_fault(v, ch); if (sm) model_ops()->pause_us(sm, 10); else live_wait(NULL); }
		FCHECK(GOBLINDMA_FAULT_CODE(f) == bad_cfg[i].code && !(f & 0x100U), "%s: FAULT 0x%x", bad_cfg[i].what, f);
		FCHECK(goblindma_reg(v, GOBLINDMA_REG_CH(ch, GOBLINDMA_CH_CQ_TAIL)) == cq0 && fault_wait(v, ch, &c, 20, sm) == 0,
		       "%s: a CQ entry was written", bad_cfg[i].what);
		FCHECK(goblindma_channel_reset(v, ch) == 0 && GOBLINDMA_FAULT_CODE(goblindma_channel_fault(v, ch)) == 0,
		       "%s: reset left FAULT 0x%x (%s)", bad_cfg[i].what, goblindma_channel_fault(v, ch), goblindma_error(v));
		ROUND_TRIP(bad_cfg[i].what);
	}
	/* SQ base on an unmapped IOVA: the descriptor fetch gets UR */
	tags = TAGS();
	FCHECK(!goblindma_fault_write(v, GOBLINDMA_C2H, GOBLINDMA_CH_SQ_BASE_LO, (uint32_t)hole) &&
	       !goblindma_fault_write(v, GOBLINDMA_C2H, GOBLINDMA_CH_SQ_BASE_HI, (uint32_t)(hole >> 32)), "SQ base: write");
	FCHECK(!goblindma_submit(v, GOBLINDMA_C2H, dst.iova, card, 4096, 0, ++ck, 1) &&
	       fault_wait(v, GOBLINDMA_C2H, &c, 1000, sm) == 1 && c.status == GOBLINDMA_E_COMPLETION && c.cookie == 0,
	       "SQ base unmapped: status %u cookie %u (%s)", c.status, c.cookie, goblindma_error(v));
	FCHECK(TAGS() == tags, "SQ base unmapped: usable tags %u -> %u", tags, TAGS());
	FCHECK(goblindma_channel_reset(v, GOBLINDMA_C2H) == 0, "reset: %s", goblindma_error(v));
	ROUND_TRIP("ring: SQ base unmapped (fetch UR, status 2 cookie 0)");

	/* 5. MSI disabled on the channel: no interrupt for a flagged completion */
	if (msi) {
		(void)evcount(efd[0]);
		FCHECK(!goblindma_submit(v, GOBLINDMA_H2C, src.iova, card, 4096, GOBLINDMA_DESC_IRQ, ++ck, 1) &&
		       fault_wait(v, GOBLINDMA_H2C, &c, 1000, sm) == 1 && !c.status, "MSI on: transfer");
		if (!sm) usleep(2000);
		ICHECK(evcount(efd[0]) >= 1, "MSI on: no interrupt for a flagged completion");
		FCHECK(!goblindma_fault_write(v, GOBLINDMA_H2C, GOBLINDMA_CH_MSI, 0U), "MSI off: write");
		FCHECK(!goblindma_submit(v, GOBLINDMA_H2C, src.iova, card, 4096, GOBLINDMA_DESC_IRQ, ++ck, 1) &&
		       fault_wait(v, GOBLINDMA_H2C, &c, 1000, sm) == 1 && !c.status, "MSI off: transfer");
		if (!sm) usleep(20000);
		ICHECK(evcount(efd[0]) == 0, "MSI off: an interrupt arrived");
		FCHECK(goblindma_channel_reset(v, GOBLINDMA_H2C) == 0, "reset: %s", goblindma_error(v));
		FCHECK(!goblindma_submit(v, GOBLINDMA_H2C, src.iova, card, 4096, GOBLINDMA_DESC_IRQ, ++ck, 1) &&
		       fault_wait(v, GOBLINDMA_H2C, &c, 1000, sm) == 1 && !c.status, "MSI restored: transfer");
		if (!sm) usleep(2000);
		ICHECK(evcount(efd[0]) >= 1, "MSI restored: no interrupt");
		ROUND_TRIP("MSI disabled on the channel (silent), restored by reset");
	}
out:;
	if (bdf) irq_lines(bdf, "end");
	uint32_t st = goblindma_reg(v, GOBLINDMA_REG_STATUS);
	if (bad) goblindma_debug_dump(v, stderr);
	if (goblindma_stop(v) < 0 || goblindma_close(v) < 0) {
		goblindma_debug_dump(v, stderr);
		quarantine(goblindma_error(v));
	}
	if (efd[0] >= 0) close(efd[0]);
	if (efd[1] >= 0) close(efd[1]);
	if (sm) model_free(sm);
	printf("GOBLINDMA_FAULTS_%s checks=%u msi=%d irq_fail=%u usable_tags=%u quarantined=%u\n", bad || irq_bad ? "FAIL" : "PASS",
	       passed, msi, irq_bad, GOBLINDMA_STATUS_USABLE_TAGS(st), GOBLINDMA_STATUS_QUARANTINED(st));
	return bad || irq_bad ? 1 : 0;
#undef FCHECK
#undef ROUND_TRIP
#undef TAGS
}

/*
 * --soak: lean-validation soak (docs/GOBLINDMA_PLAN.md step 5). Rounds until
 * SECONDS have passed. Each round moves a random list of host descriptors on
 * both rings at once, H2C into one 256 KiB card region while C2H reads the
 * other (then they swap), each descriptor 4 KiB aligned with a random length
 * (256-byte steps up to 64 KiB); while those run, the BAR2 test producer
 * offers one sequencer descriptor per channel (random length up to 16 KiB in
 * a separate card window), H2C then C2H, checked through the test sink and
 * the data. Every C2H byte is compared with a host shadow of what the card
 * should hold. A progress line every 60 s; any failure stops the soak with the
 * round and seed. --soak-model runs the same loop against the software model.
 */
#define SOAK_REGION (256U << 10)
#define SOAK_SEQ    (16U << 10)
struct soak_desc { uint32_t off, len; };
static uint32_t soak_rand(uint64_t *x)
{
	*x ^= *x << 13; *x ^= *x >> 7; *x ^= *x << 17;
	return (uint32_t)(*x >> 16);
}
/* random descriptors over [0, SOAK_REGION): aligned starts, random lengths */
static unsigned soak_plan(uint64_t *rng, struct soak_desc *d, unsigned max)
{
	unsigned n = 0;
	uint32_t pos = (soak_rand(rng) % 8U) * 4096U, limit = SOAK_REGION / 4U + soak_rand(rng) % (SOAK_REGION * 3U / 4U);
	while (n < max && pos < limit) {
		uint32_t room = SOAK_REGION - pos, len = 256U * (1U + soak_rand(rng) % 256U);
		if (len > room) len = room;
		d[n].off = pos; d[n++].len = len;
		pos = (pos + len + 4095U) & ~4095U;
		if (soak_rand(rng) % 4U == 0) pos += 4096U * (soak_rand(rng) % 4U);   /* random gaps */
	}
	return n;
}
struct soak_ring { int ch; uint64_t host, card; const struct soak_desc *d; unsigned n, sub, done; uint16_t cookie; };
static int soak_step(struct goblindma *v, struct soak_ring *r, struct goblindma_completion *bad)
{
	int queued = 0, r2;
	while (r->sub < r->n) {
		r2 = goblindma_submit(v, r->ch, r->host + r->d[r->sub].off, r->card + r->d[r->sub].off, r->d[r->sub].len, 0, r->cookie, 0);
		if (r2 == -EAGAIN) break;
		if (r2 < 0) return r2;
		r->sub++; r->cookie++; queued = 1;
	}
	if (queued) goblindma_kick(v, r->ch);
	struct goblindma_completion c[16];
	int got = goblindma_poll(v, r->ch, c, 16);
	if (got < 0) return got;
	for (int i = 0; i < got; i++) {
		if (c[i].status || c[i].bytes != r->d[r->done].len) { *bad = c[i]; return -EPIPE; }
		r->done++;
	}
	return got;
}

static int soak(const char *bdf, unsigned seconds, uint64_t seed)
{
	struct goblindma *v;
	struct model *sm = NULL;
	int r;
	if (bdf) {
		if ((r = goblindma_open_vfio(&v, bdf)) < 0) { fprintf(stderr, "open %s: %s\n", bdf, strerror(-r)); return 2; }
	} else {
		v = open_model(&sm);
	}
	if ((r = goblindma_attach(v)) < 0) {
		fprintf(stderr, "attach: %s\n", goblindma_error(v));
		(void)goblindma_close(v);
		return r == -EIO ? 3 : 1;
	}
	int seq = !!(goblindma_reg(v, GOBLINDMA_REG_EXT_CAPS) & GOBLINDMA_EXT_CAP_SEQ);
	const unsigned np = (2U * SOAK_REGION + SOAK_SEQ) / 4096U;
	uint32_t *pages = calloc(np, sizeof(*pages));
	uint8_t *shadow = malloc(2U * SOAK_REGION);
	int contiguous = 0;
	struct goblindma_buf hsrc, hdst, ssrc, sdst;
	if (!pages || !shadow || goblindma_card_alloc(v, pages, np, &contiguous) < 0 || !contiguous ||
	    goblindma_buf_alloc(v, 2U * SOAK_REGION, GOBLINDMA_DEV_READ, &hsrc) < 0 ||
	    goblindma_buf_alloc(v, SOAK_REGION, GOBLINDMA_DEV_WRITE, &hdst) < 0 ||
	    goblindma_buf_alloc(v, SOAK_SEQ, GOBLINDMA_DEV_READ, &ssrc) < 0 ||
	    goblindma_buf_alloc(v, SOAK_SEQ, GOBLINDMA_DEV_WRITE, &sdst) < 0 ||
	    goblindma_channel_setup(v, GOBLINDMA_H2C, 7, 7, -1) < 0 || goblindma_channel_setup(v, GOBLINDMA_C2H, 7, 7, -1) < 0) {
		fprintf(stderr, "setup failed%s: %s\n", contiguous ? "" : " (card pages not contiguous)", goblindma_error(v));
		(void)goblindma_close(v);
		return 1;
	}
	const uint64_t card = (uint64_t)pages[0] * 4096U, scard = card + 2U * SOAK_REGION;
	const uint32_t ep0 = 0x5a000001U, ep1 = 0x5b000003U;
	struct goblindma_grant g0 = {0x31, ep0, ssrc.iova, ssrc.iova + SOAK_SEQ, scard, scard + SOAK_SEQ};
	struct goblindma_grant g1 = {0xa3, ep1, sdst.iova, sdst.iova + SOAK_SEQ, scard, scard + SOAK_SEQ};
	if (sm) { model_seq_preset(sm, 0, 0xfff0U); model_seq_preset(sm, 1, 0xfff8U); }   /* cross the 16-bit wrap early */
	if (seq && (goblindma_seq_grant(v, 0, 0, &g0) || goblindma_seq_grant(v, 1, 3, &g1) || goblindma_set_seq(v, 3, 1))) {
		fprintf(stderr, "grants: %s\n", goblindma_error(v));
		(void)goblindma_close(v);
		return 1;
	}
	unsigned bad = 0;
	uint64_t rounds = 0, h2c_bytes = 0, c2h_bytes = 0, seq_ops = 0, seq_bytes = 0, descs = 0;
	struct goblindma_completion badc = {0};
	struct goblindma_seq_status b0, st;
	uint64_t rng = seed;
	static struct soak_desc dh[256], dc[256];
#define SOAK_FAIL(...) do { bad++; fprintf(stderr, "SOAK FAIL round %llu seed 0x%llx: ", (unsigned long long)rounds, (unsigned long long)seed); \
		fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); goto out; } while (0)
	uint32_t ecc0 = goblindma_reg(v, GOBLINDMA_REG_ECC_STATUS);
	uint64_t t0 = now_ns();
	if (goblindma_start(v) < 0) SOAK_FAIL("start: %s", goblindma_error(v));
	/* both regions start known: one untimed H2C over each */
	fill(hsrc.va, 2U * SOAK_REGION, (uint32_t)seed);
	if (run_channel(v, GOBLINDMA_H2C, hsrc.iova, card, 2U * SOAK_REGION, 65536U, sm ? model_wait : live_wait, NULL, &badc))
		SOAK_FAIL("initial fill: status %u (%s)", badc.status, goblindma_error(v));
	memcpy(shadow, hsrc.va, 2U * SOAK_REGION);
	ecc0 = goblindma_reg(v, GOBLINDMA_REG_ECC_STATUS);
	t0 = now_ns();
	const uint64_t end = t0 + (uint64_t)seconds * 1000000000ULL;
	uint64_t next_report = t0 + 60000000000ULL;
	unsigned x = 0;   /* region H2C writes this round; C2H reads the other */
	uint32_t seq_n = 0;
	printf("GOBLINDMA_SOAK_START seconds=%u seed=0x%llx sequencer=%d card_page=0x%x\n", seconds, (unsigned long long)seed, seq, pages[0]);
	fflush(stdout);
	while (now_ns() < end) {
		unsigned nh = soak_plan(&rng, dh, 256), nc = soak_plan(&rng, dc, 256);
		uint8_t *hs = (uint8_t *)hsrc.va + x * SOAK_REGION;
		for (unsigned i = 0; i < nh; i++) fill(hs + dh[i].off, dh[i].len, soak_rand(&rng) | 1U);
		memset(hdst.va, 0xa5, SOAK_REGION);
		struct soak_ring rh = {GOBLINDMA_H2C, hsrc.iova + x * SOAK_REGION, card + x * SOAK_REGION, dh, nh, 0, 0, (uint16_t)(rounds * 512U)};
		struct soak_ring rc = {GOBLINDMA_C2H, hdst.iova, card + (1U - x) * SOAK_REGION, dc, nc, 0, 0, (uint16_t)(rounds * 512U + 256U)};
		int seq_phase = seq ? 0 : 2;
		uint32_t slen = 256U * (1U + soak_rand(&rng) % (SOAK_SEQ / 256U));
		unsigned spins = 0;
		while (rh.done < nh || rc.done < nc || seq_phase < 2) {
			int g1 = soak_step(v, &rh, &badc), g2 = g1 < 0 ? 0 : soak_step(v, &rc, &badc);
			if (g1 < 0 || g2 < 0)
				SOAK_FAIL("%s ring: status %u (%s) cookie %u bytes %u", g1 < 0 ? "H2C" : "C2H", badc.status,
					  goblindma_status_name(badc.status), badc.cookie, badc.bytes);
			if (seq_phase < 2 && (rh.sub || rc.sub)) {
				/* one sequencer descriptor per channel while the rings run */
				int ch = seq_phase;
				if (!ch) fill(ssrc.va, slen, soak_rand(&rng) | 1U); else memset(sdst.va, 0x5a, SOAK_SEQ);
				struct goblindma_tp_desc d = {ch ? sdst.iova : ssrc.iova, (uint32_t)scard, slen, 0, (uint16_t)seq_n,
							      ch ? 3U : 0U, (uint8_t)(ch + 1), ch ? 0xa3 : 0x31, ch ? ep1 : ep0, seq_n, seq_n};
				if (goblindma_seq_status(v, ch, &b0) || goblindma_tp_offer(v, ch, &d) || seq_wait(v, ch, &b0, &st))
					SOAK_FAIL("sequencer ch%d: offer or record (%s)", ch, goblindma_error(v));
				if (SEQ16(st.records, b0.records) != 1U || SEQ16(st.refused, b0.refused) || st.last_status || st.last_bytes != slen || st.last_sequence != seq_n)
					SOAK_FAIL("sequencer ch%d: records +%u refused +%u status %u bytes %u/%u seq %u/%u", ch,
						  SEQ16(st.records, b0.records), SEQ16(st.refused, b0.refused), st.last_status,
						  st.last_bytes, slen, st.last_sequence, seq_n);
				if (ch && memcmp(sdst.va, ssrc.va, slen))
					SOAK_FAIL("sequencer C2H data differs (len %u)", slen);
				seq_ops++; seq_bytes += slen; seq_n++; seq_phase++;
			}
			if (!g1 && !g2) {
				if (++spins > 2000000U) SOAK_FAIL("no progress: H2C %u/%u C2H %u/%u", rh.done, nh, rc.done, nc);
				if (sm) model_wait(NULL); else live_wait(NULL);
			} else {
				spins = 0;
			}
		}
		const uint8_t *exp = shadow + (1U - x) * SOAK_REGION;
		for (unsigned i = 0; i < nc; i++) {
			if (memcmp((uint8_t *)hdst.va + dc[i].off, exp + dc[i].off, dc[i].len))
				SOAK_FAIL("C2H data differs: descriptor %u off 0x%x len %u", i, dc[i].off, dc[i].len);
			c2h_bytes += dc[i].len;
		}
		for (unsigned i = 0; i < nh; i++) {
			memcpy(shadow + x * SOAK_REGION + dh[i].off, hs + dh[i].off, dh[i].len);
			h2c_bytes += dh[i].len;
		}
		descs += nh + nc;
		rounds++;
		x ^= 1U;
		uint64_t now = now_ns();
		if (now >= next_report || now >= end) {
			uint32_t s = goblindma_reg(v, GOBLINDMA_REG_STATUS), e = goblindma_reg(v, GOBLINDMA_REG_ECC_STATUS);
			double secs = (double)(now - t0) / 1e9;
			printf("GOBLINDMA_SOAK_PROGRESS t=%.0f rounds=%llu descriptors=%llu h2c=%.1f MB/s c2h=%.1f MB/s seq_ops=%llu "
			       "ecc_sbe=%u ecc_dbe=%u usable_tags=%u quarantined=%u\n", secs, (unsigned long long)rounds,
			       (unsigned long long)descs, h2c_bytes / secs / 1e6, c2h_bytes / secs / 1e6, (unsigned long long)seq_ops,
			       (e >> 8) & 0xffU, (e >> 16) & 0xffU, GOBLINDMA_STATUS_USABLE_TAGS(s), GOBLINDMA_STATUS_QUARANTINED(s));
			fflush(stdout);
			next_report += 60000000000ULL;
		}
	}
	/* final read back of both regions against the shadow */
	for (unsigned k = 0; k < 2; k++) {
		memset(hdst.va, 0xa5, SOAK_REGION);
		if (run_channel(v, GOBLINDMA_C2H, hdst.iova, card + k * SOAK_REGION, SOAK_REGION, 65536U, sm ? model_wait : live_wait, NULL, &badc))
			SOAK_FAIL("final read: status %u (%s)", badc.status, goblindma_error(v));
		if (memcmp(hdst.va, shadow + k * SOAK_REGION, SOAK_REGION))
			SOAK_FAIL("final read: region %u differs", k);
	}
out:;
	uint32_t s = goblindma_reg(v, GOBLINDMA_REG_STATUS), e = goblindma_reg(v, GOBLINDMA_REG_ECC_STATUS);
	if (bad) goblindma_debug_dump(v, stderr);
	if (goblindma_stop(v) < 0 || goblindma_close(v) < 0) {
		goblindma_debug_dump(v, stderr);
		quarantine(goblindma_error(v));
	}
	double secs = (double)(now_ns() - t0) / 1e9;
	printf("GOBLINDMA_SOAK_%s seconds=%.0f seed=0x%llx rounds=%llu descriptors=%llu h2c_bytes=%llu c2h_bytes=%llu seq_ops=%llu seq_bytes=%llu "
	       "ecc_sbe=%u->%u ecc_dbe=%u->%u usable_tags=%u quarantined=%u\n", bad ? "FAIL" : "PASS", secs, (unsigned long long)seed,
	       (unsigned long long)rounds, (unsigned long long)descs, (unsigned long long)h2c_bytes, (unsigned long long)c2h_bytes,
	       (unsigned long long)seq_ops, (unsigned long long)seq_bytes, (ecc0 >> 8) & 0xffU, (e >> 8) & 0xffU, (ecc0 >> 16) & 0xffU,
	       (e >> 16) & 0xffU, GOBLINDMA_STATUS_USABLE_TAGS(s), GOBLINDMA_STATUS_QUARANTINED(s));
	free(pages); free(shadow);
	if (sm) model_free(sm);
	return bad ? 1 : 0;
#undef SOAK_FAIL
}

/*
 * --events: the platform event interrupt (docs/GOBLINDMA_PLAN.md step 6).
 * The platform's self-test record (BAR0 0x320) goes through the same queue
 * as health and DDR events. Checks: records queued at load are drained
 * first; with EVENT_MSI off a test event raises no MSI; on vector 2 each
 * test event raises exactly one, and the drained record is the test record;
 * enabling with a record queued interrupts at once; vector 3 moves it; a
 * channel's vector or one past the count is refused; channel MSIs and the
 * event MSI arrive together; off again gives silence.
 */
static int ev_poll(int fd, unsigned ms, struct model *sm)
{
	if (sm) return evcount(fd) ? 1 : 0;   /* the model writes synchronously */
	struct pollfd p = { .fd = fd, .events = POLLIN };
	int r = poll(&p, 1, (int)ms);
	return r > 0 ? (int)evcount(fd) : 0;
}

static int events(const char *bdf, unsigned rounds)
{
	struct goblindma *v;
	struct model *sm = NULL;
	unsigned bad = 0, checks = 0, msis = 0;
	int efd[4] = {-1, -1, -1, -1};
	struct goblindma_platform_event e[8];
#define ECHECK(c, ...) do { if (!(c)) { bad++; fprintf(stderr, "EVENTS FAIL: " __VA_ARGS__); fputc('\n', stderr); goto out; } checks++; } while (0)
	int r, n;
	if (bdf) {
		if ((r = goblindma_open_vfio(&v, bdf)) < 0) { fprintf(stderr, "open %s: %s\n", bdf, strerror(-r)); return 2; }
	} else {
		v = open_model(&sm);
		model_event_push(sm, 0x00000001U, 0x00000003U);   /* a health record queued at load */
	}
	if ((r = goblindma_attach(v)) < 0) {
		fprintf(stderr, "attach: %s\n", goblindma_error(v));
		(void)goblindma_close(v);
		return r == -EIO ? 3 : 1;
	}
	if (!(goblindma_reg(v, GOBLINDMA_REG_FEATURES) & GOBLINDMA_FEATURE_EVENT_MSI)) {
		fprintf(stderr, "image has no event MSI (FEATURES 0x%08x)\n", goblindma_reg(v, GOBLINDMA_REG_FEATURES));
		(void)goblindma_close(v);
		return 4;
	}
	uint32_t pages[2];
	int contiguous = 0;
	struct goblindma_buf src, dst;
	struct goblindma_completion c;
	if (goblindma_card_alloc(v, pages, 2, &contiguous) < 0 || !contiguous ||
	    goblindma_buf_alloc(v, 8192, GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE, &src) < 0 ||
	    goblindma_buf_alloc(v, 8192, GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE, &dst) < 0 ||
	    goblindma_channel_setup(v, GOBLINDMA_H2C, 6, 6, 0) < 0 || goblindma_channel_setup(v, GOBLINDMA_C2H, 6, 6, 1) < 0) {
		fprintf(stderr, "setup failed: %s\n", goblindma_error(v));
		(void)goblindma_close(v);
		return 1;
	}
	for (int i = 0; i < 4; ++i) efd[i] = eventfd(0, EFD_NONBLOCK);
	ECHECK(goblindma_irq_enable(v, efd, 4) == 0, "MSI with 4 vectors: %s", goblindma_error(v));
	ECHECK(goblindma_start(v) == 0, "start: %s", goblindma_error(v));
	if (bdf) irq_lines(bdf, "start");
	/* records queued before we looked (health changes since the load) */
	unsigned initial = 0;
	while ((n = goblindma_events_drain(v, e, 8)) > 0) {
		for (int i = 0; i < n; ++i)
			printf("GOBLINDMA_EVENT initial seq=%u ts=%u meta=0x%08x payload=0x%08x\n", e[i].sequence, e[i].timestamp, e[i].metadata, e[i].payload);
		initial += (unsigned)n;
	}
	ECHECK(n == 0, "initial drain: %s", goblindma_error(v));
	ECHECK(goblindma_event_irq(v, 4) == -EINVAL, "vector 4 accepted");
	ECHECK(goblindma_event_irq(v, 0) == -EBUSY, "channel 0's vector accepted");
	ECHECK(goblindma_event_fd(v) == -1, "an event fd while off");
	uint32_t req0 = goblindma_reg(v, GOBLINDMA_REG_EVENT_MSI) >> 24;

	/* off: no interrupt; the record is still queued and pending */
	ECHECK(goblindma_event_test(v) == 0, "self-test event refused (off)");
	ECHECK(ev_poll(efd[2], 50, sm) == 0 && ev_poll(efd[3], 1, sm) == 0, "MSI with EVENT_MSI off");
	ECHECK((goblindma_reg(v, GOBLINDMA_REG_EVENT_MSI) & 0x10000U) && (goblindma_reg(v, GOBLINDMA_REG_EVENT_MSI) >> 24) == req0,
	       "off: EVENT_MSI 0x%08x", goblindma_reg(v, GOBLINDMA_REG_EVENT_MSI));
	ECHECK(goblindma_event_test(v) == -EBUSY, "self-test accepted with the queue non-empty");
	ECHECK(goblindma_events_drain(v, e, 8) == 1 && (e[0].metadata & 0xffU) == 0xfeU && e[0].payload == 0x45565454U,
	       "off: drained record meta 0x%08x payload 0x%08x", e[0].metadata, e[0].payload);

	/* enabling with a record queued interrupts at once */
	ECHECK(goblindma_event_test(v) == 0, "self-test event refused (pre-enable)");
	ECHECK(goblindma_event_irq(v, 2) == 0, "enable vector 2: %s", goblindma_error(v));
	ECHECK(goblindma_event_fd(v) == efd[2], "event fd");
	ECHECK((n = ev_poll(efd[2], 1000, sm)) == 1, "enable with a record queued: %d MSIs", n);
	msis++;
	ECHECK(goblindma_events_drain(v, e, 8) == 1, "pre-enable record: %s", goblindma_error(v));
	ECHECK(goblindma_events_drain(v, e, 8) == 0, "queue not empty after the drain");

	/* one test event, one interrupt, one record; nothing on the others */
	for (unsigned k = 0; k < rounds; ++k) {
		ECHECK(goblindma_event_test(v) == 0, "round %u: self-test event refused", k);
		ECHECK((n = ev_poll(efd[2], 1000, sm)) >= 1, "round %u: no MSI", k);
		msis++;
		ECHECK(goblindma_events_drain(v, e, 8) == 1 && e[0].payload == 0x45565454U, "round %u: drain", k);
		ECHECK(ev_poll(efd[2], sm ? 0 : 5, sm) == 0 && n == 1, "round %u: %d MSIs for one event", k, n);
		ECHECK(evcount(efd[0]) == 0 && evcount(efd[1]) == 0 && evcount(efd[3]) == 0, "round %u: MSI on another vector", k);
	}
	ECHECK((goblindma_reg(v, GOBLINDMA_REG_EVENT_MSI) >> 24) == ((req0 + msis) & 0xffU),
	       "EVENT_MSI requests %u, expected %u", goblindma_reg(v, GOBLINDMA_REG_EVENT_MSI) >> 24, (req0 + msis) & 0xffU);

	/* vector 3 */
	ECHECK(goblindma_event_irq(v, 3) == 0, "enable vector 3: %s", goblindma_error(v));
	ECHECK(goblindma_event_test(v) == 0, "vector 3: self-test refused");
	ECHECK(ev_poll(efd[3], 1000, sm) == 1 && evcount(efd[2]) == 0, "vector 3: wrong vector");
	msis++;
	ECHECK(goblindma_events_drain(v, e, 8) == 1, "vector 3: drain");

	/* beside channel traffic: interrupting H2C and C2H descriptors and an event */
	ECHECK(goblindma_event_irq(v, 2) == 0, "vector 2 again");
	memset(src.va, 0x5a, 8192); memset(dst.va, 0, 8192);
	const uint64_t card = (uint64_t)pages[0] * 4096U;
	ECHECK(goblindma_submit(v, GOBLINDMA_H2C, src.iova, card, 8192, GOBLINDMA_DESC_IRQ, 7, 1) == 0, "submit H2C: %s", goblindma_error(v));
	ECHECK(goblindma_event_test(v) == 0, "traffic: self-test refused");
	ECHECK(goblindma_wait(v, GOBLINDMA_H2C, &c, 1, 2000) == 1 && c.status == 0, "H2C");
	ECHECK(goblindma_submit(v, GOBLINDMA_C2H, dst.iova, card, 8192, GOBLINDMA_DESC_IRQ, 8, 1) == 0, "submit C2H: %s", goblindma_error(v));
	ECHECK(goblindma_wait(v, GOBLINDMA_C2H, &c, 1, 2000) == 1 && c.status == 0 && !memcmp(src.va, dst.va, 8192), "C2H round trip");
	ECHECK(ev_poll(efd[2], 1000, sm) == 1, "traffic: no event MSI");
	msis++;
	ECHECK(goblindma_events_drain(v, e, 8) == 1, "traffic: drain");

	/* off again: silence */
	ECHECK(goblindma_event_irq(v, -1) == 0, "disable: %s", goblindma_error(v));
	ECHECK(goblindma_event_test(v) == 0, "off again: self-test refused");
	ECHECK(ev_poll(efd[2], 50, sm) == 0 && ev_poll(efd[3], 1, sm) == 0, "off again: MSI");
	ECHECK(goblindma_events_drain(v, e, 8) == 1, "off again: drain");
	ECHECK((goblindma_reg(v, GOBLINDMA_REG_EVENT_MSI) >> 24) == ((req0 + msis) & 0xffU), "requests counted while off");
out:
	if (bdf) irq_lines(bdf, "end");
	(void)goblindma_stop(v);
	(void)goblindma_close(v);
	for (int i = 0; i < 4; ++i) if (efd[i] >= 0) close(efd[i]);
	if (bad) return 1;
	printf("GOBLINDMA_EVENTS_PASS checks=%u msi=%u rounds=%u initial=%u\n", checks, msis, rounds, initial);
	return 0;
#undef ECHECK
}

/*
 * --pr-load / --pr-model: partial reconfiguration (unpublished PR shell).
 * Loads a persona RBF into the shell's role region while GoblinDMA keeps
 * working: a verified 16 KiB host -> card -> host round trip runs before the
 * load, after every 16384 bitstream words (role frozen) and after it. Checks
 * the role's ID and its function before and after (persona A adds, B xors).
 * --pr-model runs the same against the software model, plus a failed load,
 * the role hold and the rejection paths.
 */
#define ROLE_A 0x524f4c41U
#define ROLE_B 0x524f4c42U
struct pr_ctx {
	struct goblindma *v;
	struct goblindma_buf src, dst;
	uint64_t card;
	unsigned trips, bad;
	void (*wait)(void *);
};
static int pr_trip(struct pr_ctx *c)
{
	struct goblindma_completion bad = {0};
	fill(c->src.va, 16384, 0x9e000000U + c->trips);
	memset(c->dst.va, 0, 16384);
	int r = run_channel(c->v, GOBLINDMA_H2C, c->src.iova, c->card, 16384, 4096, c->wait, c->v, &bad);
	if (!r) r = run_channel(c->v, GOBLINDMA_C2H, c->dst.iova, c->card, 16384, 4096, c->wait, c->v, &bad);
	c->trips++;
	if (r || memcmp(c->src.va, c->dst.va, 16384)) {
		c->bad++;
		fprintf(stderr, "PR: round trip %u failed (%d, status %u): %s\n", c->trips, r, bad.status, goblindma_error(c->v));
		return 1;
	}
	return 0;
}
static int pr_between(void *arg, uint32_t sent) { (void)sent; return pr_trip(arg); }
/* The role answers its ID with VERSION 1; the ident roles also compute (A
   adds, B xors). Other personas have their own function test (--role-script).
   Returns 0 if it answers as `id` does. */
static int pr_role_check(struct goblindma *v, uint32_t id)
{
	uint32_t a = 0x12345678U, b = 0x0f0f1111U;
	/* Persona A is version 2 since it became the base's boundary probe
	 * (hardware/platform/roles/role_ident_a.sv); the TXQ persona is version
	 * 2 since it reads its blocks from DDR (TXQ_ENGINE increment 8); every
	 * other role is 1. */
	uint32_t ver = goblindma_role_rd(v, 1);
	if (goblindma_role_rd(v, 0) != id ||
	    !(ver == 1U || ((id == ROLE_A || id == 0x54585131U) && ver == 2U))) return -1;
	if (id != ROLE_A && id != ROLE_B) return 0;
	goblindma_role_wr(v, 2, a); goblindma_role_wr(v, 3, b);
	uint32_t want = id == ROLE_B ? (a ^ b) : (a + b);
	return goblindma_role_rd(v, 2) == a && goblindma_role_rd(v, 3) == b && goblindma_role_rd(v, 4) == want ? 0 : -1;
}

struct role_ddr_result {
	uint32_t done, errors, read_refusals, first_error, cycles, accepted, stalls;
	uint16_t lease_refusals, lookups;
};

/* Counter snapshot taken when a ROLD run starts, so a run can be started,
 * overlapped with DMA traffic and finished later (--role-ddr-live). */
struct role_ddr_snap {
	uint32_t lines, accepted, lease, stalls, bar0_timeouts;
	enum goblindma_role_ddr_mode mode;
};

static int role_ddr_start(struct goblindma *v, uint32_t base, uint32_t lines,
			  enum goblindma_role_ddr_mode mode, struct role_ddr_snap *s)
{
	if (!goblindma_pr_present(v) || goblindma_bar0(v, GOBLINDMA_PR_VERSION) >> 16 < 4U ||
	    pr_role_check(v, GOBLINDMA_ROLE_DDR_ID))
		return -ENOTSUP;
	uint32_t status = goblindma_role_rd(v, GOBLINDMA_ROLE_DDR_STATUS);
	if (status == UINT32_MAX) return -EIO;
	if (status & 1U) return -EBUSY;

	s->lines = lines;
	s->mode = mode;
	s->accepted = goblindma_bar0(v, GOBLINDMA_PR_ROLE_DDR_LINES);
	s->lease = goblindma_bar0(v, GOBLINDMA_PR_ROLE_DDR_REFUSE);
	s->stalls = goblindma_bar0(v, GOBLINDMA_PR_ROLE_DDR_STALL);
	s->bar0_timeouts = goblindma_reg(v, GOBLINDMA_REG_BAR0_TIMEOUTS);
	if (goblindma_role_wr(v, GOBLINDMA_ROLE_DDR_BASE_LINE, base) ||
	    goblindma_role_wr(v, GOBLINDMA_ROLE_DDR_LENGTH, lines) ||
	    goblindma_role_wr(v, GOBLINDMA_ROLE_DDR_SEED, 0x1b873593U) ||
	    goblindma_role_wr(v, GOBLINDMA_ROLE_DDR_START, 1U | (uint32_t)mode << 1))
		return -EIO;
	return 0;
}

static int role_ddr_finish(struct goblindma *v, const struct role_ddr_snap *s, int model,
			   struct role_ddr_result *out)
{
	uint32_t status, lines = s->lines;
	uint64_t deadline = now_ns() + 2000000000ULL + 5000ULL * lines;
	do {
		status = goblindma_role_rd(v, GOBLINDMA_ROLE_DDR_STATUS);
		if (status == UINT32_MAX || (status & 4U)) return -EIO;
		if (status == 2U) break;
		if (!(status & 1U)) return -EIO;
		if (!model) live_wait(v);
	} while (now_ns() < deadline);
	if (status != 2U) return -ETIMEDOUT;

	out->done = goblindma_role_rd(v, GOBLINDMA_ROLE_DDR_DONE);
	out->errors = goblindma_role_rd(v, GOBLINDMA_ROLE_DDR_ERRORS);
	out->read_refusals = goblindma_role_rd(v, GOBLINDMA_ROLE_DDR_REFUSALS);
	out->first_error = goblindma_role_rd(v, GOBLINDMA_ROLE_DDR_FIRST_ERROR);
	out->cycles = goblindma_role_rd(v, GOBLINDMA_ROLE_DDR_CYCLES);
	uint32_t offered = (s->mode == GOBLINDMA_ROLE_DDR_CHECK ? 2U : 1U) * lines;
	for (unsigned poll = 0; poll < 100U; poll++) {
		out->accepted = goblindma_bar0(v, GOBLINDMA_PR_ROLE_DDR_LINES) - s->accepted;
		if (out->accepted >= offered || goblindma_dead(v)) break;
	}
	out->stalls = goblindma_bar0(v, GOBLINDMA_PR_ROLE_DDR_STALL) - s->stalls;
	uint32_t final_lease = goblindma_bar0(v, GOBLINDMA_PR_ROLE_DDR_REFUSE);
	out->lease_refusals = (uint16_t)(final_lease - s->lease);
	out->lookups = (uint16_t)((final_lease >> 16) - (s->lease >> 16));
	if (goblindma_reg(v, GOBLINDMA_REG_BAR0_TIMEOUTS) != s->bar0_timeouts ||
	    out->done != lines || out->accepted != offered)
		return -EIO;
	return 0;
}

static int role_ddr_run(struct goblindma *v, uint32_t base, uint32_t lines,
			enum goblindma_role_ddr_mode mode, int model, struct role_ddr_result *out)
{
	struct role_ddr_snap s;
	int r = role_ddr_start(v, base, lines, mode, &s);
	return r ? r : role_ddr_finish(v, &s, model, out);
}

static int role_ddr_number(const char *arg, uint32_t limit, uint32_t *value)
{
	char *end;
	errno = 0;
	unsigned long long n = strtoull(arg, &end, 0);
	if (errno || arg == end || *end || n > limit) return -1;
	*value = (uint32_t)n;
	return 0;
}

static int role_ddr_cmd(const char *bdf, const char *base_arg, const char *lines_arg, const char *mode_arg)
{
	uint32_t base, lines;
	enum goblindma_role_ddr_mode mode = GOBLINDMA_ROLE_DDR_CHECK;
	if (mode_arg && !strcmp(mode_arg, "read")) mode = GOBLINDMA_ROLE_DDR_READ;
	else if (mode_arg && !strcmp(mode_arg, "write")) mode = GOBLINDMA_ROLE_DDR_WRITE;
	else if (mode_arg && strcmp(mode_arg, "check")) {
		fprintf(stderr, "--role-ddr-test mode must be check, read, or write\n");
		return 2;
	}
	if (role_ddr_number(base_arg, (1U << 26) - 1U, &base) ||
	    role_ddr_number(lines_arg, (1U << 26) - base, &lines) || !lines) {
		fprintf(stderr, "--role-ddr-test requires a nonempty range within the 26-bit line address space\n");
		return 2;
	}
	struct goblindma *v;
	int rc = goblindma_open_vfio(&v, bdf);
	if (rc < 0) { fprintf(stderr, "open %s: %s\n", bdf, strerror(-rc)); return 2; }
	struct role_ddr_result result = {0};
	rc = goblindma_attach(v);
	if (!rc) rc = role_ddr_run(v, base, lines, mode, 0, &result);
	if (rc < 0)
		fprintf(stderr, "role DDR test: %s%s\n", strerror(-rc),
			rc == -ENOTSUP ? " (requires active ROLD and shell VERSION 4)" : "");
	else
		printf("ROLE_DDR_%s base=0x%x lines=%u errors=%u read_refusals=%u first_error=0x%x cycles=%u accepted=%u lease_refusals=%u lookups=%u stalls=%u\n",
		       result.errors ? "FAIL" : "PASS", base, result.done, result.errors, result.read_refusals,
		       result.first_error, result.cycles, result.accepted, result.lease_refusals, result.lookups, result.stalls);
	(void)goblindma_close(v);
	return rc || result.errors ? 1 : 0;
}

/*
 * --role-ddr-live: ROLD's write/check engine and GoblinDMA traffic at once
 * through the shared DDR line mux (shell VERSION 4). One process, because
 * the VFIO device has one owner: ROLD gets 256 card pages (16384 lines) of
 * its own from the allocator (role lines need DMA-client pages), GoblinDMA
 * moves 16 MiB each way through 4096 other pages. Each round starts a ROLD
 * check run, then H2C, finishes ROLD; again with C2H. Every ROLD line and
 * every DMA byte is checked, and ROLE_DDR_STALL must show the role waited
 * at the mux (real contention). Last, a read-only ROLD run on page 0, which
 * the allocator never grants, must be refused line by line.
 */
static int role_ddr_live(const char *bdf, unsigned rounds)
{
	const uint32_t bytes = 16U << 20, chunk = 4096U, role_pages = 256U, lines = role_pages * 64U;
	struct goblindma *v;
	int r = goblindma_open_vfio(&v, bdf);
	if (r < 0) { fprintf(stderr, "open %s: %s\n", bdf, strerror(-r)); return 2; }
	if ((r = goblindma_attach(v)) < 0) {
		fprintf(stderr, "attach: %s\n", goblindma_error(v));
		(void)goblindma_close(v);
		return r == -EIO ? 3 : 1;
	}
	unsigned n = bytes / 4096U;
	uint32_t *pages = calloc(n, sizeof(*pages)), *rp = calloc(role_pages, sizeof(*rp));
	int contiguous = 0, role_contiguous = 0;
	struct goblindma_buf src, dst;
	struct goblindma_completion bad = {0};
	if (!pages || !rp || goblindma_card_alloc(v, rp, role_pages, &role_contiguous) < 0 || !role_contiguous ||
	    goblindma_card_alloc(v, pages, n, &contiguous) < 0 || !contiguous ||
	    goblindma_buf_alloc(v, bytes, GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE, &src) < 0 ||
	    goblindma_buf_alloc(v, bytes, GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE, &dst) < 0 ||
	    goblindma_channel_setup(v, GOBLINDMA_H2C, 6, 6, -1) < 0 ||
	    goblindma_channel_setup(v, GOBLINDMA_C2H, 6, 6, -1) < 0 || goblindma_start(v) < 0) {
		fprintf(stderr, "setup failed%s: %s\n", contiguous && role_contiguous ? "" : " (card pages not contiguous)",
			goblindma_error(v));
		(void)goblindma_close(v);
		free(pages); free(rp);
		return 1;
	}
	uint32_t base = rp[0] * 64U;
	uint64_t card = (uint64_t)pages[0] * 4096U;
	int ok = 1;
	uint32_t role_stalls = 0, dma_stall0 = goblindma_reg(v, GOBLINDMA_REG_DDR_STALL), busy_after_dma = 0;
	double h2c_mb = 0, c2h_mb = 0;
	for (unsigned round = 0; ok && round < rounds; round++) {
		fill(src.va, bytes, (uint32_t)now_ns() ^ round);
		memset(dst.va, 0, bytes);
		for (int dir = 0; ok && dir < 2; dir++) {
			int ch = dir ? GOBLINDMA_C2H : GOBLINDMA_H2C;
			struct role_ddr_snap s;
			struct role_ddr_result res = {0};
			r = role_ddr_start(v, base, lines, GOBLINDMA_ROLE_DDR_CHECK, &s);
			if (r) { fprintf(stderr, "round %u: ROLD start: %s\n", round, strerror(-r)); ok = 0; break; }
			uint64_t t0 = now_ns();
			if (run_channel(v, ch, dir ? dst.iova : src.iova, card, bytes, chunk, live_wait, NULL, &bad)) {
				fprintf(stderr, "round %u: %s failed: %s (status %u %s)\n", round, dir ? "C2H" : "H2C",
					goblindma_error(v), bad.status, goblindma_status_name(bad.status));
				goblindma_debug_dump(v, stderr);
				ok = 0;
			}
			double mb = bytes * 1e3 / (double)(now_ns() - t0);
			if (dir) c2h_mb += mb; else h2c_mb += mb;
			if (goblindma_role_rd(v, GOBLINDMA_ROLE_DDR_STATUS) & 1U) busy_after_dma++;
			r = role_ddr_finish(v, &s, 0, &res);
			printf("ROLE_DDR_LIVE round=%u %s dma=%.1f MB/s rold_lines=%u errors=%u read_refusals=%u cycles=%u accepted=%u lease_refusals=%u lookups=%u stalls=%u rc=%d\n",
			       round, dir ? "c2h" : "h2c", mb, res.done, res.errors, res.read_refusals, res.cycles,
			       res.accepted, res.lease_refusals, res.lookups, res.stalls, r);
			if (r || res.errors || res.lease_refusals) ok = 0;
			role_stalls += res.stalls;
		}
		if (ok && memcmp(src.va, dst.va, bytes)) {
			fprintf(stderr, "round %u: DMA data mismatch\n", round);
			ok = 0;
		}
	}
	uint32_t dma_stall = goblindma_reg(v, GOBLINDMA_REG_DDR_STALL) - dma_stall0;
	/* Authority: page 0 is never granted, so every read must be refused. */
	struct role_ddr_result neg = {0};
	int nr = ok ? role_ddr_run(v, 0, 64U, GOBLINDMA_ROLE_DDR_READ, 0, &neg) : -ECANCELED;
	int refused = nr == 0 && neg.read_refusals == 64U && neg.lease_refusals >= 1U;
	if (ok)
		printf("ROLE_DDR_LIVE refusal page=0 lines=%u read_refusals=%u errors=%u lease_refusals=%u rc=%d\n",
		       neg.done, neg.read_refusals, neg.errors, neg.lease_refusals, nr);
	if (goblindma_stop(v) < 0 || goblindma_close(v) < 0) {
		goblindma_debug_dump(v, stderr);
		quarantine(goblindma_error(v));
	}
	int pass = ok && refused && role_stalls > 0;
	printf("ROLE_DDR_LIVE_%s rounds=%u rold_page=0x%x rold_lines=%u dma_page=0x%x h2c=%.1f MB/s c2h=%.1f MB/s role_stalls=%u dma_ddr_stall=%u rold_busy_after_dma=%u refused=%d\n",
	       pass ? "PASS" : "FAIL", rounds, rp[0], lines, pages[0], rounds ? h2c_mb / rounds : 0.0,
	       rounds ? c2h_mb / rounds : 0.0, role_stalls, dma_stall, busy_after_dma, refused);
	free(pages); free(rp);
	return pass ? 0 : 1;
}

/* --pr-load-drain: the outgoing persona must be ROLD with DDR reads in
 * flight when the load freezes it (PR shell VERSION 4 drain). */
static int pr_drain;

static int pr_cmd(const char *bdf, const char *path, uint32_t expect_id, unsigned flags)
{
	struct model *sm = NULL;
	struct pr_ctx c = {0};
	unsigned checks = 0, bad = 0;
	uint8_t *rbf = NULL; size_t bytes = 0;
	struct goblindma_pr_result res = {0}, main_res = {0};
	uint32_t id1 = 0;
	/* Drain test state; declared before the first PCHECK (goto out). */
	uint32_t *dp = NULL, d_lines = 0, d_base = 0, d_before = 0, d_at_load = 0;
	int r;
	unsigned role_clock_mhz = 0;
#define PCHECK(cond, ...) do { if (!(cond)) { bad++; fprintf(stderr, "PR FAIL: " __VA_ARGS__); fputc('\n', stderr); goto out; } checks++; } while (0)
	if (bdf) {
		FILE *f = fopen(path, "rb");
		if (!f) { fprintf(stderr, "%s: %s\n", path, strerror(errno)); return 2; }
		if (fseek(f, 0, SEEK_END) || (long)(bytes = (size_t)ftell(f)) <= 0 || fseek(f, 0, SEEK_SET) ||
		    !(rbf = malloc(bytes)) || fread(rbf, 1, bytes, f) != bytes) {
			fprintf(stderr, "%s: cannot read\n", path); fclose(f); free(rbf); return 2;
		}
		fclose(f);
        char *clock_manifest = malloc(strlen(path) + sizeof(".MANIFEST"));
        if (!clock_manifest) { free(rbf); return 2; }
        sprintf(clock_manifest, "%s.MANIFEST", path);
        int clock_rc = goblindma_role_clock_manifest(clock_manifest, &role_clock_mhz);
        free(clock_manifest);
        if (clock_rc && clock_rc != -ENOENT) {
            fprintf(stderr, "%s.MANIFEST: invalid role clock metadata\n", path); free(rbf); return 2;
        }
		if ((r = goblindma_open_vfio(&c.v, bdf)) < 0) { fprintf(stderr, "open %s: %s\n", bdf, strerror(-r)); free(rbf); return 2; }
		c.wait = live_wait;
	} else {
		c.v = open_model(&sm);
		c.wait = model_wait;
		bytes = 40000U * 4U;   /* the model's persona: word i = 0xb0000000 + i */
		rbf = malloc(bytes);
		for (uint32_t i = 0; i < 40000U; i++) {
			uint32_t w = 0xb0000000U + i;
			memcpy(rbf + 4U * i, &w, 4);
		}
		model_pr_setup(sm, 40000U, ROLE_B, 0, 0);
		expect_id = ROLE_B;
	}
	struct goblindma *v = c.v;
	if ((r = goblindma_attach(v)) < 0) {
		fprintf(stderr, "attach: %s\n", goblindma_error(v));
		(void)goblindma_close(v); free(rbf);
		return r == -EIO ? 3 : 1;
	}
	if (!goblindma_pr_present(v)) {
		fprintf(stderr, "image has no PR shell (BAR0 0x8000 = 0x%08x)\n", goblindma_bar0(v, GOBLINDMA_PR_BASE));
		(void)goblindma_close(v); free(rbf);
		return 4;
	}
	uint32_t pages[4]; int contiguous = 0;
	PCHECK(goblindma_card_alloc(v, pages, 4, &contiguous) == 0 && contiguous &&
	       goblindma_buf_alloc(v, 16384, GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE, &c.src) == 0 &&
	       goblindma_buf_alloc(v, 16384, GOBLINDMA_DEV_READ | GOBLINDMA_DEV_WRITE, &c.dst) == 0 &&
	       goblindma_channel_setup(v, GOBLINDMA_H2C, 6, 6, -1) == 0 &&
	       goblindma_channel_setup(v, GOBLINDMA_C2H, 6, 6, -1) == 0 && goblindma_start(v) == 0,
	       "setup: %s", goblindma_error(v));
	c.card = (uint64_t)pages[0] * 4096U;
	uint32_t st0 = goblindma_pr_status(v), id0 = goblindma_role_rd(v, 0);
	printf("PR before: STATUS 0x%08x role 0x%08x\n", st0, id0);
	PCHECK(!(st0 & 8U), "a load is in progress (STATUS 0x%08x)", st0);
	PCHECK((st0 & 0x40U) == 0 || pr_role_check(v, id0) == 0, "role 0x%08x does not compute as itself", id0);
	PCHECK(pr_trip(&c) == 0, "round trip before the load");
	/* Drain test: start a long ROLD check on its own 16 MiB of pages and
	 * load the next persona once ROLD is reading back, so the freeze and the
	 * role adapter's flush meet lines in flight. Afterwards the new ROLD
	 * must be idle and a full check on the same pages must be exact. */
	struct role_ddr_snap ds;
	if (pr_drain) {
		const unsigned dn = 4096U;
		int dc = 0;
		dp = calloc(dn, sizeof(*dp));
		PCHECK(id0 == GOBLINDMA_ROLE_DDR_ID, "drain test needs ROLD active, found 0x%08x", id0);
		PCHECK(dp && goblindma_card_alloc(v, dp, dn, &dc) == 0 && dc, "drain pages: %s", goblindma_error(v));
		d_lines = dn * 64U;
		d_base = dp[0] * 64U;
		PCHECK(role_ddr_start(v, d_base, d_lines, GOBLINDMA_ROLE_DDR_CHECK, &ds) == 0, "start ROLD");
		d_before = ds.accepted;
		uint64_t until = now_ns() + 2000000000ULL;
		do d_at_load = goblindma_bar0(v, GOBLINDMA_PR_ROLE_DDR_LINES) - d_before;
		while (d_at_load < d_lines + d_lines / 4U && now_ns() < until);
		PCHECK(d_at_load >= d_lines + d_lines / 4U &&
		       (goblindma_role_rd(v, GOBLINDMA_ROLE_DDR_STATUS) & 1U),
		       "ROLD not busy in its read pass (%u lines accepted)", d_at_load);
	}
	if ((goblindma_bar0(v, GOBLINDMA_PR_VERSION) >> 16) >= 5U) {
        r = goblindma_pr_load_clock(v, rbf, bytes, flags, role_clock_mhz, &res, pr_between, &c);
	} else {
        r = goblindma_pr_load_opts(v, rbf, bytes, flags, &res, pr_between, &c);
	}
	printf("PR load: rc %d STATUS 0x%08x words %u/%u freeze %u cycles (%.3f ms) host %.3f ms trips %u\n", r,
	       res.status, res.words, res.sent, res.freeze_cycles, res.freeze_cycles / 125e3, res.ns / 1e6, c.trips);
	PCHECK(r == 0, "load: %s", goblindma_error(v));
	main_res = res;
	id1 = goblindma_role_rd(v, 0);
	PCHECK(!expect_id || id1 == expect_id, "role 0x%08x after the load, expected 0x%08x", id1, expect_id);
	PCHECK(pr_role_check(v, id1) == 0, "role 0x%08x does not compute as itself", id1);
	PCHECK(pr_trip(&c) == 0 && c.bad == 0, "round trips: %u of %u failed", c.bad, c.trips);
	PCHECK(goblindma_role_hold(v, 1) == 0 && goblindma_role_rd(v, 0) == 0xffffffffU, "hold");
	PCHECK(goblindma_role_hold(v, 0) == 0 && goblindma_role_rd(v, 0) == id1, "release");
	if (pr_drain) {
		uint32_t total = goblindma_bar0(v, GOBLINDMA_PR_ROLE_DDR_LINES) - d_before;
		uint32_t st = goblindma_role_rd(v, GOBLINDMA_ROLE_DDR_STATUS);
		printf("PR drain: old run %u of %u lines accepted at the load, %u in total; new ROLD status 0x%x\n",
		       d_at_load, 2U * d_lines, total, st);
		PCHECK(total < 2U * d_lines, "the old ROLD run finished before the freeze");
		PCHECK(st == 0U, "new ROLD not idle after the load (status 0x%x)", st);
		struct role_ddr_result dr = {0};
		r = role_ddr_run(v, d_base, d_lines, GOBLINDMA_ROLE_DDR_CHECK, 0, &dr);
		printf("PR drain: check after the load rc %d lines %u errors %u read_refusals %u accepted %u lease_refusals %u\n",
		       r, dr.done, dr.errors, dr.read_refusals, dr.accepted, dr.lease_refusals);
		PCHECK(r == 0 && dr.errors == 0 && dr.read_refusals == 0 && dr.lease_refusals == 0,
		       "check on the drained pages");
		PCHECK(pr_trip(&c) == 0 && c.bad == 0, "round trip after the drain check");
	}
	if (sm) {
		/* a failed load: incompatible bitstream at word 100 */
		model_pr_setup(sm, 40000U, ROLE_A, 100U, 3U);
		r = goblindma_pr_load(v, rbf, bytes, &res);
		PCHECK(r == -EIO && (res.status & 7U) == 3U && goblindma_role_rd(v, 0) == 0xffffffffU,
		       "failed load: rc %d STATUS 0x%08x", r, res.status);
		PCHECK(goblindma_role_hold(v, 0) == -ENOENT, "released a role that is not valid");
		PCHECK(pr_trip(&c) == 0, "round trip after a failed load");
		model_pr_setup(sm, 40000U, ROLE_A, 0, 0);
		PCHECK(goblindma_pr_load(v, rbf, bytes, &res) == 0 && pr_role_check(v, ROLE_A) == 0, "reload A");
		/* a short file: the loader is still waiting at the end */
		model_pr_setup(sm, 40000U, ROLE_B, 0, 0);
		r = goblindma_pr_load(v, rbf, 1000U * 4U, &res);
		PCHECK(r == -ETIMEDOUT && (goblindma_pr_status(v) & 8U), "short file: rc %d", r);
		goblindma_bar0(v, 0); /* the next START is refused while busy */
		PCHECK(goblindma_pr_load(v, rbf, bytes, &res) == -EBUSY, "load while busy");
		/* double PR: a persona with initialised memory, first pass 30000 words */
		PCHECK(goblindma_pr_abort(v) == 0 && !(goblindma_pr_status(v) & 8U), "abort the waiting load");
		model_pr_setup(sm, 40000U, ROLE_A, 0, 0);
		model_pr_double(sm, 30000U, 3U);
		PCHECK(goblindma_pr_load_opts(v, rbf, bytes, GOBLINDMA_PR_DOUBLE, &res, NULL, NULL) == 0 &&
		       (res.status & 0x100U) && res.words == 40000U && pr_role_check(v, ROLE_A) == 0,
		       "double PR load: STATUS 0x%08x words %u", res.status, res.words);
		model_pr_setup(sm, 40000U, ROLE_B, 0, 0);
		model_pr_double(sm, 30000U, 3U);
		r = goblindma_pr_load(v, rbf, bytes, &res);
		PCHECK(r == -EIO && res.words == 30000U, "double-PR persona loaded single-pass: rc %d words %u", r, res.words);
		model_pr_setup(sm, 40000U, ROLE_B, 0, 0);
		r = goblindma_pr_load_opts(v, rbf, bytes, GOBLINDMA_PR_DOUBLE, &res, NULL, NULL);
		PCHECK(r == -ETIMEDOUT && goblindma_pr_abort(v) == 0, "single-pass persona loaded double: rc %d", r);
		model_pr_setup(sm, 40000U, ROLE_B, 0, 0);
		model_pr_double(sm, 30000U, 2U);
		PCHECK(goblindma_pr_load_opts(v, rbf, bytes, GOBLINDMA_PR_DOUBLE, &res, NULL, NULL) == -ENOTSUP,
		       "double PR on a VERSION 2 shell");
		model_pr_setup(sm, 40000U, GOBLINDMA_ROLE_DDR_ID, 0, 0);
		model_pr_double(sm, 0, 4U);
		PCHECK(goblindma_pr_load(v, rbf, bytes, &res) == 0 &&
		       pr_role_check(v, GOBLINDMA_ROLE_DDR_ID) == 0, "load DDR role");
		struct role_ddr_result ddr;
		uint32_t base = pages[0] * 64U + 63U;
		PCHECK(role_ddr_run(v, base, 65U, GOBLINDMA_ROLE_DDR_CHECK, 1, &ddr) == 0 &&
		       ddr.errors == 0 && ddr.lease_refusals == 0 && ddr.lookups == 130U,
		       "DDR role write/check across pages");
		uint8_t *line = model_card(sm, (uint64_t)base * 64U, 64U);
		line[0] ^= 1U;
		PCHECK(role_ddr_run(v, base, 65U, GOBLINDMA_ROLE_DDR_READ, 1, &ddr) == 0 &&
		       ddr.errors == 1U && ddr.first_error == base && ddr.lookups == 65U, "DDR role read-only detects corrupt data");
		PCHECK(role_ddr_run(v, base, 1U, GOBLINDMA_ROLE_DDR_WRITE, 1, &ddr) == 0 &&
		       ddr.errors == 0 && ddr.accepted == 1U, "DDR role write-only");
		PCHECK(role_ddr_run(v, 0, 1U, GOBLINDMA_ROLE_DDR_CHECK, 1, &ddr) == 0 &&
		       ddr.errors == 2U && ddr.read_refusals == 1U && ddr.lease_refusals == 2U,
		       "DDR role access without authority");
		PCHECK(model_pr_bad_words(sm) == 0 && model_errors(sm) == 0, "model: %u bad words, %u violations",
		       model_pr_bad_words(sm), model_errors(sm));
	}
out:
	if (!bad)
		printf("GOBLINDMA_PR_PASS checks=%u role=0x%08x trips=%u words=%u freeze_ms=%.3f host_ms=%.3f%s\n", checks,
		       id1, c.trips, main_res.words, main_res.freeze_cycles / 125e3, main_res.ns / 1e6, sm ? " (model)" : "");
	(void)goblindma_close(v);
	free(rbf);
	free(dp);
	return bad ? 1 : 0;
#undef PCHECK
}

/*
 * --role-script: replays a role window script (applications/av1/rtl/golden/
 * gen-chain.c, one "OP ADDR DATA" access per line, hex) on the active role:
 * W writes, R reads and compares, G writes and then polls role word 4
 * (STATUS) until bit 1 (done) is set. Role register accesses only; no DMA.
 */
static int role_script_cmd(const char *bdf, const char *path)
{
	FILE *f = fopen(path, "r");
	if (!f) { fprintf(stderr, "%s: %s\n", path, strerror(errno)); return 2; }
	struct goblindma *v = NULL;
	int r = goblindma_open_vfio(&v, bdf);
	if (r < 0) { fprintf(stderr, "open %s: %s\n", bdf, strerror(-r)); fclose(f); return 2; }
	if ((r = goblindma_attach(v)) < 0 || !goblindma_pr_present(v)) {
		fprintf(stderr, "attach: %s\n", r < 0 ? goblindma_error(v) : "image has no PR shell");
		(void)goblindma_close(v); fclose(f);
		return 4;
	}
	uint32_t id = goblindma_role_rd(v, 0);
	const char *lim = getenv("ROLE_SCRIPT_MAX_MISMATCHES");	/* mismatches printed, default 10 */
	unsigned maxbad = lim ? (unsigned)strtoul(lim, NULL, 0) : 10U;
	printf("role 0x%08x, script %s\n", id, path);
	char op;
	unsigned a, line = 0, reads = 0, writes = 0, blocks = 0, bad = 0;
	uint32_t d;
	uint64_t cyc = 0, cmax = 0;
	struct timespec t0, t1;
	clock_gettime(CLOCK_MONOTONIC, &t0);
	while (fscanf(f, " %c %x %x", &op, &a, &d) == 3) {
		line++;
		if (a >= GOBLINDMA_ROLE_WORDS || (op != 'W' && op != 'R' && op != 'G')) {
			fprintf(stderr, "line %u: bad access %c %x\n", line, op, a); bad++; break;
		}
		if (op == 'R') {
			/* TXQ gen-chain scripts contain the former version read.
			 * Require exactly VERSION 2; all other reads stay exact. */
			if (id == 0x54585131U && a == 1 && d == 1) d = 2;
			uint32_t got = goblindma_role_rd(v, a);
			reads++;
			if (got != d && ++bad <= maxbad)
				fprintf(stderr, "line %u block %u: read 0x%03x = 0x%08x, expected 0x%08x\n", line, blocks, a, got, d);
			continue;
		}
		if (goblindma_role_wr(v, a, d) < 0) { fprintf(stderr, "line %u: write failed\n", line); bad++; break; }
		writes++;
		if (op == 'G') {
			unsigned polls = 0;
			uint32_t st;
			while (!((st = goblindma_role_rd(v, 4)) & 2U) && ++polls < 1000000U) ;
			if (!(st & 2U) || st == 0xffffffffU) {
				fprintf(stderr, "line %u: block %u not done (STATUS 0x%08x)\n", line, blocks, st); bad++; break;
			}
			uint32_t c = goblindma_role_rd(v, 5);
			cyc += c;
			if (c > cmax) cmax = c;
			blocks++;
		}
	}
	clock_gettime(CLOCK_MONOTONIC, &t1);
	int eof = feof(f);
	fclose(f);
	(void)goblindma_close(v);
	double s = (double)(t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) / 1e9;
	if (!eof && !bad) { fprintf(stderr, "line %u: unreadable\n", line + 1); bad++; }
	if (bad || !blocks) {
		fprintf(stderr, "ROLE_SCRIPT_FAIL role=0x%08x lines=%u blocks=%u mismatches=%u\n", id, line, blocks, bad);
		return 1;
	}
	printf("ROLE_SCRIPT_PASS role=0x%08x blocks=%u reads=%u writes=%u core_cycles_mean=%.0f max=%llu host_s=%.3f\n",
	       id, blocks, reads, writes, (double)cyc / blocks, (unsigned long long)cmax, s);
	return 0;
}

#include "txq-ddr.h"

int main(int argc, char **argv)
{
    if (argc == 3 && !strcmp(argv[1], "--txq-ddr-check"))
        return txq_ddr_cmd(NULL, argv[2], 1);
    if ((argc == 4 || argc == 5) && !strcmp(argv[1], "--txq-ddr")) {
        unsigned long repeat = 1;
        if (argc == 5) {
            char *end; errno = 0; repeat = strtoul(argv[4], &end, 10);
            if (errno || *end || !repeat || repeat > 1000000) return 2;
        }
        return txq_ddr_cmd(argv[2], argv[3], (unsigned)repeat);
    }
	if (argc >= 2 && !strcmp(argv[1], "--no-prefetch")) {
		opt_no_prefetch = 1;
		argv[1] = argv[0];
		argv++;
		argc--;
	}
	if (argc == 2 && !strcmp(argv[1], "--selftest"))
		return selftest();
	if (argc == 3 && !strcmp(argv[1], "--inspect"))
		return inspect(argv[2]);
	if (argc >= 3 && argc <= 5 && !strcmp(argv[1], "--live"))
		return live(argv[2], argc >= 4 ? (uint32_t)strtoul(argv[3], NULL, 0) : 65536U,
			    argc == 5 ? (uint32_t)strtoul(argv[4], NULL, 0) : 4096U);
	if (argc >= 2 && argc <= 5 && !strcmp(argv[1], "--duplex-model"))
		return duplex(NULL, argc >= 3 ? (uint32_t)strtoul(argv[2], NULL, 0) : 262144U, 4096U,
			      argc >= 4 && !strcmp(argv[3], "same"), argc == 5 ? argv[4] : NULL);
	if (argc >= 3 && argc <= 7 && !strcmp(argv[1], "--duplex"))
		return duplex(argv[2], argc >= 4 ? (uint32_t)strtoul(argv[3], NULL, 0) : (16U << 20),
			      argc >= 5 ? (uint32_t)strtoul(argv[4], NULL, 0) : 4096U,
			      argc >= 6 && !strcmp(argv[5], "same"), argc == 7 ? argv[6] : NULL);
	if (argc >= 3 && argc <= 4 && !strcmp(argv[1], "--seq-live"))
		return seq_live(argv[2], argc == 4 ? (unsigned)strtoul(argv[3], NULL, 0) : 64U);
	if (argc >= 2 && argc <= 3 && !strcmp(argv[1], "--seq-model"))
		return seq_live(NULL, argc == 3 ? (unsigned)strtoul(argv[2], NULL, 0) : 64U);
	if (argc >= 4 && argc <= 5 && !strcmp(argv[1], "--soak"))
		return soak(argv[2], (unsigned)strtoul(argv[3], NULL, 0), argc == 5 ? strtoull(argv[4], NULL, 0) : (now_ns() | 1U));
	if (argc >= 3 && argc <= 4 && !strcmp(argv[1], "--soak-model"))
		return soak(NULL, (unsigned)strtoul(argv[2], NULL, 0), argc == 4 ? strtoull(argv[3], NULL, 0) : 0x50a4U);
	if (argc == 3 && !strcmp(argv[1], "--faults"))
		return faults(argv[2]);
	if (argc == 2 && !strcmp(argv[1], "--faults-model"))
		return faults(NULL);
	if ((argc == 3 || argc == 4) && !strcmp(argv[1], "--events"))
		return events(argv[2], argc == 4 ? (unsigned)strtoul(argv[3], NULL, 0) : 20U);
	if (argc == 2 && !strcmp(argv[1], "--events-model"))
		return events(NULL, 20U);
	if (argc == 4 && !strcmp(argv[1], "--pr-load-drain")) {
		pr_drain = 1;
		return pr_cmd(argv[2], argv[3], GOBLINDMA_ROLE_DDR_ID, 0U);
	}
	if ((argc == 3 || argc == 4) && !strcmp(argv[1], "--role-ddr-live"))
		return role_ddr_live(argv[2], argc == 4 ? (unsigned)strtoul(argv[3], NULL, 0) : 4U);
	if ((argc == 5 || argc == 6) && !strcmp(argv[1], "--role-ddr-test"))
		return role_ddr_cmd(argv[2], argv[3], argv[4], argc == 6 ? argv[5] : NULL);
	if (argc == 4 && !strcmp(argv[1], "--role-script"))
		return role_script_cmd(argv[2], argv[3]);
	if (argc >= 4 && argc <= 6 && !strcmp(argv[1], "--pr-load")) {
		if (argc == 6 && strcmp(argv[5], "double")) { fprintf(stderr, "--pr-load: last argument must be 'double'\n"); return 2; }
		return pr_cmd(argv[2], argv[3], argc >= 5 ? (uint32_t)strtoul(argv[4], NULL, 0) : 0U,
			      argc == 6 ? GOBLINDMA_PR_DOUBLE : 0U);
	}
	if (argc == 2 && !strcmp(argv[1], "--pr-model"))
		return pr_cmd(NULL, NULL, 0U, 0U);
	if (argc >= 3 && argc <= 4 && !strcmp(argv[1], "--reset-trial"))
		return reset_trial(argv[2], argc == 4 ? (unsigned)strtoul(argv[3], NULL, 0) : 60U);
	fprintf(stderr, "usage: %s [--no-prefetch] --selftest | --inspect BDF | --live BDF [BYTES [CHUNK]] | --duplex BDF [BYTES [CHUNK [same|other [v15|BATCH,IDLE|H2C,C2H,ROLE,IDLE]]]] | --reset-trial BDF [ROUNDS] | --seq-live BDF [ROUNDS] | --faults BDF | --events BDF [ROUNDS] | --soak BDF SECONDS [SEED] | --pr-load BDF RBF [ROLE_ID [double]] | --txq-ddr BDF DIR [REPEAT] | --txq-ddr-check DIR | --role-script BDF SCRIPT | --role-ddr-test BDF BASE_LINE LINES [check|read|write] | --role-ddr-live BDF [ROUNDS] | --pr-load-drain BDF ROLD_RBF\n", argv[0]);
	return 2;
}
