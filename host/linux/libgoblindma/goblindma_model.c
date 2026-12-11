/* Software model of a goblindma platform image; see goblindma_model.h. */
#define _GNU_SOURCE
#include "goblindma_model.h"

#include <endian.h>
#include <linux/pci_regs.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define BAR_BYTES 0x10000U
#define FIRST_PAGE 16U
#define NPAGES 256U
#define MAX_MAPS 64U

struct mchan {
	uint32_t sq_lo, sq_hi, sq_size, cq_lo, cq_hi, cq_size, msi, sq_tail, cq_head;
	uint32_t sq_head, cq_tail, phase, error, stopped, completed, fault_word;
	enum model_fault fault;
	/* Phase C: prefetch (fetch cursor and the descriptors as fetched) and
	 * the stop record */
	uint32_t fetch, stop[3], stop_gen;
	uint8_t snap[8][32];
	int abort_mid;
};

struct mrole_ddr {
	uint32_t base, length, seed, mode, writing, offset, status;
	uint32_t done, errors, refusals, first_error, cycles, lease[2];
};

struct model {
	uint32_t ctrl, quarantined, dropped;
	uint16_t command;
	struct mchan ch[GOBLINDMA_CHANNELS];
	struct { uint8_t *va; uint64_t iova; size_t len; unsigned dir; } maps[MAX_MAPS];
	unsigned nmaps;
	uint8_t owned[NPAGES];
	uint8_t ddr[NPAGES * 4096U];
	uint32_t alloc_status, alloc_req, alloc_result_id, alloc_page, next_page, map_page;
	unsigned errors, bar2_reads;
	unsigned generation[3], delay, pending, reset_polls, lines;
	uint32_t policy, batch, role_batch, c2h_batch, idle, ext_rejects;
	/* Phase C sequencer input: grant registers {ch, g} as read back, the test
	 * producer registers, its go/taken/cancelled counts and the test sink view */
	uint32_t grant[8][8], tp[9], tp_go, tp_taken, tp_cancel;
	int tp_pend[2];   /* an offer the port has not taken (RTL: of_valid) */
	struct { uint32_t records, refused, reason, status, bytes, idw, epoch, job, seqn; } sv[GOBLINDMA_CHANNELS];
	int never_ack, unmap_fail; enum model_corruption corrupt;
	int irq_fds[4]; unsigned irq_count;
	int never_idle, dead, ddr_not_ready, wrong_id;
	/* Platform event queue (BAR0 0x30c..0x40c) and EVENT_MSI (BAR2 0x06c) */
	uint32_t ev[8][4]; unsigned ev_count; uint32_t ev_seq, ev_rejected, ev_test_accepted, ev_ticks;
	uint32_t evt_reg, evt_requests; int evt_lvl;
	/* PR shell (BAR0 0x8000, role window 0xc000), present after model_pr_setup */
	unsigned role_mhz, role_clock_cfg, role_clock_ctrl, role_clock_delay, role_clock_fault, role_clock_reject;
	int pr; uint32_t pr_busy, pr_code, pr_valid, pr_hold, pr_words, pr_ok, pr_fail, pr_rej;
	uint32_t pr_expect, pr_fail_at, pr_fail_code, pr_next_id, role_id, role_a, role_b, pr_bad_word;
	uint32_t pr_version, pr_pass1, pr_dbl;   /* VERSION[31:16]; double-PR persona's first pass; last START's [9] */
	struct mrole_ddr role_ddr;
	uint32_t role_ddr_lines;
	uint16_t role_ddr_lookups, role_ddr_refusals;
};

static void violation(struct model *m, const char *what)
{
	m->errors++;
	fprintf(stderr, "MODEL: contract violation: %s\n", what);
}

struct model *model_new(void)
{
	struct model *m = calloc(1, sizeof(*m));
	if (!m)
		return NULL;
	m->command = PCI_COMMAND_MEMORY;
	m->alloc_status = 1U;
	m->next_page = FIRST_PAGE;
	m->role_batch = 4; m->c2h_batch = 4; m->batch = 4; m->idle = 8;
	for (int c = 0; c < GOBLINDMA_CHANNELS; ++c)
		m->ch[c].phase = 1;
	return m;
}

void model_reset_delay(struct model *m, unsigned polls, int never) { m->delay = polls; m->never_ack = never; }
void model_corrupt(struct model *m, enum model_corruption kind) { m->corrupt = kind; }
void model_fail_unmap(struct model *m) { m->unmap_fail = 1; }
/* EVENT_MSI: one request per rising edge of (queue non-empty AND enable) */
static void ev_update(struct model *m)
{
	int lvl = m->ev_count != 0 && (m->evt_reg & 0x100U);
	if (lvl && !m->evt_lvl) {
		unsigned vec = m->evt_reg & 31U;
		m->evt_requests++;
		if (vec < m->irq_count && m->irq_fds[vec] >= 0) { uint64_t one = 1; (void)write(m->irq_fds[vec], &one, sizeof(one)); }
	}
	m->evt_lvl = lvl;
}
static void ev_push(struct model *m, uint32_t metadata, uint32_t payload)
{
	if (m->ev_count == 8) return;
	uint32_t *e = m->ev[m->ev_count++];
	e[0] = m->ev_seq++; e[1] = m->ev_ticks += 1000U; e[2] = metadata; e[3] = payload;
	ev_update(m);
}
void model_event_push(struct model *m, uint32_t metadata, uint32_t payload) { ev_push(m, metadata, payload); }
void model_seq_preset(struct model *m, int ch, unsigned records) { m->sv[ch].records = records & 0xffffU; m->sv[ch].refused = records & 0xffffU; }
void model_set_fault(struct model *m, int ch, unsigned code) { m->ch[ch].fault_word = code | (code >= 4 ? 0x100 : 0); m->ch[ch].stopped = !!code; }
void model_free(struct model *m) { free(m); }
void model_pr_setup(struct model *m, unsigned words, uint32_t next_id, unsigned fail_at, unsigned fail_code)
{
	if (!m->pr) { m->pr = 1; m->pr_valid = 1; m->role_id = 0x524f4c41U; m->pr_version = 4; }
	m->pr_expect = words; m->pr_next_id = next_id; m->pr_fail_at = fail_at; m->pr_fail_code = fail_code;
	m->pr_pass1 = 0;
}
void model_pr_double(struct model *m, unsigned pass1_words, unsigned version)
{
	m->pr_pass1 = pass1_words; m->pr_version = version;
}
void model_role_clock(struct model *m, unsigned fault)
{
    m->pr_version = 5; m->role_mhz = 200; m->role_clock_cfg = 200;
    m->role_clock_fault = fault; m->role_clock_delay = 0;
}
unsigned model_pr_bad_words(const struct model *m) { return m->pr_bad_word; }
static uint32_t pr_status(const struct model *m)
{
	int active = m->pr_valid && !m->pr_hold && !m->pr_busy &&
        (m->pr_version < 5U || (!m->role_clock_delay && m->role_clock_fault != 1));
	return m->pr_code | (m->pr_busy ? 8U : 0U) | (m->pr_valid ? 0x20U : 0U) | (active ? 0x40U : 0U) |
	       (m->pr_dbl ? 0x100U : 0U);
}
void model_abort_midway(struct model *m, int ch) { m->ch[ch].abort_mid = 1; }
unsigned model_errors(const struct model *m) { return m->errors; }
unsigned model_bar2_reads(const struct model *m) { return m->bar2_reads; }
unsigned model_mapped(const struct model *m) { return m->nmaps; }
unsigned model_completed(const struct model *m, int ch) { return m->ch[ch].completed; }

