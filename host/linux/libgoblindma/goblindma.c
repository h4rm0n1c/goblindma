/*
 * libgoblindma: see goblindma.h and docs/GOBLINDMA_HOST.md.
 *
 * The ring discipline is the one the system bench's driver uses
 * (tests/goblindma/goblindma_engine_tb.sv): SQ_TAIL carries the tail index modulo the
 * ring size; the CQ is zeroed before use and the first pass expects phase 1,
 * flipping on every wrap; a reset sets the reset bit (which also zeroes the
 * channel's doorbells in hardware), re-initialises the CQ, then releases.
 */
#define _GNU_SOURCE
#include "goblindma.h"

#include <dirent.h>
#include <endian.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <linux/pci_regs.h>
#include <linux/vfio.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define PAGE 4096U
/* Buffers of at least HUGE bytes are aligned to it in both the process and the
 * IOVA space, so transparent huge pages let the IOMMU map them with 2 MiB
 * entries: one IOTLB entry per 2 MiB instead of per 4 KiB of card reads. */
#define HUGE (2U << 20)
#define MAX_BUFS 256U

/* Platform BAR0 (docs/CONTROL_ABI.md; as scripts/gen3-dma-roundtrip.c). */
#define P_MAGIC 0x50544143U /* "CATP" */
#define P_HEALTH 0x300U
#define P_HEALTH_APP_READY (1U << 9)
#define P_HEALTH_MEMORY_ENABLED (1U << 10)
#define P_HEALTH_FAILED (1U << 13)
#define P_MAP_PAGE 0x32cU
#define P_MAP_RESULT 0x330U
#define P_IMAGE_ID 0x020U
#define P_ALLOC_ID 0x340U
#define P_ALLOC_SUBMIT 0x344U
#define P_ALLOC_STATUS 0x348U
#define P_ALLOC_RESULT_ID 0x34cU
#define P_ALLOC_RESULT 0x350U
#define P_ALLOC_PAGE 0x354U
#define P_ALLOC_ACK 0x358U
#define P_ALLOC_REJECTED 0x35cU
#define P_ALLOC_MAGIC 0x414c4c4fU
#define P_EVENT_COUNT 0x30cU
#define P_EVENT_ACK 0x314U
#define P_EVENT_REJECTED 0x318U
#define P_EVENT_TEST 0x320U
#define P_EVENT_TEST_ACCEPTED 0x324U
#define P_EVENT_TEST_MAGIC 0x54534554U /* "TEST" */
#define P_EVENT_HEAD 0x400U

/* IOVAs: a bump allocator from 1 MiB that skips the x86 MSI window. */
#define IOVA_START 0x00100000ULL
#define IOVA_MSI_LO 0xfee00000ULL
#define IOVA_MSI_HI 0xff000000ULL

/* Waits. The register block's crossing to the engine takes well under 1 us;
 * a tag times out after 50 ms, so the engine is idle within that. */
#define RESET_ACK_TIMEOUT_US 250000U
#define IDLE_TIMEOUT_US 200000U

struct ledger { uint16_t cookie, flags; uint32_t len; };
struct chan {
	struct ledger *ledger;
	struct goblindma_aborted *aborted;
	unsigned aborted_count, aborted_capacity;
	struct goblindma_buf sq, cq;
	unsigned sq_size, cq_size; /* entries */
	unsigned tail;             /* host SQ tail */
	unsigned head;             /* card SQ head, from completion entries */
	unsigned cq_head, phase;
	int configured, stopped, msi;
	int fault_dirty;           /* goblindma_fault_write() changed a register */
};

struct goblindma {
	const struct goblindma_ops *ops;
	void *ctx;
	int dead, uncertain, attached, bme_on, dma_live;
	int line_weights_set;
	int line_policy_set; /* caller chose a 2.5 line policy; else start applies the default */
	int prefetch_off;    /* caller turned descriptor prefetch off */
	unsigned seq_mask;   /* Phase C sequencer input per channel (POLICY[17:16]) */
	int seq_tp;          /* sequencer ports driven by the BAR2 test producer (POLICY[20]) */
	/* card_uncertain: the card itself may still act (reset not acknowledged,
	 * invalid completion, ...). Only a failed unmap can be retried away;
	 * card uncertainty is never cleared by the library. */
	int card_uncertain;
	unsigned pcie_cap;
	uint32_t enables;
	uint64_t next_iova;
	struct chan ch[GOBLINDMA_CHANNELS];
	struct goblindma_buf bufs[MAX_BUFS];
	unsigned nbufs;
	int unmap_uncertain; uint64_t failed_unmap_iova;
	int eventfds[16]; unsigned irq_count;
	int event_vec;                       /* platform event MSI vector, -1 off */
	uint8_t card_pages[(1U << 20) / 8U];  /* pages this session handed out */
	/* Card page pool (see goblindma_set_page_pool): every page the allocator
	 * granted the DMA client since the FPGA was loaded, kept sorted. */
	char pool_path[PATH_MAX];
	int pool_loaded;
	uint32_t *pool, pool_n, pool_cap, pool_last_id;
	unsigned pool_reused, pool_fresh;
	char err[200];
};

static void fail(struct goblindma *v, const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(v->err, sizeof(v->err), fmt, ap);
	va_end(ap);
}

const char *goblindma_error(const struct goblindma *v) { return v->err; }
int goblindma_dead(const struct goblindma *v) { return v->dead; }
int goblindma_uncertain(const struct goblindma *v) { return v->uncertain; }

const char *goblindma_status_name(unsigned s)
{
	static const char *const names[] = {"ok", "descriptor invalid", "completion error",
					    "completion timeout", "DDR error", "starved"};
	return s < sizeof(names) / sizeof(names[0]) ? names[s] : "unknown";
}

/* ---------------- device access ---------------- */

/* Registers that may legitimately read all ones (counters and the credit
 * snapshot); any other all-ones read means the endpoint stopped answering. */
static int may_be_ones(int bar, uint32_t off)
{
	if (bar == 0)   /* the PR role window reads all ones with no active role */
		return off >= GOBLINDMA_ROLE_BASE;
	return bar == 2 && ((off >= GOBLINDMA_REG_EDGE_LO && off <= GOBLINDMA_REG_CREDITS2) ||
		(off >= GOBLINDMA_REG_DDR_LINES && off <= GOBLINDMA_REG_FASTPATH_STALL) ||
		(off >= GOBLINDMA_REG_ECC_CONTROL && off <= GOBLINDMA_REG_ECC_CONFIG));
}

static uint32_t rd(struct goblindma *v, int bar, uint32_t off)
{
	uint32_t size = bar ? v->ops->bar2_bytes : v->ops->bar0_bytes;
	if (v->dead || (off & 3U) || off >= size) {
		if (!v->dead)
			fail(v, "BAR%d+0x%x: access outside the 32-bit register rule", bar, off);
		v->dead = 1;
		return 0xffffffffU;
	}
	uint32_t value = v->ops->rd(v->ctx, bar, off);
	if (value == 0xffffffffU && !may_be_ones(bar, off)) {
		fail(v, "DEAD_ENDPOINT: BAR%d+0x%03x read all ones; device access stopped", bar, off);
		v->dead = 1;
	}
	return value;
}

static void wr(struct goblindma *v, int bar, uint32_t off, uint32_t value)
{
	uint32_t size = bar ? v->ops->bar2_bytes : v->ops->bar0_bytes;
	if (v->dead || (off & 3U) || off >= size) {
		v->dead = 1;
		return;
	}
	v->ops->wr(v->ctx, bar, off, value);
}

uint32_t goblindma_reg(struct goblindma *v, uint32_t off) { return rd(v, 2, off); }

static int ext_present(struct goblindma *v)
{
    return (rd(v, 2, GOBLINDMA_REG_FEATURES) & GOBLINDMA_FEATURE_EXT) &&
           rd(v, 2, GOBLINDMA_REG_EXT_ID) == GOBLINDMA_EXT_ID_VALUE && !v->dead;
}

int goblindma_set_line_policy(struct goblindma *v, unsigned enable, unsigned batch, unsigned idle)
{
    if (!v || !v->attached || v->dma_live || enable > 1 || batch < 1 || batch > 128 || idle > 255) return -EINVAL;
    if (!ext_present(v)) { fail(v, "image has no 2.5 extension"); return -ENOTSUP; }
    uint32_t rej = rd(v, 2, GOBLINDMA_REG_EXT_REJECTS);
    wr(v, 2, GOBLINDMA_REG_EXT_BATCH, batch);
    wr(v, 2, GOBLINDMA_REG_EXT_IDLE, idle);
    wr(v, 2, GOBLINDMA_REG_EXT_POLICY, enable);
    if (rd(v, 2, GOBLINDMA_REG_EXT_REJECTS) != rej || rd(v, 2, GOBLINDMA_REG_EXT_POLICY) != enable ||
        rd(v, 2, GOBLINDMA_REG_EXT_BATCH) != batch || rd(v, 2, GOBLINDMA_REG_EXT_IDLE) != idle) {
        fail(v, "line policy not taken (channels enabled or busy?)");
        return v->dead ? -EIO : -EBUSY;
    }
    v->line_policy_set = 1;
    return 0;
}

int goblindma_set_line_weights(struct goblindma *v, unsigned h2c, unsigned c2h, unsigned role)
{
    if (!v || !v->attached || v->dma_live || h2c < 1 || h2c > 128 ||
        c2h < 1 || c2h > 128 || role < 1 || role > 128) return -EINVAL;
    if (!ext_present(v) || !(rd(v, 2, GOBLINDMA_REG_EXT_CAPS) & GOBLINDMA_EXT_CAP_ROLE)) {
        fail(v, "image has no role lane"); return -ENOTSUP;
    }
    uint32_t rej = rd(v, 2, GOBLINDMA_REG_EXT_REJECTS);
    wr(v, 2, GOBLINDMA_REG_EXT_BATCH, h2c);
    wr(v, 2, GOBLINDMA_REG_C2H_BATCH, c2h);
    wr(v, 2, GOBLINDMA_REG_ROLE_BATCH, role);
    if (rd(v, 2, GOBLINDMA_REG_EXT_REJECTS) != rej ||
        rd(v, 2, GOBLINDMA_REG_EXT_BATCH) != h2c || rd(v, 2, GOBLINDMA_REG_C2H_BATCH) != c2h ||
        rd(v, 2, GOBLINDMA_REG_ROLE_BATCH) != role) {
        fail(v, "line weights not taken (channels enabled or busy?)");
        return v->dead ? -EIO : -EBUSY;
    }
    v->line_weights_set = 1;
    return 0;
}

int goblindma_arb_counters(struct goblindma *v, uint32_t out[GOBLINDMA_ARB_COUNTERS])
{
    if (!v || !v->attached || !out) return -EINVAL;
    if (!ext_present(v)) return -ENOTSUP;
    for (unsigned i = 0; i < GOBLINDMA_ARB_COUNTERS; i++) out[i] = rd(v, 2, GOBLINDMA_REG_EXT_ARB(i));
    return v->dead ? -EIO : 0;
}
static uint32_t ext_caps(struct goblindma *v)
{
    if (!ext_present(v) || rd(v, 2, GOBLINDMA_REG_EXT_VERSION) < 2U) return 0;
    return rd(v, 2, GOBLINDMA_REG_EXT_CAPS);
}
int goblindma_set_prefetch(struct goblindma *v, unsigned enable)
{
    if (!v || !v->attached || v->dma_live || enable > 1) return -EINVAL;
    if (enable && !(ext_caps(v) & GOBLINDMA_EXT_CAP_PREFETCH)) { fail(v, "image has no descriptor prefetch"); return -ENOTSUP; }
    v->prefetch_off = !enable;
    return 0;
}
/* Turn prefetch on for the configured channels (or off), and the sequencer
 * input as chosen, keeping the line policy bits. Only while the channels are
 * disabled. */
