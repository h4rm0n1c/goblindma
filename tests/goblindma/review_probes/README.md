# GoblinDMA review probes (2026-11-15)

Offline probes from the adversarial review
([docs/GOBLINDMA_REVIEW_2026-11-15.md](../../../docs/GOBLINDMA_REVIEW_2026-11-15.md)).
They were written against the pre-rename snapshot (`vdma_*` names) and
reproduce findings C3, C4, I1 (host and card end-address wrap), I2 (invalid
CQ head) and C2 (channel reset while active).

They are not in `make check`: today they demonstrate defects. As each fix
lands, the matching probe is ported to the GoblinDMA names, inverted to
expect the fixed behaviour, and added to the regression.