void model_fault(struct model *m, int ch, enum model_fault f)
{
	switch (f) {
	case MODEL_FAULT_NEVER_IDLE: m->never_idle = 1; break;
	case MODEL_FAULT_DEAD: m->dead = 1; break;
	case MODEL_FAULT_DDR_NOT_READY: m->ddr_not_ready = 1; break;
	case MODEL_FAULT_WRONG_ID: m->wrong_id = 1; break;
	case MODEL_FAULT_NONE: m->never_idle = m->dead = m->ddr_not_ready = m->wrong_id = 0; break;
	default: m->ch[ch].fault = f; break;
	}
}

uint8_t *model_card(struct model *m, uint64_t a, uint32_t len)
{
	uint64_t first = a / 4096U, last = (a + len - 1U) / 4096U;
	if (!len || first < FIRST_PAGE || last >= FIRST_PAGE + NPAGES)
		return NULL;
	for (uint64_t p = first; p <= last; ++p)
		if (!m->owned[p - FIRST_PAGE])
			return NULL;
	return m->ddr + (a - (uint64_t)FIRST_PAGE * 4096U);
}

/* Host memory through the IOMMU: NULL (and a violation) when unmapped. */
static uint8_t *iova(struct model *m, uint64_t a, size_t len, unsigned dir)
{
	for (unsigned i = 0; i < m->nmaps; ++i)
		if (a >= m->maps[i].iova && a - m->maps[i].iova <= m->maps[i].len && len <= m->maps[i].len - (a - m->maps[i].iova)) {
            if (!(m->maps[i].dir & dir)) { if (dir == GOBLINDMA_DEV_WRITE) violation(m, "write to read-only mapping"); return NULL; }
			return m->maps[i].va + (a - m->maps[i].iova);
        }
	violation(m, "card access to an unmapped IOVA");
	return NULL;
}

static uint32_t get32(const uint8_t *p) { uint32_t x; memcpy(&x, p, 4); return le32toh(x); }
static void put32(uint8_t *p, uint32_t x) { x = htole32(x); memcpy(p, &x, 4); }

static void channel_reset(struct model *m, int c)
{
	struct mchan *h = &m->ch[c];
	h->sq_tail = h->cq_head = h->sq_head = h->cq_tail = h->fetch = 0;
	h->phase = 1;
	h->error = h->stopped = h->fault_word = 0;
}

static int prefetch_on(const struct model *m, int c) { return !!(m->policy & GOBLINDMA_POLICY_PREFETCH(c)); }

/* Prefetch: read ahead up to 8 published entries, keeping a copy. The host
 * must not change an entry between SQ_TAIL and its completion entry. */
static void fetch_ahead(struct model *m, int c)
{
	struct mchan *h = &m->ch[c];
	uint32_t sq_n = 1U << h->sq_size, tail = h->sq_tail & (sq_n - 1U);
	if (!prefetch_on(m, c) || h->stopped || !(m->ctrl & GOBLINDMA_CTRL_ENABLE(c)))
		return;
	while (h->fetch != tail && ((h->fetch - h->sq_head) & (sq_n - 1U)) < 8U) {
		uint8_t *d = iova(m, ((uint64_t)h->sq_hi << 32 | h->sq_lo) + 32ULL * h->fetch, 32, GOBLINDMA_DEV_READ);
		if (!d) return;
		memcpy(h->snap[h->fetch & 7U], d, 32);
		h->fetch = (h->fetch + 1U) & (sq_n - 1U);
	}
}

/* The stop record: [sq_head, issued_end) started, [issued_end, fetch)
 * fetched only. An entry that started writes part of its destination, as
 * a younger H2C descriptor can on the card. */
static void stop_record(struct model *m, int c, unsigned status, unsigned started)
{
	struct mchan *h = &m->ch[c];
	uint32_t sq_n = 1U << h->sq_size, tail = h->sq_tail & (sq_n - 1U);
	uint32_t fetched = prefetch_on(m, c) ? h->fetch : h->sq_head;
	if (h->sq_head == tail && fetched == h->sq_head)
		return;
	if (((fetched - h->sq_head) & (sq_n - 1U)) < started)
		fetched = (h->sq_head + started) & (sq_n - 1U);
	for (unsigned i = 0; i < started; i++) {
		uint8_t *d = iova(m, ((uint64_t)h->sq_hi << 32 | h->sq_lo) + 32ULL * ((h->sq_head + i) & (sq_n - 1U)), 32, GOBLINDMA_DEV_READ);
		if (!d) continue;
		uint64_t host = (uint64_t)get32(d + 4) << 32 | get32(d), card = (uint64_t)get32(d + 12) << 32 | get32(d + 8);
		uint32_t len = get32(d + 16);
		uint32_t part = len >= 512U ? len / 2U : len;
		uint8_t *hp = iova(m, host, part, c == GOBLINDMA_H2C ? GOBLINDMA_DEV_READ : GOBLINDMA_DEV_WRITE), *cp = model_card(m, card, part);
		if (hp && cp && len && !((host | card) & 4095U)) { if (c == GOBLINDMA_H2C) memcpy(cp, hp, part); else memcpy(hp, cp, part); }
	}
	h->stop_gen = (h->stop_gen + 1U) & 0xffU;
	h->stop[0] = 1U | h->stop_gen << 8 | (status & 7U) << 16;
	h->stop[1] = h->sq_head;
	h->stop[2] = ((h->sq_head + started) & (sq_n - 1U)) | fetched << 16;
}