static int apply_prefetch(struct goblindma *v)
{
    if (!(ext_caps(v) & GOBLINDMA_EXT_CAP_PREFETCH)) return 0;
    uint32_t want = rd(v, 2, GOBLINDMA_REG_EXT_POLICY) & GOBLINDMA_POLICY_BATCH;
    if (!v->prefetch_off)
        for (int c = 0; c < GOBLINDMA_CHANNELS; c++) if (v->ch[c].configured) want |= GOBLINDMA_POLICY_PREFETCH(c);
    for (int c = 0; c < GOBLINDMA_CHANNELS; c++) if (v->seq_mask & (1U << c)) want |= GOBLINDMA_POLICY_SEQ(c);
    if (v->seq_tp) want |= GOBLINDMA_POLICY_TP;
    uint32_t rej = rd(v, 2, GOBLINDMA_REG_EXT_REJECTS);
    wr(v, 2, GOBLINDMA_REG_EXT_POLICY, want);
    if (rd(v, 2, GOBLINDMA_REG_EXT_POLICY) != want || rd(v, 2, GOBLINDMA_REG_EXT_REJECTS) != rej) {
        fail(v, "prefetch policy not taken");
        return v->dead ? -EIO : -EBUSY;
    }
    return 0;
}

/* Phase C sequencer input (EXT_CAP_SEQ, docs/GOBLINDMA_PHASE_C_DESIGN.md
 * section 5). Grants are written at once (the channel must be disabled:
 * before goblindma_start or after goblindma_stop); goblindma_set_seq is
 * applied by goblindma_start. */
int goblindma_seq_grant(struct goblindma *v, int ch, unsigned g, const struct goblindma_grant *gr)
{
    if (!v || !v->attached || ch < 0 || ch >= GOBLINDMA_CHANNELS || g >= GOBLINDMA_GRANTS) return -EINVAL;
    if (!(ext_caps(v) & GOBLINDMA_EXT_CAP_SEQ)) { fail(v, "image has no sequencer input"); return -ENOTSUP; }
    if (v->enables & GOBLINDMA_CTRL_ENABLE(ch)) return -EBUSY;
    if (gr && ((gr->host_base | gr->host_end | gr->card_base | gr->card_end) & 4095U || gr->card_end > (1ULL << 32) ||
               gr->host_end < gr->host_base || gr->card_end < gr->card_base)) return -EINVAL;
    uint32_t b = GOBLINDMA_REG_GRANT(ch, g), rej = rd(v, 2, GOBLINDMA_REG_EXT_REJECTS);
    wr(v, 2, b, 0);                                   /* invalid while it changes */
    if (gr) {
        wr(v, 2, b + 0x04U, gr->epoch);
        wr(v, 2, b + 0x08U, (uint32_t)gr->host_base); wr(v, 2, b + 0x0cU, (uint32_t)(gr->host_base >> 32));
        wr(v, 2, b + 0x10U, (uint32_t)gr->host_end); wr(v, 2, b + 0x14U, (uint32_t)(gr->host_end >> 32));
        wr(v, 2, b + 0x18U, (uint32_t)(gr->card_base >> 12)); wr(v, 2, b + 0x1cU, (uint32_t)(gr->card_end >> 12));
        wr(v, 2, b, 1U | (uint32_t)gr->context << 8);
    }
    if (rd(v, 2, GOBLINDMA_REG_EXT_REJECTS) != rej || rd(v, 2, b) != (gr ? 1U | (uint32_t)gr->context << 8 : 0U)) {
        fail(v, "grant %d/%u not taken", ch, g);
        return v->dead ? -EIO : -EBUSY;
    }
    return 0;
}
int goblindma_set_seq(struct goblindma *v, unsigned ch_mask, int test_producer)
{
    if (!v || !v->attached || v->dma_live || ch_mask > 3U) return -EINVAL;
    if (ch_mask && !(ext_caps(v) & GOBLINDMA_EXT_CAP_SEQ)) { fail(v, "image has no sequencer input"); return -ENOTSUP; }
    v->seq_mask = ch_mask;
    v->seq_tp = !!test_producer;
    return 0;
}
int goblindma_seq_status(struct goblindma *v, int ch, struct goblindma_seq_status *out)
{
    if (!v || !v->attached || !out || ch < 0 || ch >= GOBLINDMA_CHANNELS) return -EINVAL;
    if (!(ext_caps(v) & GOBLINDMA_EXT_CAP_SEQ)) return -ENOTSUP;
    uint32_t b = GOBLINDMA_REG_SEQ_STATUS(ch), w0 = rd(v, 2, b), w1 = rd(v, 2, b + 4U), w3 = rd(v, 2, b + 0x0cU);
    out->records = w0 & 0xffffU; out->refused = w0 >> 16;
    out->last_status = w1 & 7U; out->last_reason = (w1 >> 16) & 7U;
    out->last_bytes = rd(v, 2, b + 8U);
    out->last_context = (uint8_t)w3; out->last_source = (uint8_t)((w3 >> 16) & 3U);
    out->last_epoch = rd(v, 2, b + 0x10U); out->last_job = rd(v, 2, b + 0x14U); out->last_sequence = rd(v, 2, b + 0x18U);
    out->stop_source = (rd(v, 2, GOBLINDMA_REG_EXT_STOP(ch)) >> 19) & 1U;
    return v->dead ? -EIO : 0;
}
/* One offer from the BAR2 test producer; returns once the port took it
 * (0) or it was cancelled (-ECANCELED), or -ETIMEDOUT. */
int goblindma_tp_offer(struct goblindma *v, int ch, const struct goblindma_tp_desc *d)
{
    if (!v || !v->attached || !d || ch < 0 || ch >= GOBLINDMA_CHANNELS || d->grant >= GOBLINDMA_GRANTS || d->source > 3U) return -EINVAL;
    if (!(ext_caps(v) & GOBLINDMA_EXT_CAP_SEQ)) return -ENOTSUP;
    if (!v->seq_tp || !v->dma_live) return -EINVAL;
    uint32_t g0 = rd(v, 2, GOBLINDMA_REG_TP_GO);
    wr(v, 2, GOBLINDMA_REG_TP + 0x00U, (uint32_t)d->host); wr(v, 2, GOBLINDMA_REG_TP + 0x04U, (uint32_t)(d->host >> 32));
    wr(v, 2, GOBLINDMA_REG_TP + 0x08U, d->card); wr(v, 2, GOBLINDMA_REG_TP + 0x0cU, d->len);
    wr(v, 2, GOBLINDMA_REG_TP + 0x10U, d->flags | (uint32_t)d->cookie << 16);
    wr(v, 2, GOBLINDMA_REG_TP + 0x14U, d->context | d->grant << 8 | (uint32_t)ch << 12 | (uint32_t)d->source << 16);
    wr(v, 2, GOBLINDMA_REG_TP + 0x18U, d->epoch); wr(v, 2, GOBLINDMA_REG_TP + 0x1cU, d->job);
    wr(v, 2, GOBLINDMA_REG_TP + 0x20U, d->sequence);
    wr(v, 2, GOBLINDMA_REG_TP_GO, 0);
    for (unsigned i = 0; i < 100000U && !v->dead; i++) {
        uint32_t g = rd(v, 2, GOBLINDMA_REG_TP_GO);
        if (((g >> 8) & 0xffU) != ((g0 >> 8) & 0xffU)) return 0;
        if (((g >> 16) & 0xffU) != ((g0 >> 16) & 0xffU)) return -ECANCELED;
    }
    return v->dead ? -EIO : -ETIMEDOUT;
}
uint32_t goblindma_bar0(struct goblindma *v, uint32_t off) { return rd(v, 0, off); }

/* ---- partial reconfiguration shell (unpublished PR shell) ---- */
#define PR_CTRL   (GOBLINDMA_PR_BASE + 0x08U)
#define PR_STATUS (GOBLINDMA_PR_BASE + 0x0cU)
#define PR_DATA   (GOBLINDMA_PR_BASE + 0x10U)
#define PR_WORDS  (GOBLINDMA_PR_BASE + 0x14U)
#define PR_OPS    (GOBLINDMA_PR_BASE + 0x1cU)
#define PR_FREEZE (GOBLINDMA_PR_BASE + 0x20U)
#define PR_ST_CODE(s)  ((s) & 7U)
#define PR_ST_BUSY     (1U << 3)
#define PR_ST_ACTIVE   (1U << 6)
#define PR_ST_DOUBLE   (1U << 8)

int goblindma_pr_present(struct goblindma *v)
{
	return v->ops->bar0_bytes > PR_FREEZE && rd(v, 0, GOBLINDMA_PR_BASE) == GOBLINDMA_PR_MAGIC && !v->dead;
}
uint32_t goblindma_pr_status(struct goblindma *v) { return rd(v, 0, PR_STATUS); }

static uint64_t mono_ns(void)
{
	struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
	return (uint64_t)t.tv_sec * 1000000000ULL + (uint64_t)t.tv_nsec;
}

int goblindma_pr_load(struct goblindma *v, const void *rbf, size_t bytes, struct goblindma_pr_result *r)
{
	return goblindma_pr_load_ex(v, rbf, bytes, r, NULL, NULL);
}

int goblindma_pr_load_ex(struct goblindma *v, const void *rbf, size_t bytes, struct goblindma_pr_result *r,
			 int (*between)(void *arg, uint32_t sent), void *arg)
{
	return goblindma_pr_load_opts(v, rbf, bytes, 0U, r, between, arg);
}

