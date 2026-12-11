/*
 * libgoblindma: Linux VFIO userspace library for the Catapult video DMA
 * (docs/GOBLINDMA_SPEC.md, docs/GOBLINDMA_CTRL.md, docs/GOBLINDMA_PLATFORM.md,
 * docs/GOBLINDMA_HOST.md).
 *
 * Model: two channels, H2C (0: host frames to card DDR) and C2H (1: card DDR
 * to host bitstream). Each has a submission ring and a completion ring in
 * host memory, NVMe style. The host writes descriptors and rings SQ_TAIL; the
 * card writes completion entries with a phase bit; the host polls memory and
 * returns CQ space with CQ_HEAD. No card register is read on the fast path.
 *
 * Safety rules (as the earlier Gen3 tools, docs/GEN3_DMA_HOST_TOOL.md):
 *  - every BAR access is one aligned 32-bit load or store;
 *  - an all-ones read of a register that cannot be all ones means a dead
 *    endpoint: the handle stops all device access (goblindma_dead());
 *  - bus mastering is on only between goblindma_start() and goblindma_stop();
 *  - host buffers and IOVA mappings are released only when the card can no
 *    longer reference them: channels disabled, the engine idle (no
 *    outstanding tags), bus mastering off and no transaction pending. When
 *    that cannot be shown, the handle is "uncertain" (goblindma_uncertain()) and
 *    goblindma_close() keeps every mapping and buffer; the caller must keep the
 *    process alive until the endpoint is isolated.
 *  - no flash, EEPROM or I2C access.
 *
 * Not thread-safe: one thread per handle (or per channel with external
 * locking around goblindma_* calls).
 */