/* One descriptor of one channel; returns 1 when progress was made. */
static int step(struct model *m, int c)
{
	struct mchan *h = &m->ch[c];
	uint32_t sq_n = 1U << h->sq_size, cq_n = 1U << h->cq_size;
	if (!(m->ctrl & GOBLINDMA_CTRL_ENABLE(c)) || (m->ctrl & (GOBLINDMA_CTRL_RESET(c) | GOBLINDMA_CTRL_ENGINE_RESET)) ||
	    h->stopped || h->sq_head == (h->sq_tail & (sq_n - 1U)) || ((h->cq_tail + 1U) & (cq_n - 1U)) == h->cq_head)
		return 0;
	if (!(m->command & PCI_COMMAND_MASTER)) {
		violation(m, "work queued with bus mastering off");
		return 0;
	}
	fetch_ahead(m, c);
	uint64_t sq = ((uint64_t)h->sq_hi << 32 | h->sq_lo) + 32ULL * h->sq_head;
	uint8_t *d = iova(m, sq, 32, GOBLINDMA_DEV_READ);
	static uint8_t no_desc[32];
	int fetch_failed = !d;   /* the IOMMU answers the fetch with UR: an error entry, cookie 0 */
	if (fetch_failed)
		d = no_desc;
	else if (prefetch_on(m, c) && h->fetch != h->sq_head) {
		if (memcmp(d, h->snap[h->sq_head & 7U], 32))
			violation(m, "host changed a fetched SQ entry");
		d = h->snap[h->sq_head & 7U];
	}
	uint64_t host = (uint64_t)get32(d + 4) << 32 | get32(d), card = (uint64_t)get32(d + 12) << 32 | get32(d + 8);
	uint32_t len = get32(d + 16), fc = get32(d + 20);
	uint16_t cookie = (uint16_t)(fc >> 16);
	unsigned status = 0;
	if (fetch_failed)
		status = GOBLINDMA_E_COMPLETION, cookie = 0;
	else if ((host | card) & 4095U || !len || len % 256U || len > GOBLINDMA_LEN_MAX || (fc & 0xfffeU))
		status = GOBLINDMA_E_DESCRIPTOR;
	else if (m->quarantined == 32 || h->fault == MODEL_FAULT_STARVE)
		status = GOBLINDMA_E_STARVED, cookie = 0, m->quarantined = 32;
	else if (h->fault == MODEL_FAULT_DDR || !model_card(m, card, len))
		status = GOBLINDMA_E_DDR; /* a refused lease is a DDR error per line */
	h->fault = MODEL_FAULT_NONE;
	if (!status) {
		uint8_t *hp = iova(m, host, len, c == GOBLINDMA_H2C ? GOBLINDMA_DEV_READ : GOBLINDMA_DEV_WRITE), *cp = model_card(m, card, len);
		/* unmapped host: a read gets UR (status 2); posted writes are
		 * dropped by the IOMMU and the descriptor completes */
		if (!hp && c == GOBLINDMA_H2C) status = GOBLINDMA_E_COMPLETION;
		if (!status && c == GOBLINDMA_H2C)
			memcpy(cp, hp, len);
		else if (!status && hp)
			memcpy(hp, cp, len);
        if (!status) m->lines += len / 64;
	}
	h->sq_head = (h->sq_head + 1U) & (sq_n - 1U);
	uint8_t *e = iova(m, ((uint64_t)h->cq_hi << 32 | h->cq_lo) + 16ULL * h->cq_tail, 16, GOBLINDMA_DEV_WRITE);
	if (!e)
		return 0;
	uint32_t bytes = status ? 0 : len, dw1 = cookie | (uint32_t)status << 16, dw2 = h->sq_head | h->phase << 16, dw3 = 0;
    switch (m->corrupt) {
    case MODEL_CQ_HEAD: dw2 ^= 1; break; case MODEL_CQ_STATUS: dw1 = cookie | 6U << 16; break;
    case MODEL_CQ_RESERVED2: dw2 |= 1U << 17; break; case MODEL_CQ_RESERVED3: dw3 = 1; break;
    case MODEL_CQ_COOKIE: dw1 ^= 1; break; case MODEL_CQ_BYTES: bytes++; break;
    case MODEL_CQ_ERROR_COOKIE: dw1 = 1U << 16 | (uint16_t)(cookie + 1); bytes = 0; break;
    case MODEL_CQ_ERROR_BYTES: dw1 = 1U << 16 | cookie; bytes = 1; break;
    default: break;
    }
    m->corrupt = MODEL_CQ_NONE;
    put32(e, bytes);
	put32(e + 4, dw1);
	put32(e + 12, dw3);
	__atomic_thread_fence(__ATOMIC_RELEASE);
	put32(e + 8, dw2); /* phase last */
	h->cq_tail = (h->cq_tail + 1U) & (cq_n - 1U);
	if (!h->cq_tail)
		h->phase ^= 1U;
	h->completed++;
    if ((h->msi & 0x100) && (h->msi & 31) < m->irq_count && m->irq_fds[h->msi & 31] >= 0 && ((fc & 1) || status)) { uint64_t one = 1; (void)write(m->irq_fds[h->msi & 31], &one, sizeof(one)); }
	if (status) {
		h->stopped = 1;
		h->error = status | (uint32_t)cookie << 16;
		/* H2C with prefetch: the next descriptor may already be writing */
		stop_record(m, c, status, prefetch_on(m, c) && c == GOBLINDMA_H2C && h->fetch != h->sq_head ? 1U : 0U);
	}
	if (!prefetch_on(m, c)) h->fetch = h->sq_head;
	return 1;
}

/* The BAR2 test producer's GO (goblindma_seq_tp.sv, goblindma_seq_in.sv):
 * the offer is checked against its grant and, when accepted, runs at once
 * like a host descriptor but completes to the test sink. */