static int pr_load_stream(struct goblindma *v, const void *rbf, size_t bytes, unsigned flags,
			   struct goblindma_pr_result *r, int (*between)(void *arg, uint32_t sent), void *arg)
{
	struct goblindma_pr_result tmp; if (!r) r = &tmp;
	memset(r, 0, sizeof(*r));
	if (!goblindma_pr_present(v)) return -ENOTSUP;
	if (!rbf || bytes == 0 || bytes > (256U << 20) || (flags & ~GOBLINDMA_PR_DOUBLE)) return -EINVAL;
	int dbl = !!(flags & GOBLINDMA_PR_DOUBLE);
	if (dbl && (rd(v, 0, GOBLINDMA_PR_VERSION) >> 16) < 3U) {
		fail(v, "PR: this shell (VERSION 0x%08x) has no double PR", rd(v, 0, GOBLINDMA_PR_VERSION));
		return -ENOTSUP;
	}
	uint32_t st = rd(v, 0, PR_STATUS);
	if (st & PR_ST_BUSY) return -EBUSY;
	uint32_t hold = rd(v, 0, PR_CTRL) & 1U;
	uint32_t timeouts0 = rd(v, 2, GOBLINDMA_REG_BAR0_TIMEOUTS);
	const uint8_t *b = rbf;
	uint32_t n = (uint32_t)((bytes + 3U) / 4U);
	uint64_t t0 = mono_ns();
	wr(v, 0, PR_CTRL, hold | 0x100U | (dbl ? 0x200U : 0U));   /* START [, double PR] */
	for (unsigned i = 0; i < 10000U; i++) {
		st = rd(v, 0, PR_STATUS);
		if (v->dead || (st & PR_ST_BUSY)) break;
	}
	if (v->dead) return -EIO;
	if (!(st & PR_ST_BUSY)) { fail(v, "PR: START not accepted (STATUS 0x%08x)", st); r->status = st; return -EIO; }
	for (uint32_t i = 0; i < n; i++) {
		uint32_t w = 0;
		for (unsigned k = 0; k < 4U; k++) {
			size_t at = (size_t)i * 4U + k;
			if (at < bytes) w |= (uint32_t)b[at] << (8U * k);
		}
		wr(v, 0, PR_DATA, w);
		r->sent++;
		/* A read every 256 words flushes the posted writes, paces the
		 * host below the loader's rate and stops early on an error. */
		if ((i & 255U) == 255U) {
			st = rd(v, 0, PR_STATUS);
			if (v->dead) return -EIO;
			if (!(st & PR_ST_BUSY)) break;
		}
		if (between && (i & 16383U) == 16383U && between(arg, r->sent)) {
			wr(v, 0, PR_CTRL, hold | 0x1000000U);   /* ABORT */
			/* busy until the shell has reset alt_pr in its own clock */
			for (unsigned k = 0; k < 10000U; k++) {
				st = rd(v, 0, PR_STATUS);
				if (v->dead || !(st & PR_ST_BUSY)) break;
			}
			r->status = st; r->words = rd(v, 0, PR_WORDS);
			fail(v, "PR: aborted by the caller after %u words", r->sent);
			return -ECANCELED;
		}
	}
	for (unsigned i = 0; i < 100000U; i++) {
		st = rd(v, 0, PR_STATUS);
		if (v->dead || !(st & PR_ST_BUSY)) break;
		v->ops->pause_us(v->ctx, 10);
	}
	r->status = st; r->words = rd(v, 0, PR_WORDS);
	r->ops = rd(v, 0, PR_OPS); r->freeze_cycles = rd(v, 0, PR_FREEZE);
	uint32_t timeouts1 = rd(v, 2, GOBLINDMA_REG_BAR0_TIMEOUTS);
	if (v->dead) return -EIO;
	if (st & PR_ST_BUSY) {
		fail(v, "PR: still busy after %u of %u words (STATUS 0x%08x)", r->words, n, st);
		return -ETIMEDOUT;
	}
	if (!!(st & PR_ST_DOUBLE) != dbl) {
		fail(v, "PR: shell reports double PR %u, asked %d (STATUS 0x%08x)", !!(st & PR_ST_DOUBLE), dbl, st);
		return -EIO;
	}
	if (PR_ST_CODE(st) != 5U) {
		fail(v, "PR: loader status %u after %u of %u words", PR_ST_CODE(st), r->words, n);
		return -EIO;
	}
	if (r->words != n || timeouts1 != timeouts0) {
		fail(v, "PR: %u of %u words accepted, BAR0 timeouts %u -> %u", r->words, n, timeouts0, timeouts1);
		return -EIO;
	}
	if (!hold) {
		for (unsigned i = 0; i < 10000U && !(st & PR_ST_ACTIVE); i++)
			st = rd(v, 0, PR_STATUS);
		r->status = st;
		if (!(st & PR_ST_ACTIVE)) { fail(v, "PR: role not active after a good load (STATUS 0x%08x)", st); return -EIO; }
	}
	r->ns = mono_ns() - t0;
	return 0;
}

/* A clock-capable base must never release an unclocked persona. */
int goblindma_pr_load_opts(struct goblindma *v, const void *rbf, size_t bytes, unsigned flags,
    struct goblindma_pr_result *r, int (*between)(void *, uint32_t), void *arg)
{
    if (r) memset(r, 0, sizeof(*r));
    if (goblindma_pr_present(v) && (rd(v, 0, GOBLINDMA_PR_VERSION) >> 16) >= 5U) {
        fail(v, "PR: persona frequency required by this base");
        return -EINVAL;
    }
    return pr_load_stream(v, rbf, bytes, flags, r, between, arg);
}

int goblindma_role_clock_manifest(const char *path, unsigned *mhz)
{
    if (!path || !mhz) return -EINVAL;
    FILE *f = fopen(path, "r");
    if (!f) return -errno;
    char line[512]; unsigned found = 0, value = 0;
    int result = 0;
    while (fgets(line, sizeof(line), f)) {
        if (!strchr(line, '\n') && !feof(f)) { result = -EINVAL; break; }
        if (!strncmp(line, "role_clock_mhz", 14)) {
            size_t spaces = strspn(line + 14, " \t");
            char *number = line + 14 + spaces, *end = NULL;
            if (found++ || !spaces || *number < '0' || *number > '9') { result = -EINVAL; break; }
            errno = 0;
            unsigned long x = strtoul(number, &end, 10);
            if (errno || x < 150UL || x > 400UL || x % 5UL ||
                end[strspn(end, " \t\r\n")] != '\0') { result = -EINVAL; break; }
            value = (unsigned)x;
        }
    }
    if (ferror(f)) result = -EIO;
    fclose(f);
    if (!result && !found) result = -ENOENT;
    if (!result) *mhz = value;
    return result;
}

int goblindma_role_clock_set(struct goblindma *v, unsigned mhz)
{
    if (!goblindma_pr_present(v) || (rd(v, 0, GOBLINDMA_PR_VERSION) >> 16) < 5U) return -ENOTSUP;
    if (mhz < 150U || mhz > 400U || mhz % 5U) return -EINVAL;
    if (!(rd(v, 0, PR_CTRL) & 1U)) return -EBUSY;
    unsigned i;
    uint32_t st = 0;
    for (i=0; i<10000U; i++) {
        st = rd(v, 0, GOBLINDMA_PR_ROLE_CLK_STATUS);
        if (v->dead) return -EIO;
        if ((st & 10U) == 8U) break;
        v->ops->pause_us(v->ctx, 10);
    }
    if ((st & 10U) != 8U) return -ETIMEDOUT;
    wr(v, 0, GOBLINDMA_PR_ROLE_CLK_CFG, mhz);
    wr(v, 0, GOBLINDMA_PR_ROLE_CLK_CTRL, 3U);
    for (i=0; i<10000U; i++) {
        st = rd(v, 0, GOBLINDMA_PR_ROLE_CLK_STATUS);
        if (v->dead || (st & 4U)) return -EIO;
        if ((st & 19U) == 17U) break; /* locked, !busy, full-window measurement */
        v->ops->pause_us(v->ctx, 10);
    }
    if ((st & 19U) != 17U) return -ETIMEDOUT;
    uint32_t measured = st >> 12, expected = mhz * 1000U;
    uint32_t difference = measured > expected ? measured-expected : expected-measured;
    if (difference * 100U > expected) { fail(v, "PR: clock %u kHz, expected %u", measured, expected); return -ERANGE; }
    return 0;
}

int goblindma_pr_load_clock(struct goblindma *v, const void *rbf, size_t bytes,
    unsigned flags, unsigned mhz, struct goblindma_pr_result *r,
    int (*between)(void *, uint32_t), void *arg)
{
    if (r) memset(r, 0, sizeof(*r));
    if (!goblindma_pr_present(v)) return -ENOTSUP;
    if ((rd(v, 0, GOBLINDMA_PR_VERSION) >> 16) < 5U)
        return pr_load_stream(v, rbf, bytes, flags, r, between, arg);
    if (mhz < 150U || mhz > 400U || mhz % 5U) {
        fail(v, "PR: missing or invalid role_clock_mhz (150..400, step 5)"); return -EINVAL;
    }
    if (!rbf || !bytes || bytes > (256U << 20) || (flags & ~GOBLINDMA_PR_DOUBLE)) return -EINVAL;
    if (rd(v, 0, PR_STATUS) & PR_ST_BUSY) return -EBUSY;
    uint32_t hold = rd(v, 0, PR_CTRL) & 1U;
    int rc = goblindma_role_hold(v, 1);
    if (rc) return rc;
    rc = pr_load_stream(v, rbf, bytes, flags, r, between, arg);
    if (!rc) rc = goblindma_role_clock_set(v, mhz);
    if (!rc && !hold) rc = goblindma_role_hold(v, 0);
    if (!rc && r) r->status = rd(v, 0, PR_STATUS);
    return rc;
}

int goblindma_pr_abort(struct goblindma *v)
{
	if (!goblindma_pr_present(v)) return -ENOTSUP;
	uint32_t st = 0;
	wr(v, 0, PR_CTRL, (rd(v, 0, PR_CTRL) & 1U) | 0x1000000U);
	for (unsigned k = 0; k < 10000U; k++) {
		st = rd(v, 0, PR_STATUS);
		if (v->dead || !(st & PR_ST_BUSY)) break;
	}
	if (v->dead) return -EIO;
	if (st & PR_ST_BUSY) { fail(v, "PR: still busy after ABORT (STATUS 0x%08x)", st); return -ETIMEDOUT; }
	return 0;
}

int goblindma_role_hold(struct goblindma *v, int hold)
{
	if (!goblindma_pr_present(v)) return -ENOTSUP;
	uint32_t st = rd(v, 0, PR_STATUS);
	if (st & PR_ST_BUSY) return -EBUSY;
	wr(v, 0, PR_CTRL, hold ? 1U : 0U);
	if (!hold && !(st & (1U << 5))) return -ENOENT;   /* no valid role to release */
	for (unsigned i = 0; i < 10000U; i++) {
		st = rd(v, 0, PR_STATUS);
		if (v->dead) return -EIO;
		if (!!(st & PR_ST_ACTIVE) == !hold) return 0;
	}
	return -ETIMEDOUT;
}

uint32_t goblindma_role_rd(struct goblindma *v, unsigned word)
{
	if (word >= GOBLINDMA_ROLE_WORDS) return 0xffffffffU;
	return rd(v, 0, GOBLINDMA_ROLE_BASE + 4U * word);
}

int goblindma_role_wr(struct goblindma *v, unsigned word, uint32_t value)
{
	if (word >= GOBLINDMA_ROLE_WORDS) return -EINVAL;
	wr(v, 0, GOBLINDMA_ROLE_BASE + 4U * word, value);
	return v->dead ? -EIO : 0;
}

static int cfg_read16(struct goblindma *v, uint32_t off, uint16_t *out)
{
	uint16_t le;
	if (v->ops->cfg_read(v->ctx, off, &le, 2) < 0)
		return -1;
	*out = le16toh(le);
	return *out == 0xffffU ? -1 : 0;
}

static int cfg_write16(struct goblindma *v, uint32_t off, uint16_t value)
{
	uint16_t le = htole16(value);
	return v->ops->cfg_write(v->ctx, off, &le, 2);
}

static int find_pcie_cap(struct goblindma *v)
{
	uint16_t status;
	uint8_t pos = 0;
	if (cfg_read16(v, PCI_STATUS, &status) < 0 || !(status & PCI_STATUS_CAP_LIST) ||
	    v->ops->cfg_read(v->ctx, PCI_CAPABILITY_LIST, &pos, 1) < 0)
		return -1;
	for (unsigned guard = 0; pos >= 0x40 && guard < 48; ++guard) {
		uint8_t id = 0, next = 0;
		if (v->ops->cfg_read(v->ctx, pos, &id, 1) < 0 ||
		    v->ops->cfg_read(v->ctx, pos + 1U, &next, 1) < 0)
			return -1;
		if (id == PCI_CAP_ID_EXP) {
			v->pcie_cap = pos;
			return 0;
		}
		pos = next & 0xfcU;
	}
	return -1;
}

