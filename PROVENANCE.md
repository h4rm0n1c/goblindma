# Provenance

This repository is an independent implementation.
It is not clean-room work, and it does not claim to be.

## Sources of knowledge

| Source | Use | Label in records |
| --- | --- | --- |
| Measurements on one X930613-001 card | Board facts and hardware results | CONFIRMED |
| Public community projects and reports | Pin maps, BOM and comparison | COMMUNITY-CONFIRMED |
| Intel and component vendor documentation | Device and interface behaviour | Cited per statement |

The wider research also analysed the card's factory configuration image and Intel Quartus Prime 25.1 Standard files.
It also analysed a Microsoft host library from a public third-party repository.
Those analyses informed some design choices and test plans.
This release does not contain their outputs: decoded factory facts, decompiled code, decoded vendor tables, firmware bytes, vendor binaries, generated IP and bitstreams.
This release also does not contain results that depend on a modified Quartus fitter, or Quartus and Intel IP benchmarking and characterisation results.

Software, RTL and documentation were developed with substantial AI assistance, under the author's direction and review.

## Retrospective screening

On 2026-12-11 every file was taken from a pinned Git revision through an explicit allowlist.
Recorded rules made the only changes.
Each file was screened for vendor licence headers, generator banners, decompiler output, credentials, serial numbers and binary formats.
On 2026-12-12 a recorded reduction removed the restricted material named above, and each removal is logged.
This screening and reduction are evidence about the contents.
They do not make the work clean-room, and they do not replace a clean-room process.

## PCIe transceiver settings

The GoblinDMA platform images that were measured on the card used PCIe transceiver and equalisation settings from the analysis of the factory configuration image.
This release withholds those values. The engine RTL, the host library and the simulations do not depend on them.

## Partial reconfiguration interface

`libgoblindma` includes calls for an unpublished partial reconfiguration shell.
Those calls are tested against the cycle model only. This release contains no partial reconfiguration card result.

## Withheld records

A link or claim source marked "(not published)" names a record that this release withholds.
"(unpublished research)" marks a repository that is not published.
The reason follows the mark.

Historical records use two path markers.
`<corpus>` marks a path in the private research archive of external sources.
`<archive>` marks a private store of card logs and session records.
Neither location is published.