static void tp_go(struct model *m)
{
	m->tp_go = (m->tp_go + 1U) & 0xffU;
	if (!(m->policy & GOBLINDMA_POLICY_TP))
		return;                                         /* not selected: never offered */
	int c = (int)((m->tp[5] >> 12) & 1U);
	struct mchan *h = &m->ch[c];
	if (m->ctrl & (GOBLINDMA_CTRL_RESET(c) | GOBLINDMA_CTRL_ENGINE_RESET)) {
		m->tp_cancel = (m->tp_cancel + 1U) & 0xffU;     /* a reset in progress cancels it */
		return;
	}
	if (!(m->policy & GOBLINDMA_POLICY_SEQ(c)) || !(m->ctrl & GOBLINDMA_CTRL_ENABLE(c)) || h->stopped) {
		m->tp_pend[c] = 1;   /* as on the card: the offer waits until a reset or deselect cancels it */
		return;
	}
	m->tp_taken = (m->tp_taken + 1U) & 0xffU;
	const uint32_t *g = m->grant[4 * c + ((m->tp[5] >> 8) & 3U)];
	uint64_t host = (uint64_t)m->tp[1] << 32 | m->tp[0], card = m->tp[2];
	uint32_t len = m->tp[3], fc = m->tp[4];
	uint64_t hbase = (uint64_t)g[3] << 32 | g[2], hend = (uint64_t)g[5] << 32 | g[4];
	unsigned reason = 0, status = 0;
	if (!(g[0] & 1U)) reason = 1;
	else if (((g[0] >> 8) & 0xffU) != (m->tp[5] & 0xffU) || g[1] != m->tp[6]) reason = 2;
	else if ((host | card) & 4095U || !len || len % 256U || len > GOBLINDMA_LEN_MAX || (fc & 0xfffeU) ||
		 host + len < host || card + len > (1ULL << 32)) reason = 3;
	else if (host < hbase || host + len > hend) reason = 4;
	else if (card < (uint64_t)g[6] << 12 || card + len > (uint64_t)g[7] << 12) reason = 5;
	if (reason) {
		status = GOBLINDMA_SEQ_REFUSED;
		m->sv[c].refused = (m->sv[c].refused + 1U) & 0xffffU;
		m->sv[c].reason = reason;
	} else {
		uint8_t *hp = iova(m, host, len, c == GOBLINDMA_H2C ? GOBLINDMA_DEV_READ : GOBLINDMA_DEV_WRITE), *cp = model_card(m, card, len);
		if (!cp) status = GOBLINDMA_E_DDR;
		else if (!hp) status = GOBLINDMA_E_COMPLETION;
		else if (c == GOBLINDMA_H2C) memcpy(cp, hp, len);
		else memcpy(hp, cp, len);
		if (!status) m->lines += len / 64;
		else {
			uint32_t sq_n = 1U << h->sq_size;
			h->stopped = 1;
			h->error = status | (fc >> 16) << 16;
			h->stop_gen = (h->stop_gen + 1U) & 0xffU;
			h->stop[0] = 1U | h->stop_gen << 8 | status << 16 | 1U << 19;
			h->stop[1] = h->sq_head;
			h->stop[2] = h->sq_head | (prefetch_on(m, c) ? h->fetch : h->sq_head) << 16;
			(void)sq_n;
		}
	}
	m->sv[c].records = (m->sv[c].records + 1U) & 0xffffU;
	m->sv[c].status = status;
	m->sv[c].bytes = status ? 0 : len;
	m->sv[c].idw = (m->tp[5] & 0xffU) | ((m->tp[5] >> 16) & 3U) << 16;
	m->sv[c].epoch = m->tp[6]; m->sv[c].job = m->tp[7]; m->sv[c].seqn = m->tp[8];
}

static int check(struct model *m, int bar, uint32_t off)
{
	if ((bar != 0 && bar != 2) || (off & 3U) || off >= BAR_BYTES) {
		violation(m, "BAR access not aligned 32-bit inside the BAR");
		return -1;
	}
	return 0;
}

/* Model the persona's window and its effects on the same DDR storage used
 * by DMA. One line advances per status poll. Cycles are model ticks. */
static void role_ddr_tick(struct model *m)
{
	struct mrole_ddr *r = &m->role_ddr;
	if (r->status != 1U) return;
	uint32_t line = r->base + r->offset, page = line >> 6;
	uint8_t *card = model_card(m, (uint64_t)line * 64U, 64U);
	uint32_t pattern[16];
	for (unsigned i = 0; i < 16; i++)
		pattern[i] = htole32(r->seed ^ line ^ (0x9e3779b9U * (i + 1U)));
	m->role_ddr_lines++;
	/* Shell lookup field now counts lines issued to the shared lease. */
	m->role_ddr_lookups++;
	r->cycles++;
	if (r->lease[r->writing] != page) {
		r->lease[r->writing] = card ? page : UINT32_MAX;
	}
	if (!card) {
		m->role_ddr_refusals++;
		if (!r->writing) r->refusals++;
	}
	if (!card || (!r->writing && memcmp(card, pattern, sizeof(pattern)))) {
		if (!r->errors) r->first_error = line;
		r->errors++;
	} else if (r->writing) {
		memcpy(card, pattern, sizeof(pattern));
	}
	if (!r->writing || r->mode == GOBLINDMA_ROLE_DDR_WRITE) r->done++;
	if (++r->offset == r->length) {
		if (r->writing && r->mode == GOBLINDMA_ROLE_DDR_CHECK) {
			r->writing = 0;
			r->offset = 0;
		} else {
			r->status = 2U;
		}
	}
}

static uint32_t role_ddr_rd(struct model *m, unsigned word)
{
	struct mrole_ddr *r = &m->role_ddr;
	switch (word) {
	case GOBLINDMA_ROLE_DDR_BASE_LINE: return r->base;
	case GOBLINDMA_ROLE_DDR_LENGTH: return r->length;
	case GOBLINDMA_ROLE_DDR_SEED: return r->seed;
	case GOBLINDMA_ROLE_DDR_STATUS: role_ddr_tick(m); return r->status;
	case GOBLINDMA_ROLE_DDR_DONE: return r->done;
	case GOBLINDMA_ROLE_DDR_ERRORS: return r->errors;
	case GOBLINDMA_ROLE_DDR_REFUSALS: return r->refusals;
	case GOBLINDMA_ROLE_DDR_FIRST_ERROR: return r->first_error;
	case GOBLINDMA_ROLE_DDR_CYCLES: return r->cycles;
	default: return 0;
	}
}