static int bme_set(struct goblindma *v, int on)
{
	uint16_t cmd;
	if (cfg_read16(v, PCI_COMMAND, &cmd) < 0)
		return -1;
	uint16_t want = on ? (cmd | PCI_COMMAND_MASTER) : (cmd & ~PCI_COMMAND_MASTER);
	if (want != cmd && cfg_write16(v, PCI_COMMAND, want) < 0)
		return -1;
	if (cfg_read16(v, PCI_COMMAND, &cmd) < 0)
		return -1;
	return !!(cmd & PCI_COMMAND_MASTER) == !!on ? 0 : -1;
}

static int transactions_pending(struct goblindma *v)
{
	uint16_t devsta;
	if (!v->pcie_cap || cfg_read16(v, v->pcie_cap + PCI_EXP_DEVSTA, &devsta) < 0)
		return -1;
	return (devsta & PCI_EXP_DEVSTA_TRPND) ? 1 : 0;
}

/* ---------------- open / attach ---------------- */

int goblindma_open_ops(struct goblindma **out, const struct goblindma_ops *ops, void *ctx)
{
	struct goblindma *v = calloc(1, sizeof(*v));
	if (!v)
		return -ENOMEM;
	v->ops = ops;
	v->ctx = ctx;
	v->next_iova = IOVA_START;
	v->event_vec = -1;
	for (int c = 0; c < GOBLINDMA_CHANNELS; ++c)
		v->ch[c].msi = -1;
	*out = v;
	return 0;
}

static int platform_health_usable(struct goblindma *v)
{
	uint32_t h = rd(v, 0, P_HEALTH);
	return !v->dead && (h & (P_HEALTH_APP_READY | P_HEALTH_MEMORY_ENABLED)) ==
				   (P_HEALTH_APP_READY | P_HEALTH_MEMORY_ENABLED) &&
	       !(h & P_HEALTH_FAILED);
}

int goblindma_attach(struct goblindma *v)
{
	uint32_t id = rd(v, 2, GOBLINDMA_REG_ID), version = rd(v, 2, GOBLINDMA_REG_VERSION),
		 caps = rd(v, 2, GOBLINDMA_REG_CAPS), features = rd(v, 2, GOBLINDMA_REG_FEATURES);
	if (v->dead)
		return -EIO;
	if (id != GOBLINDMA_ID_VALUE || GOBLINDMA_VERSION_MAJOR(version) != 1 ||
	    GOBLINDMA_VERSION_MINOR(version) < 5 || (caps & 0xfU) != 2U ||
	    (features & GOBLINDMA_FEATURE_REQUIRED) != GOBLINDMA_FEATURE_REQUIRED) {
		fail(v, "incompatible DMA image: ID 0x%08x VERSION 0x%08x CAPS 0x%08x FEATURES 0x%08x", id, version, caps, features);
		return -ENODEV;
	}
	uint32_t magic = rd(v, 0, 0x000U), abi = rd(v, 0, 0x004U);
	if (v->dead)
		return -EIO;
	if (magic != P_MAGIC || (abi != 7U && abi != 8U)) {
		fail(v, "platform BAR0 header 0x%08x ABI %u not recognised", magic, abi);
		return -ENODEV;
	}
	if (find_pcie_cap(v) < 0) {
		fail(v, "no PCI Express capability in config space");
		return -EIO;
	}
	if (!platform_health_usable(v)) {
		fail(v, "platform health 0x%08x: DDR not ready for applications",
		     v->dead ? 0xffffffffU : rd(v, 0, P_HEALTH));
		return v->dead ? -EIO : -EAGAIN;
	}
	/* A crashed earlier owner may have left the event MSI on. */
	if (features & GOBLINDMA_FEATURE_EVENT_MSI) {
		wr(v, 2, GOBLINDMA_REG_EVENT_MSI, 0);
		(void)rd(v, 2, GOBLINDMA_REG_EVENT_MSI);
	}
	v->event_vec = -1;
	v->attached = 1;
	return 0;
}

/* ---------------- host memory ---------------- */

static uint64_t take_iova(struct goblindma *v, size_t len, size_t align)
{
	uint64_t a = (v->next_iova + align - 1U) & ~(uint64_t)(align - 1U);
	if (a < IOVA_MSI_HI && a + len > IOVA_MSI_LO)
		a = IOVA_MSI_HI;
	v->next_iova = a + len;
	return a;
}

int goblindma_buf_alloc(struct goblindma *v, size_t len, unsigned dir, struct goblindma_buf *out)
{
	if (!v || !out || !len || !dir || dir > 3 || v->nbufs == MAX_BUFS)
		return -EINVAL;
	size_t align = len >= HUGE ? HUGE : PAGE;
	if (len > SIZE_MAX - (align - 1U))
		return -EOVERFLOW;
	len = (len + align - 1U) & ~(size_t)(align - 1U);
	void *va = NULL;
	if (posix_memalign(&va, align, len))
		return -ENOMEM;
	if (align == HUGE)
		(void)madvise(va, len, MADV_HUGEPAGE); /* advisory: 4 KiB pages still work */
	memset(va, 0, len);
	if (mlock(va, len) < 0) {
		int e = -errno;
		free(va);
		fail(v, "mlock %zu bytes failed (raise RLIMIT_MEMLOCK)", len);
		return e;
	}
	uint64_t iova = take_iova(v, len, align);
	if (v->ops->dma_map(v->ctx, va, iova, len, dir) < 0) {
		munlock(va, len);
		free(va);
		fail(v, "IOMMU map of %zu bytes at IOVA 0x%llx failed", len, (unsigned long long)iova);
		return -EIO;
	}
	*out = (struct goblindma_buf){.va = va, .iova = iova, .len = len, .dir = dir};
	v->bufs[v->nbufs++] = *out;
	return 0;
}

static int drained(const struct goblindma *v)
{
	for (int c = 0; c < GOBLINDMA_CHANNELS; ++c)
		if (v->ch[c].configured && (v->ch[c].tail != v->ch[c].head || v->ch[c].stopped))
			return 0;
	return 1;
}

static int release(struct goblindma *v, unsigned i)
{
	struct goblindma_buf b = v->bufs[i];
	if (v->ops->dma_unmap(v->ctx, b.iova, b.len) < 0) {
		v->uncertain = v->unmap_uncertain = 1; v->failed_unmap_iova = b.iova;
		fail(v, "IOMMU unmap failed; mapping retained");
		return -EIO;
	}
	munlock(b.va, b.len);
	free(b.va);
	v->bufs[i] = v->bufs[--v->nbufs];
	return 0;
}

int goblindma_buf_free(struct goblindma *v, struct goblindma_buf *b)
{
	if (v->card_uncertain || (v->unmap_uncertain && v->failed_unmap_iova != b->iova) || (v->dma_live && !drained(v))) {
		fail(v, "buffer at IOVA 0x%llx may still be referenced by the card",
		     (unsigned long long)b->iova);
		return -EBUSY;
	}
	for (unsigned i = 0; i < v->nbufs; ++i)
		if (v->bufs[i].iova == b->iova && v->bufs[i].va == b->va) {
			if (release(v, i) < 0) return -EIO;
			if (v->unmap_uncertain && v->failed_unmap_iova == b->iova) v->unmap_uncertain = 0;
			v->uncertain = v->card_uncertain || v->unmap_uncertain;
			memset(b, 0, sizeof(*b));
			return 0;
		}
	return -EINVAL;
}

static int host_range_mapped(const struct goblindma *v, uint64_t iova, uint32_t len, unsigned dir)
{
	for (unsigned i = 0; i < v->nbufs; ++i)
		if ((v->bufs[i].dir & dir) == dir && iova >= v->bufs[i].iova && iova - v->bufs[i].iova <= v->bufs[i].len &&
		    len <= v->bufs[i].len - (iova - v->bufs[i].iova))
			return 1;
	return 0;
}

/* ---------------- card memory ---------------- */

static int alloc_one(struct goblindma *v, uint32_t *page)
{
	uint32_t status = rd(v, 0, P_ALLOC_STATUS), rejected = rd(v, 0, P_ALLOC_REJECTED),
		 previous = rd(v, 0, P_ALLOC_RESULT_ID);
	if (v->dead || !(status & 1U) || (status & 0x1cU))
		return -EIO;
	uint32_t request = previous + 1U;
	wr(v, 0, P_ALLOC_ID, request);
	(void)rd(v, 0, P_ALLOC_STATUS);
	wr(v, 0, P_ALLOC_SUBMIT, P_ALLOC_MAGIC);
	for (unsigned i = 0; i < 5000 && !v->dead; ++i) {
		status = rd(v, 0, P_ALLOC_STATUS);
		if (status & (1U << 4))
			break;
		v->ops->pause_us(v->ctx, 1000);
	}
	if (v->dead || !(status & (1U << 4)) || rd(v, 0, P_ALLOC_RESULT_ID) != request)
		return -EIO;
	uint32_t result = rd(v, 0, P_ALLOC_RESULT) & 3U;
	int page_valid = (status & 2U) != 0;
	*page = rd(v, 0, P_ALLOC_PAGE) & 0xfffffU;
	wr(v, 0, P_ALLOC_ACK, request);
	status = rd(v, 0, P_ALLOC_STATUS);
	if (v->dead || rd(v, 0, P_ALLOC_REJECTED) != rejected || (status & 0x1cU) ||
	    (status & (1U << 4)) || result != 0 || !page_valid)
		return result ? -ENOSPC : -EIO;
	/* The bad-page map must report the granted page healthy. */
	wr(v, 0, P_MAP_PAGE, *page);
	return (rd(v, 0, P_MAP_RESULT) & 3U) == 0 && !v->dead ? 0 : -EIO;
}

/* ---- card page pool ----
 * The platform allocator has no free (CONTROL_ABI 0.6/0.7): a granted page
 * stays with the DMA client until the FPGA is reloaded. One process at a time
 * holds the VFIO group, so pages granted to an earlier session are ours to
 * reuse. The pool file records them with the allocator's last request ID and
 * the image ID; a reload resets the allocator's ID, which discards the pool.
 * Format: "goblindma-pages 1 image=%08x last=%u count=%u" then one page per line. */
int goblindma_set_page_pool(struct goblindma *v, const char *path)
{
	if (!v || v->pool_loaded || (path && strlen(path) >= sizeof(v->pool_path)))
		return -EINVAL;
	snprintf(v->pool_path, sizeof(v->pool_path), "%s", path ? path : "");
	return 0;
}

static int cmp_u32(const void *a, const void *b)
{
	uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
	return x < y ? -1 : x > y;
}

static int pool_add(struct goblindma *v, uint32_t page)
{
	if (v->pool_n == v->pool_cap) {
		uint32_t cap = v->pool_cap ? v->pool_cap * 2U : 256U;
		uint32_t *p = realloc(v->pool, cap * sizeof(*p));
		if (!p) return -ENOMEM;
		v->pool = p; v->pool_cap = cap;
	}
	v->pool[v->pool_n++] = page;
	return 0;
}

static void pool_load(struct goblindma *v)
{
	v->pool_loaded = 1;
	if (!v->pool_path[0]) return;
	FILE *f = fopen(v->pool_path, "r");
	if (!f) return;
	unsigned image, last, count, page, ok = 1;
	if (fscanf(f, "goblindma-pages 1 image=%x last=%u count=%u", &image, &last, &count) != 3 || count > (1U << 20))
		ok = 0;
	/* the same load of the same image: the allocator still holds our last ID */
	if (ok && (image != rd(v, 0, P_IMAGE_ID) || last != rd(v, 0, P_ALLOC_RESULT_ID) || v->dead))
		ok = 0;
	for (unsigned i = 0; ok && i < count; i++)
		if (fscanf(f, "%u", &page) != 1 || page >= (1U << 20) || pool_add(v, page) < 0)
			ok = 0;
	fclose(f);
	if (!ok) { v->pool_n = 0; return; }
	v->pool_last_id = last;
	qsort(v->pool, v->pool_n, sizeof(*v->pool), cmp_u32);
}

