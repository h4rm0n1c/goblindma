# Known limitations

| Limitation | Effect |
| --- | --- |
| PCIe transceiver and equalisation settings | Every card result used platform images with six non-default transceiver settings and a non-default Gen3 equalisation table. This release withholds those values. GoblinDMA with Quartus defaults is UNTESTED. The board reference's Gen2 x8 control image with defaults trained only Gen2 x2 on the card (2026-12-12), so width loss is expected |
| Performance figures omitted | Throughput, latency and stall-counter figures measured on the card depended on the withheld settings and are omitted throughout, marked "(card figure omitted)". Model and simulation figures remain and are labelled |
| Throughput model not included | The Python model named in the design records (`tools/goblindma_model/`) was calibrated with the omitted card measurements and is not part of this release. The C cycle model in `libgoblindma` is included |
| Integration incomplete: no public card-image builder | You can simulate and fit GoblinDMA, but you cannot build a card image from this release. The integration into the board reference platform is not published |
| One card and one host | Card behaviour, where recorded, comes from one card in one host |
| User-space driver only | No kernel driver; access is through VFIO |
| Duplex scheduling | Steps 3 and 4 of version 2.5 are not built; the model predicts 4.1 to 4.7 GB/s each way (INFERRED, not measured) |
| GoblinDMA 3 | Simulation only |
| Thin timing margin in some images | Later images met timing by small margins; see the records in `docs/` |
| Shared DDR with an application client | The role port and its arbitration are simulated only in this release |
| Partial reconfiguration interface | `libgoblindma` includes calls for an unpublished partial reconfiguration shell (BAR0 `0x8000`). They are tested against the cycle model only. With an image that has no such shell they return `-ENOTSUP` |

The design records keep superseded plans, such as version 2, as history.
Their early statements can be obsolete.
Use the dated records and [VALIDATION.md](VALIDATION.md) to resolve a conflict.