static void role_ddr_wr(struct model *m, unsigned word, uint32_t value)
{
	struct mrole_ddr *r = &m->role_ddr;
	if (r->status == 1U) return;
	switch (word) {
	case GOBLINDMA_ROLE_DDR_BASE_LINE: r->base = value & 0x3ffffffU; break;
	case GOBLINDMA_ROLE_DDR_LENGTH: r->length = value & 0x7ffffffU; break;
	case GOBLINDMA_ROLE_DDR_SEED: r->seed = value; break;
	case GOBLINDMA_ROLE_DDR_START:
		if (!(value & 1U)) break;
		r->offset = r->done = r->errors = r->refusals = r->first_error = r->cycles = 0;
		r->mode = (value >> 1) & 3U;
		r->writing = r->mode != GOBLINDMA_ROLE_DDR_READ;
		r->status = value <= 5U && r->length && r->length <= (1U << 26) - r->base ? 1U : 6U;
		break;
	default: break;
	}
}

static uint32_t m_rd(void *ctx, int bar, uint32_t off)
{
	struct model *m = ctx;
	if (check(m, bar, off) < 0 || m->dead)
		return 0xffffffffU;
	if (bar == 0) {
		static const uint32_t header[] = {0x50544143U, 8U, 64U, 4096U, 0x100U, 9U, 16U, 0x300U};
		if (off < 32U)
			return header[off / 4U];
		switch (off) {
		case 0x300U: return m->ddr_not_ready ? 0U : (1U << 9) | (1U << 10);
		case 0x32cU: return m->map_page;
		case 0x330U:
			return m->map_page >= FIRST_PAGE && m->map_page < FIRST_PAGE + NPAGES &&
			       m->owned[m->map_page - FIRST_PAGE] ? 0U : 1U;
		case 0x348U: return m->alloc_status;
		case 0x34cU: return m->alloc_result_id;
		case 0x354U: return m->alloc_page;
		case 0x30cU: return m->ev_count;
		case 0x318U: return m->ev_rejected;
		case 0x31cU: return m->ev_seq;
		case 0x324U: return m->ev_test_accepted;
		case 0x400U: case 0x404U: case 0x408U: case 0x40cU:
			return m->ev_count ? m->ev[0][(off - 0x400U) / 4U] : 0U;
		default: break;
		}
		if (!m->pr || off < 0x8000U) return 0;
		if (m->pr_version >= 4U) switch (off) {
		case GOBLINDMA_PR_ROLE_DDR_LINES: return m->role_ddr_lines;
		case GOBLINDMA_PR_ROLE_DDR_REFUSE:
			return (uint32_t)m->role_ddr_lookups << 16 | m->role_ddr_refusals;
		case GOBLINDMA_PR_ROLE_DDR_STALL: return 0;
		default: break;
		}
		if (off >= 0xc000U) {
			if (!(pr_status(m) & 0x40U)) return 0xffffffffU;
			if (m->role_id == GOBLINDMA_ROLE_DDR_ID && off >= GOBLINDMA_ROLE_BASE + 8U)
				return role_ddr_rd(m, (off - GOBLINDMA_ROLE_BASE) / 4U);
			switch ((off - 0xc000U) / 4U) {
			case 0: return m->role_id;
			case 1: return m->role_id == 0x524f4c41U ? 2U : 1U;  /* A is the version 2 probe */
			case 2: return m->role_a;
			case 3: return m->role_b;
			case 4: return m->role_id == 0x524f4c42U ? m->role_a ^ m->role_b : m->role_a + m->role_b;
			default: return 0;
			}
		}
		switch (off - 0x8000U) {
		case 0x00: return 0x50525348U;
		case 0x04: return m->pr_version << 16 | 0x0200U;
		case 0x08: return m->pr_hold;
		case 0x0c: return pr_status(m);
		case 0x14: return m->pr_words;
		case 0x18: return m->pr_rej;
		case 0x1c: return m->pr_fail << 16 | m->pr_ok;
		case 0x20: return m->pr_ok ? 1000U : 0U;
        case 0x34: return m->pr_version >= 5U ? m->role_clock_cfg : 0;
        case 0x38: return m->role_clock_ctrl;
        case 0x3c:
            if (m->pr_version < 5U) return 0;
            if (m->role_clock_delay && m->role_clock_fault != 1) m->role_clock_delay--;
            return (m->pr_hold ? 8U : 0U) | (m->role_clock_delay ? 2U : 17U) |
                ((m->role_mhz * (m->role_clock_fault == 2 ? 1020U : 1000U)) << 12);
        case 0x40: return m->role_clock_reject;
		default: return 0;
		}
	}
	m->bar2_reads++;
	if (off >= 0x900U && off < 0xa00U)
		return m->grant[(off - 0x900U) / 0x20U][(off & 0x1fU) / 4U];
	if (off >= GOBLINDMA_REG_TP && off < GOBLINDMA_REG_TP_GO)
		return m->tp[(off - GOBLINDMA_REG_TP) / 4U];
	if (off == GOBLINDMA_REG_TP_GO)
		return m->tp_go | m->tp_taken << 8 | m->tp_cancel << 16;
	if (off >= GOBLINDMA_REG_SEQ_STATUS(0) && off < GOBLINDMA_REG_SEQ_STATUS(2)) {
		int c = (int)((off - GOBLINDMA_REG_SEQ_STATUS(0)) / 0x20U);
		switch (off & 0x1fU) {
		case 0x00: return m->sv[c].records | m->sv[c].refused << 16;
		case 0x04: return m->sv[c].status | m->sv[c].reason << 16;
		case 0x08: return m->sv[c].bytes;
		case 0x0c: return m->sv[c].idw;
		case 0x10: return m->sv[c].epoch;
		case 0x14: return m->sv[c].job;
		case 0x18: return m->sv[c].seqn;
		default: return 0;
		}
	}
	if (off >= 0x100U && off < 0x180U) {
		const struct mchan *h = &m->ch[(off - 0x100U) / 0x40U];
		switch (off & 0x3fU) {
		case 0x00: return h->sq_lo;
		case 0x04: return h->sq_hi;
		case 0x08: return h->sq_size;
		case 0x0c: return h->cq_lo;
		case 0x10: return h->cq_hi;
		case 0x14: return h->cq_size;
		case 0x18: return h->msi;
		case 0x20: return h->sq_tail;
		case 0x24: return h->cq_head;
		case 0x28: return h->error;
		case 0x2c: return h->sq_head;
		case 0x30: return h->cq_tail;
		case 0x34: return h->fault_word;
		default: return 0;
		}
	}
	switch (off) {
	case GOBLINDMA_REG_ID: return m->wrong_id ? 0x12345678U : GOBLINDMA_ID_VALUE;
	case GOBLINDMA_REG_VERSION: return 0x00010007U;
	case GOBLINDMA_REG_CAPS: return 2U | 32U << 4 | (uint32_t)!!(m->command & PCI_COMMAND_MASTER) << 19;
	case GOBLINDMA_REG_FEATURES: return 0x1020047fU;  /* [4]: ECC CSR registers, [5]: 2.5 extension, [6]: event MSI */
	case GOBLINDMA_REG_EVENT_MSI: return m->evt_requests << 24 | (uint32_t)(m->ev_count != 0) << 16 | m->evt_reg;
	case GOBLINDMA_REG_EXT_ID: return GOBLINDMA_EXT_ID_VALUE;
	case GOBLINDMA_REG_EXT_VERSION: return 2U;
	case GOBLINDMA_REG_EXT_CAPS: return GOBLINDMA_EXT_CAP_ROLE | GOBLINDMA_EXT_CAP_BATCH | GOBLINDMA_EXT_CAP_COUNTERS | GOBLINDMA_EXT_CAP_PREFETCH | GOBLINDMA_EXT_CAP_SEQ | GOBLINDMA_EXT_CAP_STOPREC;
	case GOBLINDMA_REG_EXT_CURSORS(0): case GOBLINDMA_REG_EXT_CURSORS(1): {
		const struct mchan *h = &m->ch[(off - 0x820U) / 0x10U];
		return (prefetch_on(m, (int)((off - 0x820U) / 0x10U)) ? h->fetch : h->sq_head) | h->sq_head << 16;
	}
	case GOBLINDMA_REG_EXT_QUEUE(0): case GOBLINDMA_REG_EXT_QUEUE(1): {
		const struct mchan *h = &m->ch[(off - 0x824U) / 0x10U];
		return prefetch_on(m, (int)((off - 0x824U) / 0x10U)) ? (h->fetch - h->sq_head) & ((1U << h->sq_size) - 1U) : 0U;
	}
	case GOBLINDMA_REG_EXT_STOP(0): case GOBLINDMA_REG_EXT_STOP(0) + 4: case GOBLINDMA_REG_EXT_STOP(0) + 8:
	case GOBLINDMA_REG_EXT_STOP(1): case GOBLINDMA_REG_EXT_STOP(1) + 4: case GOBLINDMA_REG_EXT_STOP(1) + 8:
		return m->ch[(off - 0x880U) / 0x20U].stop[((off - 0x880U) & 0x1fU) / 4U];
	case GOBLINDMA_REG_EXT_POLICY: return m->policy;
	case GOBLINDMA_REG_EXT_BATCH: return m->batch;
	case GOBLINDMA_REG_ROLE_BATCH: return m->role_batch;
	case GOBLINDMA_REG_C2H_BATCH: return m->c2h_batch;
	case GOBLINDMA_REG_EXT_IDLE: return m->idle;
	case GOBLINDMA_REG_EXT_REJECTS: return m->ext_rejects;
	case GOBLINDMA_REG_EXT_ARB(1): return m->lines / 2U;  /* model: half the lines are writes */
    case GOBLINDMA_REG_RESET_STATUS:
        if (m->pending && !m->never_ack && !(m->ch[0].fault_word & 0x100) && !(m->ch[1].fault_word & 0x100) && m->reset_polls++ >= m->delay) {
            unsigned p = m->pending; m->pending = 0;
            for (int c=0;c<2;c++) if (p & (GOBLINDMA_CTRL_RESET(c)|GOBLINDMA_CTRL_ENGINE_RESET)) { channel_reset(m,c); m->generation[c] = (m->generation[c]+1)&15; }
            if (p & GOBLINDMA_CTRL_ENGINE_RESET) m->generation[2] = (m->generation[2]+1)&15;
        }
        return m->generation[0] | m->generation[1]<<4 | m->generation[2]<<8;
    case GOBLINDMA_REG_DDR_LINES: return m->lines;
    case GOBLINDMA_REG_DDR_ACTIVE: return m->lines;
    case GOBLINDMA_REG_LEASE: return m->lines / 64;
    case GOBLINDMA_REG_CTRL: return m->ctrl;
	case GOBLINDMA_REG_STATUS: {
		uint32_t s = (32U - m->quarantined) << 24 | m->quarantined << 16;
		for (int c = 0; c < GOBLINDMA_CHANNELS; ++c) {
			const struct mchan *h = &m->ch[c];
			int idle = h->stopped || h->sq_head == (h->sq_tail & ((1U << h->sq_size) - 1U)) ||
				   !(m->ctrl & GOBLINDMA_CTRL_ENABLE(c));
			s |= (uint32_t)(idle && !m->never_idle) << c | (h->error & 7U) << (4 + 4 * c);
		}
		return s | (uint32_t)!m->never_idle << 2;
	}
	case GOBLINDMA_REG_CTRL_COUNTERS: return m->dropped;
	default: return 0;
	}
}