static int pool_save(struct goblindma *v)
{
	if (!v->pool_path[0]) return 0;
	char tmp[PATH_MAX + 8];
	snprintf(tmp, sizeof(tmp), "%s.tmp", v->pool_path);
	int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
	FILE *f = fd < 0 ? NULL : fdopen(fd, "w");
	if (!f) { if (fd >= 0) close(fd); return -errno; }
	fprintf(f, "goblindma-pages 1 image=%08x last=%u count=%u\n", rd(v, 0, P_IMAGE_ID), v->pool_last_id, v->pool_n);
	for (uint32_t i = 0; i < v->pool_n; i++) fprintf(f, "%u\n", v->pool[i]);
	int bad = fflush(f) != 0 || fsync(fileno(f)) != 0;
	if (fclose(f) != 0 || bad || rename(tmp, v->pool_path) != 0) { unlink(tmp); return -EIO; }
	return 0;
}

/* The lowest pooled page not yet handed out in this session that the bad-page
 * map still reports healthy (retired pages are skipped, never reused). */
static int pool_take(struct goblindma *v, uint32_t *page)
{
	for (uint32_t i = 0; i < v->pool_n; i++) {
		uint32_t p = v->pool[i];
		if (v->card_pages[p / 8U] & (1U << (p % 8U))) continue;
		wr(v, 0, P_MAP_PAGE, p);
		if ((rd(v, 0, P_MAP_RESULT) & 3U) != 0 || v->dead) continue;
		*page = p;
		return 0;
	}
	return -ENOENT;
}

int goblindma_card_alloc(struct goblindma *v, uint32_t *pages, unsigned n, int *contiguous)
{
	if (!v->attached || (!pages && n))
		return -EINVAL;
	if (!v->pool_loaded)
		pool_load(v);
	int contig = 1, fresh = 0;
	for (unsigned i = 0; i < n; ++i) {
		int r = pool_take(v, &pages[i]);
		if (r == 0) {
			v->pool_reused++;
		} else {
			if ((r = alloc_one(v, &pages[i])) < 0) {
				if (fresh) (void)pool_save(v);
				fail(v, "card page allocation %u of %u failed (%d)", i + 1, n, r);
				return r;
			}
			v->pool_last_id = rd(v, 0, P_ALLOC_RESULT_ID);
			if (pool_add(v, pages[i]) < 0) return -ENOMEM;
			v->pool_fresh++;
			fresh = 1;
		}
		if (i && pages[i] != pages[i - 1] + 1U)
			contig = 0;
		v->card_pages[pages[i] / 8U] |= (uint8_t)(1U << (pages[i] % 8U));
	}
	if (fresh) {
		qsort(v->pool, v->pool_n, sizeof(*v->pool), cmp_u32);
		if (pool_save(v) < 0)
			fprintf(stderr, "goblindma: page pool %s not saved; its pages are lost to later sessions\n", v->pool_path);
	}
	if (contiguous)
		*contiguous = contig;
	return 0;
}

void goblindma_page_pool_stats(const struct goblindma *v, unsigned *reused, unsigned *fresh, unsigned *pooled)
{
	if (reused) *reused = v ? v->pool_reused : 0;
	if (fresh) *fresh = v ? v->pool_fresh : 0;
	if (pooled) *pooled = v ? v->pool_n : 0;
}

/* Highest page granted to the DMA client since the FPGA was loaded, as far
 * as the pool knows (-1 when none). Pages above it are not the DMA's. */
long goblindma_page_pool_top(const struct goblindma *v)
{
	return v && v->pool_n ? (long)v->pool[v->pool_n - 1U] : -1L;
}

/* ---------------- channels ---------------- */

static void zero_cq(struct chan *c)
{
	memset(c->cq.va, 0, c->cq.len);
	__atomic_thread_fence(__ATOMIC_SEQ_CST);
}

static void reset_ring_state(struct chan *c)
{
	zero_cq(c);
	c->tail = c->head = c->cq_head = 0;
	c->phase = 1;
	c->stopped = 0;
}

int goblindma_channel_setup(struct goblindma *v, int ch, unsigned sq_log2, unsigned cq_log2, int msi_vector)
{
	if (!v->attached || ch < 0 || ch >= GOBLINDMA_CHANNELS || sq_log2 < 1 || sq_log2 > 15 ||
	    cq_log2 < 1 || cq_log2 > 15 || msi_vector < -1 || (msi_vector >= 0 && ((unsigned)msi_vector >= GOBLINDMA_FEATURE_MSI_VECTORS(rd(v, 2, GOBLINDMA_REG_FEATURES)) || msi_vector == v->event_vec)) || (v->enables & GOBLINDMA_CTRL_ENABLE(ch)))
		return -EINVAL;
	struct chan *c = &v->ch[ch];
	if (c->configured && (c->tail != c->head || c->aborted_count)) return -EBUSY;
	if (!c->configured) {
		int r = goblindma_buf_alloc(v, (size_t)GOBLINDMA_DESC_BYTES << sq_log2, GOBLINDMA_DEV_READ, &c->sq);
		if (r < 0)
			return r;
		if ((r = goblindma_buf_alloc(v, (size_t)GOBLINDMA_CQE_BYTES << cq_log2, GOBLINDMA_DEV_WRITE, &c->cq)) < 0)
			return r;
	} else if (((size_t)GOBLINDMA_DESC_BYTES << sq_log2) > c->sq.len ||
		   ((size_t)GOBLINDMA_CQE_BYTES << cq_log2) > c->cq.len) {
		return -EINVAL; /* rings are sized once */
	}
	if (c->ledger && c->tail != c->head) return -EBUSY;
	free(c->ledger); c->ledger = calloc(1U << sq_log2, sizeof(*c->ledger));
	if (!c->ledger) return -ENOMEM;
	c->sq_size = 1U << sq_log2;
	c->cq_size = 1U << cq_log2;
	c->msi = msi_vector;
	reset_ring_state(c);
	c->configured = 1;
	return 0;
}

static int program_rings(struct goblindma *v, int ch)
{
	struct chan *c = &v->ch[ch];
	unsigned sq_log2 = 0, cq_log2 = 0;
	while ((1U << sq_log2) < c->sq_size) ++sq_log2;
	while ((1U << cq_log2) < c->cq_size) ++cq_log2;
	const uint32_t msi = c->msi < 0 ? 0U : (0x100U | (uint32_t)c->msi);
	const struct { uint32_t off, value, mask; } regs[] = {
		{GOBLINDMA_CH_SQ_BASE_LO, (uint32_t)c->sq.iova, 0xffffffffU},
		{GOBLINDMA_CH_SQ_BASE_HI, (uint32_t)(c->sq.iova >> 32), 0xffffffffU},
		{GOBLINDMA_CH_SQ_SIZE, sq_log2, 0xfU},
		{GOBLINDMA_CH_CQ_BASE_LO, (uint32_t)c->cq.iova, 0xffffffffU},
		{GOBLINDMA_CH_CQ_BASE_HI, (uint32_t)(c->cq.iova >> 32), 0xffffffffU},
		{GOBLINDMA_CH_CQ_SIZE, cq_log2, 0xfU},
		{GOBLINDMA_CH_MSI, msi, 0x11fU},
	};
	for (unsigned i = 0; i < sizeof(regs) / sizeof(regs[0]); ++i)
		wr(v, 2, GOBLINDMA_REG_CH(ch, regs[i].off), regs[i].value);
	for (unsigned i = 0; i < sizeof(regs) / sizeof(regs[0]); ++i) {
		uint32_t got = rd(v, 2, GOBLINDMA_REG_CH(ch, regs[i].off)) & regs[i].mask;
		if (v->dead)
			return -EIO;
		if (got != regs[i].value) {
			fail(v, "channel %d register +0x%02x read back 0x%08x, wrote 0x%08x", ch,
			     regs[i].off, got, regs[i].value);
			return -EIO;
		}
	}
	return 0;
}

static int reset_request(struct goblindma *v, int ch)
{
    uint32_t before = rd(v, 2, GOBLINDMA_REG_RESET_STATUS);
    uint32_t bit = ch < 0 ? GOBLINDMA_CTRL_ENGINE_RESET : GOBLINDMA_CTRL_RESET(ch);
    uint32_t enabled = ch < 0 ? 0 : (v->enables & ~GOBLINDMA_CTRL_ENABLE(ch));
    wr(v, 2, GOBLINDMA_REG_CTRL, enabled | bit);
    for (unsigned t = 0; t <= RESET_ACK_TIMEOUT_US && !v->dead; t += 100) {
        uint32_t now = rd(v, 2, GOBLINDMA_REG_RESET_STATUS);
        unsigned old = ch < 0 ? GOBLINDMA_RESET_ENGINE_GEN(before) : GOBLINDMA_RESET_CHANNEL_GEN(before, ch);
        unsigned gen = ch < 0 ? GOBLINDMA_RESET_ENGINE_GEN(now) : GOBLINDMA_RESET_CHANNEL_GEN(now, ch);
        if (gen != old) {
            wr(v, 2, GOBLINDMA_REG_CTRL, enabled);
            return v->dead ? -EIO : 0;
        }
        v->ops->pause_us(v->ctx, 100);
    }
    v->uncertain = v->card_uncertain = 1;
    fail(v, "reset acknowledgement timed out; mappings retained");
    return v->dead ? -EIO : -ETIMEDOUT;
}
/* Every SQ entry without a completion entry becomes aborted, oldest first.
 * With the stop record, [head, issued_end) had started (partial). */
