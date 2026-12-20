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
This release does not contain decoded factory facts, decompiled code, decoded vendor tables, firmware bytes, vendor binaries, generated IP or bitstreams.
It does not contain results that depend on a modified Quartus fitter.
Timing, placement and resource results from unmodified Quartus runs of our own designs are included as engineering records.
Some of those results locate paths inside Intel IP.
They describe our builds; they are not a characterisation or rating of Intel's tools or IP.

Software, RTL and documentation were developed with substantial AI assistance, under the author's direction and review.

## Retrospective screening

On 2026-12-11 every file was taken from a pinned Git revision through an explicit allowlist.
Recorded rules made the only changes.
Each file was screened for vendor licence headers, generator banners, decompiler output, credentials, serial numbers and binary formats.
On 2026-12-12 a recorded reduction removed the restricted material named above, and each removal is logged.
This screening and reduction are evidence about the contents.
They do not make the work clean-room, and they do not replace a clean-room process.

## PCIe transceiver settings

The GoblinDMA platform images measured on the card used six PCIe transceiver settings and a Gen3 equalisation table.
Both were decoded from the card's factory configuration image.
The [board reference](https://github.com/h4rm0n1c/x930613-board-reference) publishes those values and the decode method.
See its chapter 05 and its PROVENANCE.md.
The engine RTL, the host library and the simulations do not depend on them.

## Partial reconfiguration interface

`libgoblindma` includes calls for the partial reconfiguration shell, published separately as [x930613-pr-shell](https://github.com/h4rm0n1c/x930613-pr-shell).
In this repository those calls are tested against the cycle model only.
The shell repository holds its card results and states how its persona images were built.

## Withheld records

A link or claim source marked "(not published)" names a record that this release withholds.
"(unpublished research)" marks a repository that is not published.
The reason follows the mark.

Historical records use two path markers.
`<corpus>` marks a path in the private research archive of external sources.
`<archive>` marks a private store of card logs and session records.
Neither location is published.