static void m_wr(void *ctx, int bar, uint32_t off, uint32_t v)
{
	struct model *m = ctx;
	if (check(m, bar, off) < 0 || m->dead)
		return;
	if (bar == 0) {
		switch (off) {
		case 0x32cU: m->map_page = v & 0xfffffU; break;
		case 0x340U: m->alloc_req = v; break;
		case 0x344U:
			if (v == 0x414c4c4fU && m->next_page < FIRST_PAGE + NPAGES) {
				m->alloc_page = m->next_page++;
				m->owned[m->alloc_page - FIRST_PAGE] = 1;
				m->alloc_result_id = m->alloc_req;
				m->alloc_status = 1U | 2U | 1U << 4;
			}
			break;
		case 0x358U: m->alloc_status &= ~(1U << 4); break;
		case 0x314U:
			if (m->ev_count && v == m->ev[0][0]) {
				memmove(m->ev[0], m->ev[1], (m->ev_count - 1U) * sizeof(m->ev[0]));
				m->ev_count--;
				ev_update(m);
			} else m->ev_rejected++;
			break;
		case 0x320U:
			if (v == 0x54534554U && m->ev_count == 0) { m->ev_test_accepted++; ev_push(m, 0x000000feU, 0x45565454U); }
			break;
		default: break;
		}
		if (!m->pr || off < 0x8000U) return;
		if (off >= 0xc000U) {
			if (!(pr_status(m) & 0x40U)) return;
			if (m->role_id == GOBLINDMA_ROLE_DDR_ID) {
				role_ddr_wr(m, (off - GOBLINDMA_ROLE_BASE) / 4U, v);
				return;
			}
			if (off == 0xc008U) m->role_a = v;
			if (off == 0xc00cU) m->role_b = v;
			return;
		}
        if (m->pr_version >= 5U && (off == GOBLINDMA_PR_ROLE_CLK_CFG || off == GOBLINDMA_PR_ROLE_CLK_CTRL)) {
            if (!m->pr_hold || m->role_clock_delay ||
                (off == GOBLINDMA_PR_ROLE_CLK_CFG && (v < 150U || v > 400U || v % 5U)) ||
                (off == GOBLINDMA_PR_ROLE_CLK_CTRL && (v != 1U && v != 3U))) {
                m->role_clock_reject++; return;
            }
            if (off == GOBLINDMA_PR_ROLE_CLK_CFG) m->role_clock_cfg = v;
            else {
                m->role_mhz = v & 2U ? m->role_clock_cfg : 200U;
                m->role_clock_ctrl = v & 2U; m->role_clock_delay = 8;
            }
            return;
        }
		if (off == 0x8008U) {
			uint32_t okbits = m->pr_version >= 3 ? 0x01010301U : 0x01010101U;
			if ((v & ~okbits) || ((v & 0x100U) && m->pr_busy) || ((v & 0x200U) && !(v & 0x100U))) {
				m->pr_rej += 1U << 16; return;
			}
			m->pr_hold = v & 1U;
			if (m->pr_hold || (v & 0x1000100U)) {
				m->role_ddr = (struct mrole_ddr){0};
				m->role_ddr.lease[0] = m->role_ddr.lease[1] = UINT32_MAX;
			}
			if (v & 0x10000U) { m->pr_ok = m->pr_fail = m->pr_rej = m->pr_words = 0; }
			if (v & 0x1000000U) { if (m->pr_busy) m->pr_fail++; m->pr_busy = 0; m->pr_valid = 0; m->pr_code = 0; }
			else if (v & 0x100U) {
				m->pr_busy = 1; m->pr_code = 4; m->pr_valid = 0; m->pr_words = 0; m->role_a = m->role_b = 0;
				m->pr_dbl = (v >> 9) & 1U;
			}
		} else if (off == 0x8010U) {
			if (!m->pr_busy) { m->pr_rej++; return; }
			/* the persona stand-in: word i of a model RBF is 0xb0000000 + i */
			if (v != 0xb0000000U + m->pr_words) m->pr_bad_word++;
			m->pr_words++;
			if (m->pr_fail_at && m->pr_words == m->pr_fail_at) { m->pr_busy = 0; m->pr_code = m->pr_fail_code; m->pr_fail++; }
			/* alt_pr: a single-pass load ends at the first PR_DONE (for a
			 * double-PR persona, after its first pass: memory contents not
			 * loaded); a double-pass load of a single-pass persona waits
			 * for a second pass that never comes. */
			else if (m->pr_words == (m->pr_pass1 && !m->pr_dbl ? m->pr_pass1 : m->pr_expect) &&
				 (!m->pr_dbl || m->pr_pass1)) {
				m->pr_busy = 0; m->pr_code = 5; m->pr_valid = 1; m->pr_ok++; m->role_id = m->pr_next_id;
			}
		}
		return;
	}
	if (off == GOBLINDMA_REG_EVENT_MSI) {
		if ((v & ~0x11fU) == 0 && (!(v & 0x100U) || (v & 31U) < 4U)) { m->evt_reg = v; ev_update(m); }
		else m->dropped++;
		return;
	}
	if (off >= 0x100U && off < 0x180U) {
		int c = (int)((off - 0x100U) / 0x40U);
		struct mchan *h = &m->ch[c];
		uint32_t r = off & 0x3fU;
        if ((r == 0x20 || r == 0x24) && (m->ctrl & (GOBLINDMA_CTRL_RESET(c)|GOBLINDMA_CTRL_ENGINE_RESET))) { m->dropped++; return; }
		if (r <= 0x18 && (m->ctrl & GOBLINDMA_CTRL_ENABLE(c))) {
			m->dropped++;
			return;
		}
		switch (r) {
		case 0x00: h->sq_lo = v; break;
		case 0x04: h->sq_hi = v; break;
		case 0x08: h->sq_size = v & 0xfU; break;
		case 0x0c: h->cq_lo = v; break;
		case 0x10: h->cq_hi = v; break;
		case 0x14: h->cq_size = v & 0xfU; break;
		case 0x18: h->msi = v & 0x11fU; break;
		case 0x20:
			if (v >= (1U << h->sq_size))
				h->fault_word = 2, h->stopped = 1;
			h->sq_tail = v;
			break;
		case 0x24:
			if (v >= (1U << h->cq_size) || ((v - h->cq_head) & ((1U << h->cq_size)-1U)) > ((h->cq_tail - h->cq_head) & ((1U << h->cq_size)-1U)))
				h->fault_word = 3, h->stopped = 1;
			h->cq_head = v;
			break;
		default: break;
		}
		return;
	}
	if (off >= 0x900U && off < 0xa00U) {
		/* grants: only while that channel is disabled; low bits must be zero */
		uint32_t *g = m->grant[(off - 0x900U) / 0x20U], w = (off & 0x1fU) / 4U;
		static const uint32_t keep[8] = {0xff01U, ~0U, ~0xfffU, ~0U, ~0xfffU, ~0U, 0xfffffU, 0x1fffffU};
		if ((m->ctrl & GOBLINDMA_CTRL_ENABLE((off - 0x900U) / 0x80U)) || (v & ~keep[w])) m->ext_rejects++;
		else g[w] = v;
		return;
	}
	if (off >= GOBLINDMA_REG_TP && off < GOBLINDMA_REG_TP_GO) { m->tp[(off - GOBLINDMA_REG_TP) / 4U] = v; return; }
	if (off == GOBLINDMA_REG_TP_GO) { tp_go(m); return; }
	if ((off >= GOBLINDMA_REG_EXT_POLICY && off <= GOBLINDMA_REG_EXT_IDLE) || off == GOBLINDMA_REG_ROLE_BATCH || off == GOBLINDMA_REG_C2H_BATCH) {
		/* as goblindma_ctrl.sv: only with both channels disabled and idle, in
		 * range; a sequencer bit needs a valid grant on that channel */
		int seq_ok = 1;
		for (int c = 0; c < GOBLINDMA_CHANNELS; c++)
			if ((v & GOBLINDMA_POLICY_SEQ(c)) && !((m->grant[4 * c][0] | m->grant[4 * c + 1][0] | m->grant[4 * c + 2][0] | m->grant[4 * c + 3][0]) & 1U))
				seq_ok = 0;
		int ok = !(m->ctrl & 3U) && (off == GOBLINDMA_REG_EXT_POLICY ? !(v & ~GOBLINDMA_POLICY_VALID) && seq_ok :
					   off != GOBLINDMA_REG_EXT_IDLE ? v >= 1U && v <= 128U : v <= 255U);
		if (!ok) m->ext_rejects++;
		else if (off == GOBLINDMA_REG_EXT_POLICY) {
			m->policy = v;
			if (!(v & GOBLINDMA_POLICY_TP))
				for (int c = 0; c < 2; c++) if (m->tp_pend[c]) { m->tp_pend[c] = 0; m->tp_cancel = (m->tp_cancel + 1U) & 0xffU; }
		}
		else if (off == GOBLINDMA_REG_EXT_BATCH) m->c2h_batch = m->batch = v;
		else if (off == GOBLINDMA_REG_ROLE_BATCH) m->role_batch = v;
		else if (off == GOBLINDMA_REG_C2H_BATCH) m->c2h_batch = v;
		else m->idle = v;
		return;
	}
	if (off == GOBLINDMA_REG_CTRL) {
        uint32_t rising = v & ~m->ctrl & 0x10300U, en_rising = v & ~m->ctrl & 3U;
        m->ctrl = v & 0x10303U;
        for (int c=0;c<2;c++) if (en_rising & GOBLINDMA_CTRL_ENABLE(c)) m->ch[c].stop[0] = m->ch[c].stop[1] = m->ch[c].stop[2] = 0;
        if (rising) {
            m->pending = rising; m->reset_polls = 0;
            for (int c=0;c<2;c++) if (rising & (GOBLINDMA_CTRL_RESET(c)|GOBLINDMA_CTRL_ENGINE_RESET)) {
                struct mchan *h = &m->ch[c];
                if (m->tp_pend[c]) { m->tp_pend[c] = 0; m->tp_cancel = (m->tp_cancel + 1U) & 0xffU; }
                if (!h->stopped) stop_record(m, c, 0, h->abort_mid && h->sq_head != (h->sq_tail & ((1U << h->sq_size) - 1U)) ? 1U : 0U);
                h->abort_mid = 0;
                h->sq_tail = h->cq_head = 0;
            }
        }
        for (int c=0;c<2;c++) if ((v & GOBLINDMA_CTRL_ENABLE(c)) && !(v & (GOBLINDMA_CTRL_RESET(c)|GOBLINDMA_CTRL_ENGINE_RESET))) {
            struct mchan *h=&m->ch[c];
            if (!h->sq_size || !h->cq_size || (h->sq_lo & 4095) || (h->cq_lo & 4095) || ((h->msi & 0x100) && (h->msi & 31) >= 4)) h->fault_word=1, h->stopped=1;
            else if (h->sq_tail >= (1U<<h->sq_size)) h->fault_word=2, h->stopped=1;
            else if (h->cq_head >= (1U<<h->cq_size)) h->fault_word=3, h->stopped=1;
        }
    }
}