static int abort_ring(struct goblindma *v, int ch)
{
    struct chan *c = &v->ch[ch];
    unsigned n = (c->tail - c->head) & (c->sq_size - 1U);
    unsigned started = 0;
    if (n && (ext_caps(v) & GOBLINDMA_EXT_CAP_STOPREC)) {
        uint32_t w0 = rd(v, 2, GOBLINDMA_REG_EXT_STOP(ch)), w1 = rd(v, 2, GOBLINDMA_REG_EXT_STOP(ch) + 4),
                 w2 = rd(v, 2, GOBLINDMA_REG_EXT_STOP(ch) + 8);
        if (GOBLINDMA_STOP_VALID(w0)) {
            if (GOBLINDMA_STOP_RETIRED(w1) != c->head) {
                /* the card retired entries the host has not polled, or the
                 * record is not about this ring: classify nothing as safe */
                started = n;
            } else {
                started = (GOBLINDMA_STOP_ISSUED_END(w2) - c->head) & (c->sq_size - 1U);
                if (started > n) started = n;
            }
        }
    }
    if (n > UINT_MAX - c->aborted_count) return -ENOMEM;
    unsigned total = c->aborted_count + n;
    if (total > c->aborted_capacity) {
        struct goblindma_aborted *p = realloc(c->aborted, total * sizeof(*p));
        if (!p) return -ENOMEM;
        c->aborted = p; c->aborted_capacity = total;
    }
    for (unsigned i = 0; c->head != c->tail; i++) {
        c->aborted[c->aborted_count].cookie = c->ledger[c->head].cookie;
        c->aborted[c->aborted_count++].partial = i < started;
        c->head = (c->head + 1U) & (c->sq_size - 1U);
    }
    reset_ring_state(c);
    return 0;
}
int goblindma_start(struct goblindma *v)
{
    if (!v || !v->attached || v->uncertain || v->dead || v->dma_live) return -EINVAL;
    if (!platform_health_usable(v)) return v->dead ? -EIO : -EAGAIN;
    int r = goblindma_engine_reset(v); if (r < 0) return r;
    for (int c=0;c<GOBLINDMA_CHANNELS;c++) if (v->ch[c].configured && (r=program_rings(v,c)) < 0) return r;
    /* 2.5 images: batching 4/8 unless the caller chose a policy (card 1H2ej2,
     * 2026-11-19: best in every duplex case, one direction unchanged). */
    if (!v->line_policy_set && ext_present(v)) {
        if (v->line_weights_set) {
            wr(v, 2, GOBLINDMA_REG_EXT_IDLE, GOBLINDMA_LINE_IDLE_DEFAULT);
            wr(v, 2, GOBLINDMA_REG_EXT_POLICY, GOBLINDMA_POLICY_BATCH);
            r = rd(v, 2, GOBLINDMA_REG_EXT_POLICY) == GOBLINDMA_POLICY_BATCH &&
                rd(v, 2, GOBLINDMA_REG_EXT_IDLE) == GOBLINDMA_LINE_IDLE_DEFAULT ? 0 : -EBUSY;
        } else r = goblindma_set_line_policy(v, 1, GOBLINDMA_LINE_BATCH_DEFAULT, GOBLINDMA_LINE_IDLE_DEFAULT);
        v->line_policy_set = 0;
        if (r < 0) return r;
    }
    if (!v->line_weights_set && (ext_caps(v) & GOBLINDMA_EXT_CAP_ROLE)) {
        wr(v, 2, GOBLINDMA_REG_ROLE_BATCH, 4);
        if (rd(v, 2, GOBLINDMA_REG_ROLE_BATCH) != 4) return v->dead ? -EIO : -EBUSY;
    }
    if ((r = apply_prefetch(v)) < 0) return r;
    uint32_t s = rd(v, 2, GOBLINDMA_REG_STATUS);
    if (v->dead) return -EIO;
    if (!GOBLINDMA_STATUS_USABLE_TAGS(s)) { fail(v, "no usable tags; link-level reset needed"); return -EAGAIN; }
    if (GOBLINDMA_STATUS_QUARANTINED(s)) fail(v, "%u quarantined tags persist", GOBLINDMA_STATUS_QUARANTINED(s));
    v->dma_live = 1;
    if (bme_set(v, 1) < 0) { v->uncertain = v->card_uncertain = 1; return -EIO; }
    v->bme_on = 1; v->enables = 0;
    for (int c = 0; c < GOBLINDMA_CHANNELS; ++c) if (v->ch[c].configured) v->enables |= GOBLINDMA_CTRL_ENABLE(c);
    wr(v, 2, GOBLINDMA_REG_CTRL, v->enables);
    return v->dead ? -EIO : 0;
}

unsigned goblindma_sq_space(const struct goblindma *v, int ch)
{
	if (!v || ch < 0 || ch >= GOBLINDMA_CHANNELS)
		return 0;
	const struct chan *c = &v->ch[ch];
	if (!c->configured)
		return 0;
	return c->sq_size - 1U - ((c->tail - c->head) & (c->sq_size - 1U));
}

static void put32(uint8_t *p, uint32_t x)
{
	x = htole32(x);
	memcpy(p, &x, 4);
}

static int card_range_owned(const struct goblindma *v, uint64_t address, uint32_t len)
{
	if (address >= (1ULL << 32) || len > (1ULL << 32) - address)
		return 0;
	uint64_t last = (address + len - 1U) / PAGE;
	for (uint64_t page = address / PAGE; page <= last; ++page)
		if (!(v->card_pages[page / 8U] & (1U << (page % 8U))))
			return 0;
	return 1;
}

static int submit(struct goblindma *v, int ch, uint64_t host_iova, uint64_t card_addr, uint32_t len,
		uint16_t flags, uint16_t cookie, int kick, int checked);
int goblindma_submit(struct goblindma *v, int ch, uint64_t host_iova, uint64_t card_addr, uint32_t len,
		uint16_t flags, uint16_t cookie, int kick)
{
	return submit(v, ch, host_iova, card_addr, len, flags, cookie, kick, 1);
}
int goblindma_submit_unchecked(struct goblindma *v, int ch, uint64_t host_iova, uint64_t card_addr, uint32_t len,
		uint16_t flags, uint16_t cookie, int kick)
{
	return submit(v, ch, host_iova, card_addr, len, flags, cookie, kick, 0);
}
/* Fault tests: write one channel register behind the library's back. Ring
 * configuration and MSI (+0x00..+0x18) are written with the channel disabled
 * and then re-enabled, so the card's enable-time checks see them; doorbells
 * (+0x20, +0x24) are written as they are. The next channel or engine reset
 * restores the library's ring configuration. */
int goblindma_fault_write(struct goblindma *v, int ch, uint32_t off, uint32_t value)
{
	if (!v || v->uncertain || ch < 0 || ch >= GOBLINDMA_CHANNELS || !v->ch[ch].configured || (off & 3U))
		return -EINVAL;
	if (off == GOBLINDMA_CH_SQ_TAIL || off == GOBLINDMA_CH_CQ_HEAD) {
		wr(v, 2, GOBLINDMA_REG_CH(ch, off), value);
	} else if (off <= GOBLINDMA_CH_MSI) {
		wr(v, 2, GOBLINDMA_REG_CTRL, v->enables & ~GOBLINDMA_CTRL_ENABLE(ch));
		wr(v, 2, GOBLINDMA_REG_CH(ch, off), value);
		wr(v, 2, GOBLINDMA_REG_CTRL, v->enables);
	} else {
		return -EINVAL;
	}
	v->ch[ch].fault_dirty = 1;
	return v->dead ? -EIO : 0;
}
static int submit(struct goblindma *v, int ch, uint64_t host_iova, uint64_t card_addr, uint32_t len,
		uint16_t flags, uint16_t cookie, int kick, int checked)
{
	if (!v || v->uncertain || ch < 0 || ch >= GOBLINDMA_CHANNELS || !(v->enables & GOBLINDMA_CTRL_ENABLE(ch)))
		return -EINVAL;
	struct chan *c = &v->ch[ch];
	if (c->stopped)
		return -EPIPE;
	/* What the card would reject as descriptor invalid (status 1), and a
	 * host range outside this handle's mappings (an IOMMU fault). */
	if ((host_iova | card_addr) & (GOBLINDMA_ALIGN - 1U) || !len || len % GOBLINDMA_LEN_UNIT ||
	    len > GOBLINDMA_LEN_MAX || (flags & ~GOBLINDMA_DESC_IRQ) ||
	    (checked && (!host_range_mapped(v, host_iova, len, ch == GOBLINDMA_H2C ? GOBLINDMA_DEV_READ : GOBLINDMA_DEV_WRITE) ||
			 !card_range_owned(v, card_addr, len)))) {
		fail(v, "descriptor rejected: host 0x%llx card 0x%llx len %u flags 0x%x",
		     (unsigned long long)host_iova, (unsigned long long)card_addr, len, flags);
		return -EINVAL;
	}
	if (!goblindma_sq_space(v, ch))
		return -EAGAIN;
	uint8_t *d = (uint8_t *)c->sq.va + (size_t)c->tail * GOBLINDMA_DESC_BYTES;
	put32(d + 0, (uint32_t)host_iova);
	put32(d + 4, (uint32_t)(host_iova >> 32));
	put32(d + 8, (uint32_t)card_addr);
	put32(d + 12, (uint32_t)(card_addr >> 32));
	put32(d + 16, len);
	put32(d + 20, (uint32_t)flags | ((uint32_t)cookie << 16));
	put32(d + 24, 0);
	put32(d + 28, 0);
	c->ledger[c->tail] = (struct ledger){cookie, flags, len};
	c->tail = (c->tail + 1U) & (c->sq_size - 1U);
	if (kick)
		goblindma_kick(v, ch);
	return 0;
}

void goblindma_kick(struct goblindma *v, int ch)
{
	if (!v || v->uncertain || ch < 0 || ch >= GOBLINDMA_CHANNELS || !v->ch[ch].configured)
		return;
	/* Descriptors must be visible in memory before the doorbell. */
	__atomic_thread_fence(__ATOMIC_SEQ_CST);
	wr(v, 2, GOBLINDMA_REG_CH(ch, GOBLINDMA_CH_SQ_TAIL), v->ch[ch].tail);
}

int goblindma_poll(struct goblindma *v, int ch, struct goblindma_completion *out, unsigned max)
{
	if (!v || v->uncertain || ch < 0 || ch >= GOBLINDMA_CHANNELS || !v->ch[ch].configured || (!out && max))
		return -EINVAL;
	struct chan *c = &v->ch[ch];
	unsigned n = 0;
	while (n < max && !c->stopped) {
		volatile uint32_t *e =
			(volatile uint32_t *)((uint8_t *)c->cq.va + (size_t)c->cq_head * GOBLINDMA_CQE_BYTES);
		uint32_t dw2 = le32toh(__atomic_load_n(&e[2], __ATOMIC_ACQUIRE));
		if (((dw2 >> 16) & 1U) != c->phase)
			break;
		/* The entry and the data it reports are visible once the phase is. */
		__atomic_thread_fence(__ATOMIC_ACQUIRE);
		uint32_t dw0 = le32toh(e[0]), dw1 = le32toh(e[1]);
		uint32_t dw3 = le32toh(e[3]);
        unsigned status = dw1 >> 16, cookie = dw1 & 0xffffU;
        struct ledger *l = &c->ledger[c->head];
        unsigned expected = (c->head + 1U) & (c->sq_size - 1U);
        if (c->head == c->tail || (dw2 & 0xffffU) != expected || (dw2 & 0xfffe0000U) || dw3 || status > 5 ||
            (!status && (cookie != l->cookie || dw0 != l->len)) ||
            (status && (dw0 || (cookie != l->cookie && !(cookie == 0 && (status == 2 || status == 3 || status == 5)))))) {
            c->stopped = 1; v->uncertain = v->card_uncertain = 1; fail(v, "channel %d invalid completion", ch); return -EPROTO;
        }
        out[n] = (struct goblindma_completion){.bytes = l->len,
						  .cookie = (uint16_t)dw1,
						  .status = (uint16_t)(dw1 >> 16),
						  .sq_head = (uint16_t)dw2};
		c->head = out[n].sq_head & (c->sq_size - 1U);
		if (out[n].status != GOBLINDMA_OK) {
			c->stopped = 1;
			fail(v, "channel %d stopped: %s (cookie %u)", ch, goblindma_status_name(out[n].status),
			     out[n].cookie);
		}
		c->cq_head = (c->cq_head + 1U) & (c->cq_size - 1U);
		if (c->cq_head == 0)
			c->phase ^= 1U;
		n++;
	}
	if (n)
		wr(v, 2, GOBLINDMA_REG_CH(ch, GOBLINDMA_CH_CQ_HEAD), c->cq_head);
	return v->dead ? -EIO : (int)n;
}

