/*
 * Software model of a goblindma platform image for libgoblindma's selftest: BAR2
 * registers and a simplified engine, the platform BAR0 allocator, config
 * space and an IOMMU map. Not a hardware model: it implements the contract
 * the library relies on (docs/GOBLINDMA_SPEC.md sections 4, 6 and 8), and
 * checks every access the library makes (aligned 32-bit, inside the BAR,
 * descriptors and CQ only through mapped IOVAs, no DMA without bus
 * mastering). The engine advances only in pause_us(), so the host sees a
 * card that lags behind it.
 */
#ifndef GOBLINDMA_MODEL_H
#define GOBLINDMA_MODEL_H

#include "goblindma.h"

enum model_fault {
	MODEL_FAULT_NONE,
	MODEL_FAULT_DDR,        /* next descriptor of the channel: DDR error (4) */
	MODEL_FAULT_STARVE,     /* next descriptor: starved (5), tags quarantined */
	MODEL_FAULT_NEVER_IDLE, /* STATUS never reports idle */
	MODEL_FAULT_DEAD,       /* every read returns all ones */
	MODEL_FAULT_DDR_NOT_READY,
	MODEL_FAULT_WRONG_ID,
};

enum model_corruption { MODEL_CQ_NONE, MODEL_CQ_EMPTY, MODEL_CQ_HEAD, MODEL_CQ_STATUS, MODEL_CQ_RESERVED2, MODEL_CQ_RESERVED3, MODEL_CQ_COOKIE, MODEL_CQ_BYTES, MODEL_CQ_ERROR_COOKIE, MODEL_CQ_ERROR_BYTES };
struct model;
void model_reset_delay(struct model *m, unsigned polls, int never);
void model_corrupt(struct model *m, enum model_corruption kind);
void model_fail_unmap(struct model *m);
void model_set_fault(struct model *m, int ch, unsigned code);
/* Test sink counters (records, refused) start at this value, to reach the
 * 16-bit wrap the card meets after a long session. */
void model_seq_preset(struct model *m, int ch, unsigned records);
/* Queue a platform event record (as a DDR fault or health change would) */
void model_event_push(struct model *m, uint32_t metadata, uint32_t payload);
struct model *model_new(void);
/* Enable the PR shell: the next load succeeds after `words` words (each must
 * be 0xb0000000 + index) and the role then reports next_id; fail_at != 0
 * ends it at that word with status fail_code instead. */
void model_pr_setup(struct model *m, unsigned words, uint32_t next_id, unsigned fail_at, unsigned fail_code);
/* VERSION 5 clock controls; fault 1=never locks, 2=2% measurement error. */
void model_role_clock(struct model *m, unsigned fault);
unsigned model_pr_bad_words(const struct model *m);
/* The persona needs a double PR cycle, its first pass `pass1_words` long
 * (0: single pass); the shell reports VERSION `version` (3 has double PR). */
void model_pr_double(struct model *m, unsigned pass1_words, unsigned version);
void model_free(struct model *m);
const struct goblindma_ops *model_ops(void);
void model_fault(struct model *m, int ch, enum model_fault f);
unsigned model_errors(const struct model *m);      /* contract violations seen */
unsigned model_bar2_reads(const struct model *m);  /* BAR2 loads so far */
unsigned model_mapped(const struct model *m);      /* live IOVA mappings */
unsigned model_completed(const struct model *m, int ch);
/* Next reset of the channel finds its head descriptor mid-transfer: part of
 * it is written and the stop record says it started. */
void model_abort_midway(struct model *m, int ch);
uint8_t *model_card(struct model *m, uint64_t card_addr, uint32_t len); /* DDR bytes */

#endif