static int m_cfg_read(void *ctx, uint32_t off, void *buf, size_t n)
{
	struct model *m = ctx;
	uint8_t space[256] = {0};
	if (m->dead) {
		memset(buf, 0xff, n);
		return 0;
	}
	put32(space, 0x00011172U);
	space[PCI_COMMAND] = (uint8_t)m->command;
	space[PCI_COMMAND + 1] = (uint8_t)(m->command >> 8);
	space[PCI_STATUS] = PCI_STATUS_CAP_LIST;
	space[PCI_CAPABILITY_LIST] = 0x80;
	space[0x80] = PCI_CAP_ID_EXP;
	if (off + n > sizeof(space))
		return -1;
	memcpy(buf, space + off, n);
	return 0;
}

static int m_cfg_write(void *ctx, uint32_t off, const void *buf, size_t n)
{
	struct model *m = ctx;
	if (off == PCI_COMMAND && n == 2) {
		uint16_t v;
		memcpy(&v, buf, 2);
		m->command = le16toh(v);
		return 0;
	}
	violation(m, "config write other than the command register");
	return -1;
}

static int m_map(void *ctx, void *va, uint64_t a, size_t len, unsigned dir)
{
	struct model *m = ctx;
	if (m->nmaps == MAX_MAPS || (a & 4095U) || ((uintptr_t)va & 4095U))
		return -1;
	for (unsigned i = 0; i < m->nmaps; ++i)
		if (a < m->maps[i].iova + m->maps[i].len && m->maps[i].iova < a + len) {
			violation(m, "overlapping IOVA mapping");
			return -1;
		}
	m->maps[m->nmaps].va = va;
	m->maps[m->nmaps].iova = a;
	m->maps[m->nmaps].len = len;
	m->maps[m->nmaps].dir = dir;
	m->nmaps++;
	return 0;
}