void goblindma_debug_dump(struct goblindma *v, FILE *f)
{
	if (!v || !f)
		return;
	fprintf(f, "DIAG lib: dead=%d uncertain=%d card_uncertain=%d unmap_uncertain=%d attached=%d bme=%d dma_live=%d err=\"%s\"\n",
		v->dead, v->uncertain, v->card_uncertain, v->unmap_uncertain, v->attached, v->bme_on, v->dma_live, v->err);
	if (v->dead)
		return;
	fprintf(f, "DIAG regs:");
	for (uint32_t off = 0; off <= GOBLINDMA_REG_ECC_READER; off += 4)
		fprintf(f, " %03x=%08x", off, rd(v, 2, off));
	fprintf(f, "\n");
	for (int ch = 0; ch < GOBLINDMA_CHANNELS; ++ch) {
		struct chan *c = &v->ch[ch];
		fprintf(f, "DIAG ch%d hw:", ch);
		for (uint32_t off = 0; off <= GOBLINDMA_CH_FAULT; off += 4)
			fprintf(f, " %02x=%08x", off, rd(v, 2, GOBLINDMA_REG_CH(ch, off)));
		fprintf(f, "\nDIAG ch%d sw: configured=%d stopped=%d sq_size=%u cq_size=%u tail=%u head=%u cq_head=%u phase=%u aborted=%u",
			ch, c->configured, c->stopped, c->sq_size, c->cq_size, c->tail, c->head, c->cq_head, c->phase,
			c->aborted_count);
		if (c->configured && c->cq.va) {
			for (int k = -1; k <= 1; ++k) {
				unsigned i = (c->cq_head + c->cq_size + (unsigned)k) & (c->cq_size - 1U);
				volatile uint32_t *e = (volatile uint32_t *)((uint8_t *)c->cq.va + (size_t)i * GOBLINDMA_CQE_BYTES);
				fprintf(f, " cqe[%u]=%08x.%08x.%08x.%08x", i, le32toh(e[0]), le32toh(e[1]), le32toh(e[2]),
					le32toh(e[3]));
			}
			if (c->ledger && c->head != c->tail)
				fprintf(f, " ledger[head]=cookie %u len %u", c->ledger[c->head].cookie, c->ledger[c->head].len);
		}
		fprintf(f, "\n");
	}
	fflush(f);
}

int goblindma_channel_stopped(const struct goblindma *v, int ch)
{
	return !v || ch < 0 || ch >= GOBLINDMA_CHANNELS ? -EINVAL : v->ch[ch].stopped;
}

int goblindma_channel_reset(struct goblindma *v, int ch)
{
    if (!v || ch < 0 || ch >= GOBLINDMA_CHANNELS || !v->ch[ch].configured || v->uncertain) return -EINVAL;
    int r = reset_request(v, ch); if (r < 0) return r;
    r = abort_ring(v, ch); if (r < 0) { v->uncertain = v->card_uncertain = 1; return r; }
    if (v->ch[ch].fault_dirty) { if ((r = program_rings(v, ch)) < 0) return r; v->ch[ch].fault_dirty = 0; }
    wr(v, 2, GOBLINDMA_REG_CTRL, v->enables);
    return v->dead ? -EIO : 0;
}
int goblindma_engine_reset(struct goblindma *v)
{
    if (!v || v->uncertain) return -EINVAL;
    int r = reset_request(v, -1); if (r < 0) return r;
    for (int c = 0; c < GOBLINDMA_CHANNELS; ++c) if (v->ch[c].configured && abort_ring(v, c) < 0) { v->uncertain = v->card_uncertain = 1; return -ENOMEM; }
    for (int c = 0; c < GOBLINDMA_CHANNELS; ++c)
        if (v->ch[c].fault_dirty) { if ((r = program_rings(v, c)) < 0) return r; v->ch[c].fault_dirty = 0; }
    wr(v, 2, GOBLINDMA_REG_CTRL, v->enables);
    return v->dead ? -EIO : 0;
}
int goblindma_take_aborted(struct goblindma *v, int ch, uint16_t *cookies, unsigned max)
{
    if (!v || ch < 0 || ch >= GOBLINDMA_CHANNELS || (!cookies && max)) return -EINVAL;
    struct chan *c = &v->ch[ch]; unsigned n = c->aborted_count < max ? c->aborted_count : max;
    for (unsigned i = 0; i < n; i++) cookies[i] = c->aborted[i].cookie;
    if (n) { memmove(c->aborted, c->aborted+n, (c->aborted_count-n)*sizeof(*c->aborted)); c->aborted_count -= n; }
    return (int)n;
}
int goblindma_take_aborted_ex(struct goblindma *v, int ch, struct goblindma_aborted *out, unsigned max)
{
    if (!v || ch < 0 || ch >= GOBLINDMA_CHANNELS || (!out && max)) return -EINVAL;
    struct chan *c = &v->ch[ch]; unsigned n = c->aborted_count < max ? c->aborted_count : max;
    if (n) { memcpy(out, c->aborted, n * sizeof(*out)); memmove(c->aborted, c->aborted+n, (c->aborted_count-n)*sizeof(*c->aborted)); c->aborted_count -= n; }
    return (int)n;
}
uint32_t goblindma_channel_fault(struct goblindma *v, int ch)
{
    if (!v || ch < 0 || ch >= GOBLINDMA_CHANNELS) return UINT32_MAX;
    return rd(v, 2, GOBLINDMA_REG_CH(ch, GOBLINDMA_CH_FAULT));
}
int goblindma_irq_enable(struct goblindma *v, const int *fds, unsigned count)
{
    if (!v || !fds || !count || count > 16) return -EINVAL;
    for (int c=0;c<GOBLINDMA_CHANNELS;c++) if (v->ch[c].configured && v->ch[c].msi >= 0 && (unsigned)v->ch[c].msi >= count) return -EINVAL;
    if (v->event_vec >= 0 && (unsigned)v->event_vec >= count) return -EINVAL;
    if (!v->ops->irq_set) return -ENOTSUP;
    if (v->ops->irq_set(v->ctx, fds, count) < 0) return -EIO;
    memcpy(v->eventfds, fds, count * sizeof(*fds)); v->irq_count = count; return 0;
}
int goblindma_event_irq(struct goblindma *v, int vector)
{
	if (!v || !v->attached || vector < -1 || vector > 31)
		return -EINVAL;
	uint32_t features = rd(v, 2, GOBLINDMA_REG_FEATURES);
	if (v->dead)
		return -EIO;
	if (!(features & GOBLINDMA_FEATURE_EVENT_MSI))
		return -ENOTSUP;
	if (vector >= 0) {
		if ((unsigned)vector >= GOBLINDMA_FEATURE_MSI_VECTORS(features) ||
		    (v->irq_count && (unsigned)vector >= v->irq_count))
			return -EINVAL;
		for (int c = 0; c < GOBLINDMA_CHANNELS; ++c)
			if (v->ch[c].configured && v->ch[c].msi == vector)
				return -EBUSY;
	}
	const uint32_t want = vector < 0 ? 0U : (0x100U | (uint32_t)vector);
	wr(v, 2, GOBLINDMA_REG_EVENT_MSI, want);
	/* posted: the read-back orders it before anything the caller does next */
	uint32_t got = rd(v, 2, GOBLINDMA_REG_EVENT_MSI);
	if (v->dead)
		return -EIO;
	if ((got & 0x11fU) != want) {
		fail(v, "EVENT_MSI wrote 0x%x, reads 0x%08x", want, got);
		return -EIO;
	}
	v->event_vec = vector;
	return 0;
}

int goblindma_event_fd(const struct goblindma *v)
{
	if (!v || v->event_vec < 0 || (unsigned)v->event_vec >= v->irq_count)
		return -1;
	return v->eventfds[v->event_vec];
}

int goblindma_events_drain(struct goblindma *v, struct goblindma_platform_event *out, unsigned max)
{
	if (!v || (!out && max))
		return -EINVAL;
	if (max > 8)
		max = 8;
	unsigned n = 0;
	while (n < max) {
		uint32_t count = rd(v, 0, P_EVENT_COUNT);
		if (v->dead)
			return -EIO;
		if (count == 0)
			break;
		if (count > 8) {
			fail(v, "platform event count %u", count);
			return -EIO;
		}
		struct goblindma_platform_event *e = &out[n];
		e->sequence = rd(v, 0, P_EVENT_HEAD);
		e->timestamp = rd(v, 0, P_EVENT_HEAD + 4U);
		e->metadata = rd(v, 0, P_EVENT_HEAD + 8U);
		e->payload = rd(v, 0, P_EVENT_HEAD + 12U);
		uint32_t rejected = rd(v, 0, P_EVENT_REJECTED);
		wr(v, 0, P_EVENT_ACK, e->sequence);
		uint32_t rejected2 = rd(v, 0, P_EVENT_REJECTED);
		if (v->dead)
			return -EIO;
		if (rejected2 != rejected) {
			fail(v, "platform event sequence 0x%08x acknowledgement refused", e->sequence);
			return -EIO;
		}
		++n;
	}
	return (int)n;
}

int goblindma_event_test(struct goblindma *v)
{
	if (!v)
		return -EINVAL;
	uint32_t count = rd(v, 0, P_EVENT_COUNT), accepted = rd(v, 0, P_EVENT_TEST_ACCEPTED);
	if (v->dead)
		return -EIO;
	if (count != 0)
		return -EBUSY;
	wr(v, 0, P_EVENT_TEST, P_EVENT_TEST_MAGIC);
	uint32_t now = rd(v, 0, P_EVENT_TEST_ACCEPTED);
	if (v->dead)
		return -EIO;
	return now == accepted + 1U ? 0 : -EBUSY;
}

int goblindma_wait(struct goblindma *v, int ch, struct goblindma_completion *out, unsigned max, unsigned timeout_ms)
{
    if (!v || ch < 0 || ch >= GOBLINDMA_CHANNELS || !out || !max) return -EINVAL;
    struct timespec start, now; clock_gettime(CLOCK_MONOTONIC, &start);
    for (;;) {
        int n = goblindma_poll(v,ch,out,max); if (n) return n;
        clock_gettime(CLOCK_MONOTONIC, &now);
        uint64_t elapsed = (uint64_t)((now.tv_sec-start.tv_sec)*1000000000LL + now.tv_nsec-start.tv_nsec)/1000000U;
        if (elapsed >= timeout_ms) break;
        int vec = v->ch[ch].msi;
        if (vec >= 0 && (unsigned)vec < v->irq_count) {
            v->ops->pause_us(v->ctx, 1);
            n = goblindma_poll(v,ch,out,max); if (n) return n;
            struct pollfd p = { .fd=v->eventfds[vec], .events=POLLIN };
            int ms = (int)(timeout_ms-elapsed); if (ms > 1) ms = 1;
            if (poll(&p, 1, ms) > 0) { uint64_t x; (void)read(p.fd, &x, sizeof(x)); }
        } else v->ops->pause_us(v->ctx, 100);
    }
    uint32_t f = goblindma_channel_fault(v,ch), e = rd(v,2,GOBLINDMA_REG_CH(ch,GOBLINDMA_CH_ERROR));
    if (GOBLINDMA_FAULT_CODE(f)) { fail(v,"channel %d fault 0x%x ERROR 0x%x",ch,f,e); return -EIO; }
    return -ETIMEDOUT;
}

int goblindma_stop(struct goblindma *v)
{
	if (!v->dma_live)
		return 0;
	if (v->dead) {
		v->uncertain = v->card_uncertain = 1;
		return -EIO;
	}
	wr(v, 2, GOBLINDMA_REG_CTRL, 0);
	v->enables = 0;
	if (v->event_vec >= 0) {
		wr(v, 2, GOBLINDMA_REG_EVENT_MSI, 0);
		v->event_vec = -1;
	}
	const uint32_t idle = GOBLINDMA_STATUS_IDLE(0) | GOBLINDMA_STATUS_IDLE(1) | GOBLINDMA_STATUS_ENGINE_IDLE;
	uint32_t s = 0;
	for (unsigned t = 0; t <= IDLE_TIMEOUT_US && !v->dead; t += 100U) {
		s = rd(v, 2, GOBLINDMA_REG_STATUS);
		if ((s & idle) == idle)
			break;
		v->ops->pause_us(v->ctx, 100);
	}
	int ok = !v->dead && (s & idle) == idle;
	if (!ok)
		fail(v, "engine not idle after disable (STATUS 0x%08x)", s);
	if (bme_set(v, 0) < 0) {
		fail(v, "could not verify bus mastering off");
		ok = 0;
	} else {
		v->bme_on = 0;
	}
	if (ok && transactions_pending(v) != 0) {
		fail(v, "transactions pending after bus mastering off");
		ok = 0;
	}
	if (!ok) {
		v->uncertain = v->card_uncertain = 1;
		return -EIO;
	}
	v->dma_live = 0;
	return 0;
}

