# Testing

## Host checks

```sh
make check
```

| Target | Content | Time on 16 cores |
| --- | --- | --- |
| `make docs-check` | Links, writing limits, licences, restricted files and local paths | Seconds |
| `make sim-goblindma-edge` | Packet edge against a bus-functional model | Minutes |
| `make sim-goblindma-hip-bfm` | Edge with the hard IP bus-functional model | Minutes |
| `make sim-goblindma-ddr-lease` | DDR lease and ownership checks | Minutes |
| `make sim-goblindma-three-clients` | Line arbiter with three DDR clients | Minutes |
| `make sim-goblindma-engine` | Engine with the real DDR service model, all phases | About 30 minutes |
| `make test-gdma3-*` | GoblinDMA 3 changes, each with a mutation check | Minutes each |
| `make test-libgoblindma` | Library and tool against the cycle model | Seconds |

Each simulation script checks that deliberate mutations fail.
A test that cannot run reports SKIP; a SKIP is not a pass.
The TXQ record test in `make test-libgoblindma` needs a checkout of [fpga-av1-encoder-research](https://github.com/h4rm0n1c/fpga-av1-encoder-research) (`AV1_REPO`).
Without it, that test reports SKIP.
Results of the release run are in [VALIDATION.md](VALIDATION.md).

## Card procedures

No `make` target touches the card.
Use the safety rules in the board reference before any card test.

| Procedure | Command | Changes card state |
| --- | --- | --- |
| Library self-test against the model | `goblindma-tool --selftest` | No card |
| Inspect a loaded image | `goblindma-tool --inspect BDF` | No |
| Round trip and transfer | `goblindma-tool --live BDF [BYTES [CHUNK]]` | Yes, DMA to card DDR |
| Duplex | `goblindma-tool --duplex BDF [BYTES [CHUNK [same\|other [POLICY]]]]` | Yes |
| Reset trial | `goblindma-tool --reset-trial BDF [ROUNDS]` | Yes, channel and engine resets |
| Fault tests | `goblindma-tool --faults BDF` | Yes, deliberate faults with recovery |
| Event interrupt | `goblindma-tool --events BDF [ROUNDS]` | Yes |
| Soak | `goblindma-tool --soak BDF SECONDS [SEED]` | Yes |

Running the tool with no arguments prints every mode.
`--no-prefetch` turns off descriptor prefetch for any mode.
Bind the endpoint to `vfio-pci` first.
Use single aligned 32-bit accesses for every BAR access.
