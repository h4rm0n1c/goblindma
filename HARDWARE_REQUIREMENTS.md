# Hardware requirements

Simulations and host tests need no card.

| Item | Requirement |
| --- | --- |
| Card | Microsoft X930613-001 with a GoblinDMA platform image |
| Slot | Full x16 slot; hard IP X0 trained Gen3 x8 in our host with withheld transceiver settings (see LIMITATIONS.md) |
| BIOS | Slot set to Gen3 |
| Host | Linux with IOMMU and VFIO; endpoint bound to `vfio-pci` |
| Memory | IOMMU-mapped host buffers; 2 MiB huge pages are optional |
| Cooling | Forced airflow through the card heatsink |

Our records used root port `0000:00:03.0` and endpoint `0000:02:00.0`.
Results are from one card and one host.