int goblindma_close(struct goblindma *v)
{
	if (v->dma_live && !v->uncertain)
		(void)goblindma_stop(v);
	if (v->card_uncertain || v->dma_live) {
		v->uncertain = 1;
		return -EBUSY; /* keep mappings, buffers and the device open */
	}
	while (v->nbufs)
		if (release(v, v->nbufs - 1U) < 0) return -EIO;
	v->uncertain = v->unmap_uncertain = 0;
	for (int c=0;c<GOBLINDMA_CHANNELS;c++) { free(v->ch[c].ledger); free(v->ch[c].aborted); }
	free(v->pool);
	if (v->ops->close)
		v->ops->close(v->ctx);
	free(v);
	return 0;
}

/* ---------------- live VFIO backend ---------------- */

struct vfio {
	int container, group, device;
	struct vfio_region_info config, bar0, bar2;
	volatile uint32_t *b0, *b2;
	struct goblindma_ops ops;
};

static uint32_t vfio_rd(void *ctx, int bar, uint32_t off)
{
	struct vfio *f = ctx;
	volatile uint32_t *p = bar ? f->b2 : f->b0;
	__atomic_thread_fence(__ATOMIC_SEQ_CST);
	uint32_t value = le32toh(p[off / 4U]); /* one aligned 32-bit load */
	__atomic_thread_fence(__ATOMIC_SEQ_CST);
	return value;
}

static void vfio_wr(void *ctx, int bar, uint32_t off, uint32_t value)
{
	struct vfio *f = ctx;
	volatile uint32_t *p = bar ? f->b2 : f->b0;
	p[off / 4U] = htole32(value); /* one aligned 32-bit store */
	__atomic_thread_fence(__ATOMIC_SEQ_CST);
}

static int vfio_cfg_read(void *ctx, uint32_t off, void *buf, size_t n)
{
	struct vfio *f = ctx;
	if (off > f->config.size || n > f->config.size - off)
		return -1;
	return pread(f->device, buf, n, (off_t)(f->config.offset + off)) == (ssize_t)n ? 0 : -1;
}

static int vfio_cfg_write(void *ctx, uint32_t off, const void *buf, size_t n)
{
	struct vfio *f = ctx;
	if (off > f->config.size || n > f->config.size - off)
		return -1;
	return pwrite(f->device, buf, n, (off_t)(f->config.offset + off)) == (ssize_t)n ? 0 : -1;
}

static int vfio_map(void *ctx, void *va, uint64_t iova, size_t len, unsigned dir)
{
	struct vfio *f = ctx;
	struct vfio_iommu_type1_dma_map m = {
		.argsz = sizeof(m),
		.flags = ((dir & GOBLINDMA_DEV_READ) ? VFIO_DMA_MAP_FLAG_READ : 0) | ((dir & GOBLINDMA_DEV_WRITE) ? VFIO_DMA_MAP_FLAG_WRITE : 0),
		.vaddr = (uintptr_t)va,
		.iova = iova,
		.size = len,
	};
	return ioctl(f->container, VFIO_IOMMU_MAP_DMA, &m);
}

static int vfio_unmap(void *ctx, uint64_t iova, size_t len)
{
	struct vfio *f = ctx;
	struct vfio_iommu_type1_dma_unmap u = {.argsz = sizeof(u), .iova = iova, .size = len};
	return ioctl(f->container, VFIO_IOMMU_UNMAP_DMA, &u) < 0 || u.size != len ? -1 : 0;
}

static void vfio_pause(void *ctx, unsigned us)
{
	(void)ctx;
	struct timespec t = {.tv_sec = us / 1000000U, .tv_nsec = (long)(us % 1000000U) * 1000L};
	nanosleep(&t, NULL);
}

static int vfio_irq(void *ctx, const int *fds, unsigned count)
{
	struct vfio *f = ctx;
	size_t sz = sizeof(struct vfio_irq_set) + sizeof(int) * count;
	struct vfio_irq_set *s = calloc(1, sz);
	if (!s)
		return -1;
	s->argsz = (uint32_t)sz;
	s->flags = VFIO_IRQ_SET_DATA_EVENTFD | VFIO_IRQ_SET_ACTION_TRIGGER;
	s->index = VFIO_PCI_MSI_IRQ_INDEX;
	s->start = 0;
	s->count = count;
	memcpy(s->data, fds, sizeof(int) * count);
	int r = ioctl(f->device, VFIO_DEVICE_SET_IRQS, s);
	free(s);
	return r;
}

static void vfio_close(void *ctx)
{
	struct vfio *f = ctx;
	if (f->b0)
		munmap((void *)f->b0, f->bar0.size);
	if (f->b2)
		munmap((void *)f->b2, f->bar2.size);
	if (f->device >= 0)
		close(f->device);
	if (f->group >= 0) {
		ioctl(f->group, VFIO_GROUP_UNSET_CONTAINER);
		close(f->group);
	}
	if (f->container >= 0)
		close(f->container);
	free(f);
}

static int region(int fd, uint32_t index, struct vfio_region_info *out)
{
	memset(out, 0, sizeof(*out));
	out->argsz = sizeof(*out);
	out->index = index;
	return ioctl(fd, VFIO_DEVICE_GET_REGION_INFO, out);
}

/* The endpoint must be the only device in its IOMMU group. */
static int isolated_group(const char *bdf, char *group, size_t len)
{
	char link[PATH_MAX], resolved[PATH_MAX], members[PATH_MAX];
	snprintf(link, sizeof(link), "/sys/bus/pci/devices/%s/iommu_group", bdf);
	if (!realpath(link, resolved) || !strrchr(resolved, '/'))
		return -1;
	snprintf(group, len, "%s", strrchr(resolved, '/') + 1);
	snprintf(members, sizeof(members), "/sys/kernel/iommu_groups/%s/devices", group);
	DIR *dir = opendir(members);
	if (!dir)
		return -1;
	unsigned count = 0;
	int matched = 0;
	struct dirent *e;
	while ((e = readdir(dir))) {
		if (e->d_name[0] == '.')
			continue;
		count++;
		matched |= !strcmp(e->d_name, bdf);
	}
	closedir(dir);
	return count == 1 && matched ? 0 : -1;
}

int goblindma_open_vfio(struct goblindma **out, const char *bdf)
{
	char type_path[PATH_MAX], type[32];
	if (!bdf || strchr(bdf, '/') || snprintf(type_path, sizeof(type_path),
	    "/sys/bus/pci/devices/%s/iommu_group/type", bdf) >= (int)sizeof(type_path))
		return -EPERM;
	FILE *type_file = fopen(type_path, "r");
	if (!type_file) {
		fprintf(stderr, "GoblinDMA requires a translating IOMMU (DMA or DMA-FQ); group type unavailable\n");
		return -EPERM;
	}
	int type_ok = fscanf(type_file, "%31s", type) == 1 &&
		(!strcmp(type, "DMA") || !strcmp(type, "DMA-FQ"));
	fclose(type_file);
	if (!type_ok) {
		fprintf(stderr, "GoblinDMA requires a translating IOMMU (DMA or DMA-FQ)\n");
		return -EPERM;
	}
	char group[32], path[64];
	if (isolated_group(bdf, group, sizeof(group)) < 0)
		return -EPERM;
	struct vfio *f = calloc(1, sizeof(*f));
	if (!f)
		return -ENOMEM;
	f->container = f->group = f->device = -1;
	struct vfio_group_status gs = {.argsz = sizeof(gs)};
	snprintf(path, sizeof(path), "/dev/vfio/%s", group);
	f->container = open("/dev/vfio/vfio", O_RDWR | O_CLOEXEC);
	f->group = open(path, O_RDWR | O_CLOEXEC);
	uint32_t ids = 0;
	if (f->container < 0 || f->group < 0 ||
	    ioctl(f->container, VFIO_GET_API_VERSION) != VFIO_API_VERSION ||
	    ioctl(f->group, VFIO_GROUP_GET_STATUS, &gs) < 0 || !(gs.flags & VFIO_GROUP_FLAGS_VIABLE) ||
	    ioctl(f->group, VFIO_GROUP_SET_CONTAINER, &f->container) < 0 ||
	    ioctl(f->container, VFIO_SET_IOMMU, VFIO_TYPE1_IOMMU) < 0 ||
	    (f->device = ioctl(f->group, VFIO_GROUP_GET_DEVICE_FD, bdf)) < 0 ||
	    region(f->device, VFIO_PCI_CONFIG_REGION_INDEX, &f->config) < 0 ||
	    region(f->device, VFIO_PCI_BAR0_REGION_INDEX, &f->bar0) < 0 ||
	    region(f->device, VFIO_PCI_BAR2_REGION_INDEX, &f->bar2) < 0 ||
	    vfio_cfg_read(f, 0, &ids, 4) < 0 || le32toh(ids) != 0x00011172U ||
	    f->bar0.size < 0x1000U || f->bar2.size < 0x1000U ||
	    !(f->bar0.flags & VFIO_REGION_INFO_FLAG_MMAP) ||
	    !(f->bar2.flags & VFIO_REGION_INFO_FLAG_MMAP)) {
		int e = errno ? -errno : -ENODEV;
		vfio_close(f);
		return e;
	}
	void *b0 = mmap(NULL, f->bar0.size, PROT_READ | PROT_WRITE, MAP_SHARED, f->device,
			(off_t)f->bar0.offset);
	void *b2 = mmap(NULL, f->bar2.size, PROT_READ | PROT_WRITE, MAP_SHARED, f->device,
			(off_t)f->bar2.offset);
	f->b0 = b0 == MAP_FAILED ? NULL : b0;
	f->b2 = b2 == MAP_FAILED ? NULL : b2;
	if (!f->b0 || !f->b2) {
		vfio_close(f);
		return -EIO;
	}
	f->ops = (struct goblindma_ops){
		.rd = vfio_rd, .wr = vfio_wr, .cfg_read = vfio_cfg_read, .cfg_write = vfio_cfg_write,
		.dma_map = vfio_map, .dma_unmap = vfio_unmap, .pause_us = vfio_pause,
		.irq_set = vfio_irq, .close = vfio_close,
		.bar0_bytes = (uint32_t)f->bar0.size, .bar2_bytes = (uint32_t)f->bar2.size,
	};
	int r = goblindma_open_ops(out, &f->ops, f);
	if (r < 0) {
		vfio_close(f);
		return r;
	}
	/* default card page pool; without /run/goblindma the library still works,
	 * it only leaks pages across sessions as before */
	char pool[PATH_MAX];
	if ((mkdir("/run/goblindma", 0700) == 0 || errno == EEXIST) &&
	    snprintf(pool, sizeof(pool), "/run/goblindma/%s.pages", bdf) < (int)sizeof(pool))
		(void)goblindma_set_page_pool(*out, pool);
	return 0;
}