#ifndef GOBLINDMA_H
#define GOBLINDMA_H

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#ifdef __cplusplus
extern "C" {
#endif

enum { GOBLINDMA_DEV_READ = 1, GOBLINDMA_DEV_WRITE = 2 };

enum { GOBLINDMA_H2C = 0, GOBLINDMA_C2H = 1, GOBLINDMA_CHANNELS = 2 };

/* BAR2 register map (hardware/goblindma/rtl/goblindma_ctrl.sv header). */
#define GOBLINDMA_REG_ID            0x000U /* "GDMA" */
#define GOBLINDMA_REG_VERSION       0x004U
#define GOBLINDMA_REG_CAPS          0x008U
#define GOBLINDMA_REG_BUSDEV        0x00cU
#define GOBLINDMA_REG_CTRL          0x010U
#define GOBLINDMA_REG_STATUS        0x014U
#define GOBLINDMA_REG_STRAY_EVENTS  0x018U
#define GOBLINDMA_REG_CTRL_COUNTERS 0x01cU
#define GOBLINDMA_REG_EDGE_LO       0x020U
#define GOBLINDMA_REG_EDGE_HI       0x024U
#define GOBLINDMA_REG_CREDITS0      0x028U
#define GOBLINDMA_REG_CREDITS1      0x02cU
#define GOBLINDMA_REG_CREDITS2      0x030U
#define GOBLINDMA_REG_BAR0_TIMEOUTS 0x034U
#define GOBLINDMA_REG_FEATURES      0x038U
#define GOBLINDMA_REG_RESET_STATUS  0x03cU
#define GOBLINDMA_REG_DDR_LINES     0x040U
#define GOBLINDMA_REG_DDR_STALL     0x044U
#define GOBLINDMA_REG_DDR_ACTIVE    0x048U
#define GOBLINDMA_REG_LEASE         0x04cU
#define GOBLINDMA_REG_FASTPATH_STALL 0x050U
/* DDR controller ECC CSRs (FEATURES[4]), a snapshot polled about every 0.3 ms:
 * ECC_STATUS [0] SBE sticky, [1] DBE sticky, [2] correction dropped,
 * [15:8] SBE count, [23:16] DBE count, [31:24] dropped count;
 * ECC_READER [15:0] sweeps, [16] valid, [17] CSR read timeout (sticky). */
#define GOBLINDMA_REG_ECC_CONTROL   0x054U /* controller CSR 0x130 */
#define GOBLINDMA_REG_ECC_STATUS    0x058U /* 0x131 */
#define GOBLINDMA_REG_ECC_ERR_ADDR  0x05cU /* 0x132: last SBE/DBE address */
#define GOBLINDMA_REG_ECC_DROP_ADDR 0x060U /* 0x133 */
#define GOBLINDMA_REG_ECC_CONFIG    0x064U /* 0x134 */
#define GOBLINDMA_REG_ECC_READER    0x068U
/* GoblinDMA 2.5 extension (FEATURES[5], EXT_ID "G25X"): line-port batching
 * and arbitration counters. Policy registers are written only while both
 * channels are disabled and idle; other writes are dropped and counted in
 * EXT_REJECTS. Counters are free-running 32-bit, 200 MHz:
 * 0 switches, 1 H2C (write) lines, 2 cycles both channels offer a line,
 * 3 cycles both channels active, 4/5 cycles channel 0/1 active without a line
 * offered, 6 hold cycles (port idle waiting for the batch owner), 7 switches
 * at the batch limit. The card resets to the v1.5 arbiter; goblindma_start()
 * applies batching 4/8 unless goblindma_set_line_policy() chose otherwise
 * (use enable=0 for the v1.5 arbiter). */
#define GOBLINDMA_REG_EXT_ID        0x800U
#define GOBLINDMA_REG_EXT_VERSION   0x804U
#define GOBLINDMA_REG_EXT_CAPS      0x80cU
#define GOBLINDMA_REG_EXT_POLICY    0x810U /* [0] batching enable */
#define GOBLINDMA_REG_EXT_BATCH     0x814U /* 1..128 accepted lines */
#define GOBLINDMA_REG_ROLE_BATCH    0x828U /* 1..128, reset 4 */
#define GOBLINDMA_REG_C2H_BATCH     0x82cU /* override; EXT_BATCH writes both DMA weights */
#define GOBLINDMA_REG_ROLE_LINES    0x860U
#define GOBLINDMA_REG_ROLE_WAIT     0x864U
#define GOBLINDMA_EXT_CAP_ROLE      0x20U
#define GOBLINDMA_REG_EXT_IDLE      0x818U /* 0..255 cycles */
#define GOBLINDMA_REG_EXT_REJECTS   0x81cU
#define GOBLINDMA_REG_EXT_ARB(i)    (0x840U + 4U * (unsigned)(i))
#define GOBLINDMA_EXT_ID_VALUE      0x58353247U /* "G25X" little endian */
#define GOBLINDMA_FEATURE_EXT       0x20U
#define GOBLINDMA_ARB_COUNTERS      8U
/* Phase C (EXT_VERSION >= 2, docs/GOBLINDMA_PHASE_C_DESIGN.md). EXT_CAPS
 * bits; POLICY bits; per-channel cursor and stop-record registers. */
#define GOBLINDMA_EXT_CAP_BATCH     0x01U
#define GOBLINDMA_EXT_CAP_COUNTERS  0x02U
#define GOBLINDMA_EXT_CAP_PREFETCH  0x04U
#define GOBLINDMA_EXT_CAP_SEQ       0x08U
#define GOBLINDMA_EXT_CAP_STOPREC   0x10U
#define GOBLINDMA_POLICY_BATCH      0x00000001U
#define GOBLINDMA_POLICY_PREFETCH(ch) (0x100U << (unsigned)(ch))
#define GOBLINDMA_POLICY_SEQ(ch)      (0x10000U << (unsigned)(ch))
#define GOBLINDMA_POLICY_TP         0x00100000U  /* sequencer ports from the BAR2 test producer */
#define GOBLINDMA_POLICY_VALID      0x00130301U
#define GOBLINDMA_REG_EXT_CURSORS(ch) (0x820U + 0x10U * (unsigned)(ch)) /* [15:0] fetch, [31:16] issue */
#define GOBLINDMA_REG_EXT_QUEUE(ch)   (0x824U + 0x10U * (unsigned)(ch)) /* [3:0] descriptors queued */
/* Stop record, written when a channel stops (error, reset or soft fault)
 * with work past SQ_HEAD; survives the reset; cleared when the channel is
 * next enabled. SQ indices in the ring as it was before the reset. */
#define GOBLINDMA_REG_EXT_STOP(ch)    (0x880U + 0x20U * (unsigned)(ch))
#define GOBLINDMA_STOP_VALID(w0)      ((w0) & 1U)
#define GOBLINDMA_STOP_GEN(w0)        (((w0) >> 8) & 0xffU)
#define GOBLINDMA_STOP_STATUS(w0)     (((w0) >> 16) & 7U)  /* 0: reset or soft fault */
#define GOBLINDMA_STOP_RETIRED(w1)    ((w1) & 0xffffU)     /* SQ_HEAD at the stop */
#define GOBLINDMA_STOP_ISSUED_END(w2) ((w2) & 0xffffU)     /* [SQ_HEAD, this) may be partly done */
#define GOBLINDMA_STOP_FETCHED_END(w2) ((w2) >> 16)        /* [issued_end, this) fetched, never started */
/* Phase C sequencer input (EXT_CAP_SEQ): grants, the BAR2 test producer and
 * the per-channel sequencer status (last sink record of the test sink). */
#define GOBLINDMA_GRANTS              4U
#define GOBLINDMA_REG_GRANT(ch, g)    (0x900U + 0x80U * (unsigned)(ch) + 0x20U * (unsigned)(g))
#define GOBLINDMA_REG_TP              0xa00U
#define GOBLINDMA_REG_TP_GO           0xa24U  /* [7:0] go, [15:8] taken, [23:16] cancelled */
#define GOBLINDMA_REG_SEQ_STATUS(ch)  (0xa40U + 0x20U * (unsigned)(ch))
#define GOBLINDMA_SEQ_ABORTED         6U      /* sink status: accepted, then a reset */
#define GOBLINDMA_SEQ_REFUSED         7U      /* sink status: refused at the port */
/* Line policy goblindma_start() applies on 2.5 images when the caller set none. */
#define GOBLINDMA_LINE_BATCH_DEFAULT 4U
#define GOBLINDMA_LINE_IDLE_DEFAULT  8U
#define GOBLINDMA_REG_EVENT_MSI 0x06cU /* [4:0] vector, [8] enable; RO [16] pending, [31:24] requests */
#define GOBLINDMA_REG_CH(ch, off)   (0x100U + 0x40U * (unsigned)(ch) + (off))
#define GOBLINDMA_CH_SQ_BASE_LO 0x00U
#define GOBLINDMA_CH_SQ_BASE_HI 0x04U
#define GOBLINDMA_CH_SQ_SIZE    0x08U /* log2 entries, 1..15 */
#define GOBLINDMA_CH_CQ_BASE_LO 0x0cU
#define GOBLINDMA_CH_CQ_BASE_HI 0x10U
#define GOBLINDMA_CH_CQ_SIZE    0x14U
#define GOBLINDMA_CH_MSI        0x18U /* [4:0] vector, [8] enable */
#define GOBLINDMA_CH_SQ_TAIL    0x20U
#define GOBLINDMA_CH_CQ_HEAD    0x24U
#define GOBLINDMA_CH_ERROR      0x28U /* [2:0] code, [31:16] cookie */
#define GOBLINDMA_CH_SQ_HEAD    0x2cU
#define GOBLINDMA_CH_CQ_TAIL    0x30U
#define GOBLINDMA_CH_FAULT      0x34U

#define GOBLINDMA_ID_VALUE 0x414d4447U /* "GDMA" little endian */
#define GOBLINDMA_VERSION_MAJOR(v) ((v) >> 16)
#define GOBLINDMA_VERSION_MINOR(v) ((v) & 0xffffU)
#define GOBLINDMA_FEATURE_REQUIRED 0x0fU
#define GOBLINDMA_FEATURE_ECC_CSR  0x10U
#define GOBLINDMA_FEATURE_EVENT_MSI 0x40U   /* EVENT_MSI register (2.5 step 6) */
#define GOBLINDMA_FEATURE_MSI_VECTORS(v) (((v) >> 8) & 0xfU)
#define GOBLINDMA_RESET_CHANNEL_GEN(v, ch) (((v) >> (4U * (unsigned)(ch))) & 0xfU)
#define GOBLINDMA_RESET_ENGINE_GEN(v) (((v) >> 8) & 0xfU)
#define GOBLINDMA_LEASE_LOOKUPS(v) ((v) & 0xffffU)
#define GOBLINDMA_LEASE_REFUSALS(v) ((v) >> 16)
#define GOBLINDMA_FAULT_CODE(v) ((v) & 0xfU)

#define GOBLINDMA_CTRL_ENABLE(ch)  (1U << (ch))
#define GOBLINDMA_CTRL_RESET(ch)   (1U << (8 + (ch)))
#define GOBLINDMA_CTRL_ENGINE_RESET (1U << 16)

#define GOBLINDMA_STATUS_IDLE(ch)       (1U << (ch))
#define GOBLINDMA_STATUS_ENGINE_IDLE    (1U << 2)
#define GOBLINDMA_STATUS_ERROR(s, ch)   (((s) >> (4 + 4 * (ch))) & 7U)
#define GOBLINDMA_STATUS_QUARANTINED(s) (((s) >> 16) & 0x3fU)
#define GOBLINDMA_STATUS_USABLE_TAGS(s) (((s) >> 24) & 0x3fU)

/* Descriptor and completion formats (docs/GOBLINDMA_SPEC.md section 4). */
#define GOBLINDMA_DESC_BYTES 32U
#define GOBLINDMA_CQE_BYTES  16U
#define GOBLINDMA_DESC_IRQ   1U          /* flags bit 0: interrupt on completion */
#define GOBLINDMA_ALIGN      4096U       /* host IOVA and card address alignment */
#define GOBLINDMA_LEN_UNIT   256U        /* length granularity */
#define GOBLINDMA_LEN_MAX    (64U << 20) /* bytes per descriptor */

/* Completion status (spec section 8). */
enum goblindma_status {
	GOBLINDMA_OK = 0,
	GOBLINDMA_E_DESCRIPTOR = 1, /* invalid descriptor */
	GOBLINDMA_E_COMPLETION = 2, /* UR/CA/poisoned/malformed completion */
	GOBLINDMA_E_TIMEOUT = 3,    /* completion timeout */
	GOBLINDMA_E_DDR = 4,        /* DDR error (includes a page lease refusal) */
	GOBLINDMA_E_STARVED = 5,    /* tags quarantined; needs goblindma_engine_reset() */
};
const char *goblindma_status_name(unsigned status);

struct goblindma_completion {
	uint32_t bytes;   /* bytes moved (C2H: valid bitstream bytes) */
	uint16_t cookie;  /* the descriptor's cookie (0 for a fetch failure) */
	uint16_t status;  /* enum goblindma_status */
	uint16_t sq_head; /* card's SQ head after this entry */
};

/*
 * Backend: how the library reaches the device. goblindma_open_vfio() supplies the
 * live VFIO backend; tests supply a software model (goblindma_model.c).
 * bar is 0 or 2. Return values: rd -> the value read; cfg_* and dma_* -> 0
 * on success, negative on failure.
 */
struct goblindma_ops {
	uint32_t (*rd)(void *ctx, int bar, uint32_t off);
	void (*wr)(void *ctx, int bar, uint32_t off, uint32_t value);
	int (*cfg_read)(void *ctx, uint32_t off, void *buf, size_t n);
	int (*cfg_write)(void *ctx, uint32_t off, const void *buf, size_t n);
	int (*dma_map)(void *ctx, void *va, uint64_t iova, size_t len, unsigned dir);
	int (*dma_unmap)(void *ctx, uint64_t iova, size_t len);
	void (*pause_us)(void *ctx, unsigned us);
	int (*irq_set)(void *ctx, const int *eventfds, unsigned count); /* optional */
	void (*close)(void *ctx);                                       /* optional */
	uint32_t bar0_bytes, bar2_bytes;
};

struct goblindma;

/* Open an endpoint bound to vfio-pci. The endpoint must be alone in its
 * IOMMU group. Read-only until goblindma_attach(). Returns 0 or -errno. */
int goblindma_open_vfio(struct goblindma **out, const char *bdf);
int goblindma_open_ops(struct goblindma **out, const struct goblindma_ops *ops, void *ctx);

/* Identify the card (ID, VERSION, CAPS, platform BAR0 header and health)
 * without writing anything. Returns 0 when it is a goblindma image with usable
 * DDR, -ENODEV for another image, -EIO for a dead endpoint, -EAGAIN when
 * DDR is not ready yet (wait and retry: lines are refused until it is). */
int goblindma_attach(struct goblindma *v);

/* Host memory: page-aligned, locked, mapped for DMA at a library-chosen
 * IOVA. len is rounded up to 4 KiB. */
struct goblindma_buf {
	void *va;
	uint64_t iova;
	size_t len;
	unsigned dir;
};
int goblindma_buf_alloc(struct goblindma *v, size_t len, unsigned dir, struct goblindma_buf *out);
/* Fails (-EBUSY) while the card may still reference the buffer. */
int goblindma_buf_free(struct goblindma *v, struct goblindma_buf *b);

/* Card DDR pages from the platform allocator (BAR0). Each page is 4 KiB
 * and owned by the DMA client; card address = page * 4096. Allocates n
 * pages in order; *contiguous tells whether they form one range. */
int goblindma_card_alloc(struct goblindma *v, uint32_t *pages, unsigned n, int *contiguous);
/* The platform allocator never frees a page. Pages granted to earlier
 * sessions since the FPGA was loaded are reused from a pool file (default for
 * goblindma_open_vfio: /run/goblindma/<bdf>.pages; NULL turns it off). Call
 * before the first goblindma_card_alloc. A reload of the FPGA (the
 * allocator's last request ID or the image ID differs) discards the pool. */
int goblindma_set_page_pool(struct goblindma *v, const char *path);
void goblindma_page_pool_stats(const struct goblindma *v, unsigned *reused, unsigned *fresh, unsigned *pooled);
long goblindma_page_pool_top(const struct goblindma *v);

/* Configure one channel's rings (allocated by the library) and its MSI
 * vector (-1: none). Channel must be disabled. sq_log2/cq_log2: 1..15. */
int goblindma_channel_setup(struct goblindma *v, int ch, unsigned sq_log2, unsigned cq_log2, int msi_vector);

/* Acknowledge engine reset, configure rings, then enable bus mastering and channels. */
int goblindma_start(struct goblindma *v);

/* Queue one descriptor. Returns 0, -EAGAIN when the SQ is full (poll
 * first), -EINVAL for a descriptor the card would reject, -EPIPE when the
 * channel stopped on an error (goblindma_channel_reset() first). The doorbell is
 * written by goblindma_kick() (or pass kick != 0). */
int goblindma_submit(struct goblindma *v, int ch, uint64_t host_iova, uint64_t card_addr,
		uint32_t len, uint16_t flags, uint16_t cookie, int kick);
void goblindma_kick(struct goblindma *v, int ch);
/* Fault testing only (goblindma-tool --faults). goblindma_submit_unchecked()
 * skips the host-mapping and card-ownership checks, so the card meets an
 * IOMMU fault or a refused page lease; the format checks still apply.
 * goblindma_fault_write() writes one channel register directly: ring
 * configuration and MSI (+0x00..+0x18) with the channel briefly disabled so
 * the card's enable-time checks see it, doorbells (+0x20, +0x24) as they are.
 * The next goblindma_channel_reset() or goblindma_engine_reset() restores the
 * library's configuration. */
int goblindma_submit_unchecked(struct goblindma *v, int ch, uint64_t host_iova, uint64_t card_addr,
		uint32_t len, uint16_t flags, uint16_t cookie, int kick);
int goblindma_fault_write(struct goblindma *v, int ch, uint32_t off, uint32_t value);

/* Free SQ slots as the host currently knows them. */
unsigned goblindma_sq_space(const struct goblindma *v, int ch);

/* Take up to max completion entries from memory; returns the count. CQ_HEAD
 * is written once per call. An entry with nonzero status stops the channel
 * (goblindma_channel_stopped()). Never reads a card register. */
int goblindma_poll(struct goblindma *v, int ch, struct goblindma_completion *out, unsigned max);
int goblindma_channel_stopped(const struct goblindma *v, int ch);

/* Recovery (spec section 8). Channel reset: one channel back to empty rings,
 * ERROR cleared. Engine reset: both channels, both channels; tag quarantine persists until a link-level reset. */
int goblindma_channel_reset(struct goblindma *v, int ch);
int goblindma_engine_reset(struct goblindma *v);

/* MSI: one eventfd per channel vector (VFIO MSI). Optional. */
int goblindma_irq_enable(struct goblindma *v, const int *eventfds, unsigned count);
int goblindma_wait(struct goblindma *v, int ch, struct goblindma_completion *out, unsigned max, unsigned timeout_ms);
int goblindma_take_aborted(struct goblindma *v, int ch, uint16_t *cookies, unsigned max);

/* Platform event interrupt (FEATURES[6]; -ENOTSUP without it). The platform
 * event queue (BAR0 0x30c/0x400/0x314: health changes, DDR faults, page
 * retirement) raises one MSI on 'vector' when it becomes non-empty; -1
 * turns it off (the reset state). The vector must be one no channel uses
 * and, after goblindma_irq_enable(), below its count. Enabling with records
 * already queued interrupts at once. After each interrupt the host drains
 * until the queue is empty; only an empty-to-non-empty change interrupts
 * again, and two events close together may give one interrupt. */
int goblindma_event_irq(struct goblindma *v, int vector);
int goblindma_event_fd(const struct goblindma *v);   /* the vector's eventfd, or -1 */
struct goblindma_platform_event {
	uint32_t sequence, timestamp, metadata, payload;  /* BAR0 0x400..0x40c */
};
/* Pop up to max (at most 8) records, oldest first: count, the four head
 * words, then the sequence acknowledgement, as docs/CONTROL_ABI.md. Returns
 * the number popped, or negative on failure (a refused acknowledgement is
 * -EIO). Call until it returns 0 after each interrupt. One consumer only. */
int goblindma_events_drain(struct goblindma *v, struct goblindma_platform_event *out, unsigned max);
/* Diagnostic: queue the platform's self-test record (type 0xfe, payload
 * "EVTT"). The platform accepts it only with the queue empty: -EBUSY. */
int goblindma_event_test(struct goblindma *v);
/* After a reset or error stop: each descriptor that got no completion
 * entry, oldest first, exactly once. partial = 1: it had started and its
 * destination may be partly written; 0: it never started (safe to resubmit
 * with the same unchanged source). goblindma_take_aborted() returns the
 * same descriptors' cookies without the class; use one or the other. On an
 * image without the stop record every entry is reported partial = 0, as in
 * v1.5. */
struct goblindma_aborted { uint16_t cookie; uint16_t partial; };
int goblindma_take_aborted_ex(struct goblindma *v, int ch, struct goblindma_aborted *out, unsigned max);
/* Descriptor prefetch (EXT_CAP_PREFETCH): goblindma_start() turns it on
 * for configured channels unless the caller passed enable = 0 here first. */
int goblindma_set_prefetch(struct goblindma *v, unsigned enable);
uint32_t goblindma_channel_fault(struct goblindma *v, int ch);
/* Phase C sequencer input. A grant authorises card-side descriptors on one
 * channel: context and epoch must match, and the host range [host_base,
 * host_end) and card range [card_base, card_end) (4 KiB aligned, card below
 * 4 GiB) must contain the whole transfer. gr = NULL invalidates it. Only
 * while the channel is disabled. goblindma_set_seq() chooses the channels
 * whose sequencer input goblindma_start() turns on (each needs a valid
 * grant) and whether the BAR2 test producer drives the ports. An error in a
 * sequencer descriptor stops the channel like any error (no CQ entry; the
 * stop record's source bit is set); a channel reset aborts every accepted
 * sequencer descriptor (sink status 6). */
struct goblindma_grant { uint8_t context; uint32_t epoch; uint64_t host_base, host_end, card_base, card_end; };
int goblindma_seq_grant(struct goblindma *v, int ch, unsigned g, const struct goblindma_grant *gr);
int goblindma_set_seq(struct goblindma *v, unsigned ch_mask, int test_producer);
struct goblindma_seq_status {
	uint32_t records, refused;        /* test sink records; offers refused at the port */
	unsigned last_status, last_reason;/* reason 1 grant, 2 context/epoch, 3 format, 4 host, 5 card */
	uint32_t last_bytes, last_epoch, last_job, last_sequence;
	uint8_t last_context, last_source;
	unsigned stop_source;             /* the last error stop was a sequencer descriptor's */
};
int goblindma_seq_status(struct goblindma *v, int ch, struct goblindma_seq_status *out);
struct goblindma_tp_desc {
	uint64_t host; uint32_t card, len; uint16_t flags, cookie;
	unsigned grant; uint8_t source, context; uint32_t epoch, job, sequence;
};
/* 0 when the port took the offer. A stopped (or disabled) channel does not
 * take it: the offer stays pending and this returns -ETIMEDOUT; a channel or
 * engine reset, or deselecting the producer, later cancels it. -ECANCELED when
 * a reset in progress cancelled it. One offer at a time. */
int goblindma_tp_offer(struct goblindma *v, int ch, const struct goblindma_tp_desc *d);

/* Disable channels, wait for the engine to be idle, bus mastering off and
 * verified, no transaction pending. 0 on success; otherwise the handle is
 * uncertain. */
int goblindma_stop(struct goblindma *v);
/* Release everything that is safe to release. Returns -EBUSY (and keeps
 * mappings and buffers) when the handle is uncertain. */
int goblindma_close(struct goblindma *v);

int goblindma_dead(const struct goblindma *v);
int goblindma_uncertain(const struct goblindma *v);
uint32_t goblindma_reg(struct goblindma *v, uint32_t off); /* diagnostic BAR2 read */
/* 2.5 extension. Both return -ENOTSUP on an image without it. The policy is
 * set after attach and before start (channels disabled): enable 0 selects the
 * v1.5 alternation; batch 1..128, idle 0..255. */
int goblindma_set_line_weights(struct goblindma *v, unsigned h2c, unsigned c2h, unsigned role);
int goblindma_set_line_policy(struct goblindma *v, unsigned enable, unsigned batch, unsigned idle);
int goblindma_arb_counters(struct goblindma *v, uint32_t out[GOBLINDMA_ARB_COUNTERS]);
uint32_t goblindma_bar0(struct goblindma *v, uint32_t off); /* diagnostic BAR0 read */

/* Partial reconfiguration shell (unpublished PR shell), BAR0 0x8000. An
 * image without it reads 0 there: goblindma_pr_present returns 0 and the
 * other calls -ENOTSUP. goblindma_pr_load streams a persona RBF (32-bit
 * little-endian words, the tail zero-padded) into the shell's loader and
 * waits for the role to come back. It returns 0, -EBUSY (a load in
 * progress), -EIO (the loader reported an error, or words were lost: see
 * r->status, r->words), or -ETIMEDOUT. The role window reads 0xffffffff
 * while no role is active, and also when the role's 200 MHz clock does not
 * answer (counted in shell register 0x24, ROLE_TO). */
#define GOBLINDMA_PR_BASE   0x8000U
#define GOBLINDMA_PR_MAGIC  0x50525348U   /* "PRSH" */
#define GOBLINDMA_PR_VERSION         (GOBLINDMA_PR_BASE + 0x04U)
#define GOBLINDMA_PR_ROLE_DDR_LINES  (GOBLINDMA_PR_BASE + 0x28U)
#define GOBLINDMA_PR_ROLE_DDR_REFUSE (GOBLINDMA_PR_BASE + 0x2cU)
#define GOBLINDMA_PR_ROLE_DDR_STALL  (GOBLINDMA_PR_BASE + 0x30U)
#define GOBLINDMA_PR_ROLE_CLK_CFG    (GOBLINDMA_PR_BASE + 0x34U)
#define GOBLINDMA_PR_ROLE_CLK_CTRL   (GOBLINDMA_PR_BASE + 0x38U)
#define GOBLINDMA_PR_ROLE_CLK_STATUS (GOBLINDMA_PR_BASE + 0x3cU)
#define GOBLINDMA_PR_ROLE_CLK_REJECT (GOBLINDMA_PR_BASE + 0x40U)
/* VERSION >=5 declares the clock feature. MHz must be 150..400, step 5.
 * Clock failure leaves hold asserted. MHz=0 is accepted only on older bases. */
struct goblindma_pr_result;
int goblindma_pr_load_clock(struct goblindma *v, const void *rbf, size_t bytes,
    unsigned flags, unsigned mhz, struct goblindma_pr_result *r,
    int (*between)(void *, uint32_t), void *arg);
int goblindma_role_clock_set(struct goblindma *v, unsigned mhz);
int goblindma_role_clock_manifest(const char *path, unsigned *mhz);
#define GOBLINDMA_ROLE_BASE 0xc000U
#define GOBLINDMA_ROLE_WORDS 4096U
/* ROLD (VERSION 1) role window word indices. */
#define GOBLINDMA_ROLE_DDR_ID 0x524f4c44U
enum goblindma_role_ddr_word {
	GOBLINDMA_ROLE_DDR_BASE_LINE = 2,
	GOBLINDMA_ROLE_DDR_LENGTH,
	GOBLINDMA_ROLE_DDR_SEED,
	GOBLINDMA_ROLE_DDR_START,
	GOBLINDMA_ROLE_DDR_STATUS,
	GOBLINDMA_ROLE_DDR_DONE,
	GOBLINDMA_ROLE_DDR_ERRORS,
	GOBLINDMA_ROLE_DDR_REFUSALS,
	GOBLINDMA_ROLE_DDR_FIRST_ERROR,
	GOBLINDMA_ROLE_DDR_CYCLES,
};
enum goblindma_role_ddr_mode {
	GOBLINDMA_ROLE_DDR_CHECK,
	GOBLINDMA_ROLE_DDR_READ,
	GOBLINDMA_ROLE_DDR_WRITE,
};
struct goblindma_pr_result {
	uint32_t status;         /* STATUS after the load ([2:0] 5 = success) */
	uint32_t words;          /* words the shell accepted */
	uint32_t sent;           /* words the library wrote */
	uint32_t freeze_cycles;  /* 125 MHz cycles the role was frozen */
	uint32_t ops;            /* OPS: [15:0] successes, [31:16] failures */
	uint64_t ns;             /* host time from START to the role active */
};
int goblindma_pr_present(struct goblindma *v);
uint32_t goblindma_pr_status(struct goblindma *v);
int goblindma_pr_load(struct goblindma *v, const void *rbf, size_t bytes, struct goblindma_pr_result *r);
/* As goblindma_pr_load; `between` (if set) runs after every 16384 words,
 * while the role is frozen. A nonzero return aborts the load (the role stays
 * invalid) and goblindma_pr_load_ex returns -ECANCELED. */
int goblindma_pr_load_ex(struct goblindma *v, const void *rbf, size_t bytes, struct goblindma_pr_result *r,
			 int (*between)(void *arg, uint32_t sent), void *arg);
/* As goblindma_pr_load_ex with flags. GOBLINDMA_PR_DOUBLE runs a double PR
 * cycle, for a persona RBF cut with write_block_memory_contents (a role with
 * initialised M20Ks: their contents are undefined after a single-pass load).
 * It needs shell VERSION 3 (-ENOTSUP before). A double-pass RBF loaded
 * without it fails with -EIO (the loader finishes after the first pass with
 * words left over); a single-pass RBF loaded with it times out with the
 * shell still busy (ABORT it). */
#define GOBLINDMA_PR_DOUBLE 1U
int goblindma_pr_load_opts(struct goblindma *v, const void *rbf, size_t bytes, unsigned flags,
			   struct goblindma_pr_result *r, int (*between)(void *arg, uint32_t sent), void *arg);
/* ABORT a load (e.g. one left waiting by -ETIMEDOUT): the shell resets
 * alt_pr, the role stays invalid. Returns 0 once the shell is idle. */
int goblindma_pr_abort(struct goblindma *v);
int goblindma_role_hold(struct goblindma *v, int hold);
uint32_t goblindma_role_rd(struct goblindma *v, unsigned word);
int goblindma_role_wr(struct goblindma *v, unsigned word, uint32_t value);
const char *goblindma_error(const struct goblindma *v);    /* last failure, text */
/* Diagnostic: card registers (BAR2 global + per channel) and the library's
 * ring view, including the CQ entries around the host head. Reads only. */
void goblindma_debug_dump(struct goblindma *v, FILE *f);

#ifdef __cplusplus
}
#endif
#endif