static int m_unmap(void *ctx, uint64_t a, size_t len)
{
	struct model *m = ctx;
	if (m->unmap_fail) { m->unmap_fail = 0; return -1; }
	if (m->command & PCI_COMMAND_MASTER)
		violation(m, "IOVA unmapped with bus mastering on");
	for (unsigned i = 0; i < m->nmaps; ++i)
		if (m->maps[i].iova == a && m->maps[i].len == len) {
			m->maps[i] = m->maps[--m->nmaps];
			return 0;
		}
	violation(m, "unmap of an unknown IOVA range");
	return -1;
}

static void m_pause(void *ctx, unsigned us)
{
	struct model *m = ctx;
	/* The card advances while the host waits: one descriptor per channel
	 * per 10 us, at least one per call. */
	for (unsigned t = 0; t <= us / 10U && !m->dead; ++t)
		for (int c = 0; c < GOBLINDMA_CHANNELS; ++c)
			(void)step(m, c);
}

static int m_irq(void *ctx, const int *fds, unsigned count) { struct model *m=ctx; if (count > 4) return -1; memcpy(m->irq_fds,fds,count*sizeof(*fds)); m->irq_count=count; return 0; }

static const struct goblindma_ops ops = {
	.rd = m_rd, .wr = m_wr, .cfg_read = m_cfg_read, .cfg_write = m_cfg_write,
	.dma_map = m_map, .dma_unmap = m_unmap, .pause_us = m_pause, .irq_set = m_irq,
	.bar0_bytes = BAR_BYTES, .bar2_bytes = BAR_BYTES,
};

const struct goblindma_ops *model_ops(void) { return &ops; }
