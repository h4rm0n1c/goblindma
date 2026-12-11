.DEFAULT_GOAL := help
SHELL := /bin/bash

# Host-only targets. None of them programs hardware, loads a driver or
# touches a PCIe device. See TESTING.md for the separate hardware procedures.

.PHONY: help check docs-check sim test sim-goblindma-ddr-lease sim-goblindma-edge sim-goblindma-engine sim-goblindma-hip-bfm sim-goblindma-three-clients test-gdma3-fetch-prep test-gdma3-order-events test-gdma3-seq-reset test-gdma3-timeout-race test-libgoblindma edge-fit
help:
	@printf '%s\n' \
	  'check       docs-check + test + sim (host only; no hardware)' \
	  'docs-check  links, writing limits, licence and content checks' \
	  'test        Python host tests' \
	  'sim         every simulation script (Icarus and Verilator)' \
	  'edge-fit    Quartus fit of the GoblinDMA edge wrapper for resource and timing review; never programs' \
	  'Individual simulations: sim-goblindma-ddr-lease sim-goblindma-edge sim-goblindma-engine sim-goblindma-hip-bfm sim-goblindma-three-clients test-gdma3-fetch-prep test-gdma3-order-events test-gdma3-seq-reset test-gdma3-timeout-race test-libgoblindma'

check: docs-check test sim

docs-check:
	@python3 tools/check-docs.py
	@python3 tools/check-licensing.py

test:
	@true

sim: sim-goblindma-ddr-lease sim-goblindma-edge sim-goblindma-engine sim-goblindma-hip-bfm sim-goblindma-three-clients test-gdma3-fetch-prep test-gdma3-order-events test-gdma3-seq-reset test-gdma3-timeout-race test-libgoblindma

sim-goblindma-ddr-lease:
	@bash scripts/sim-goblindma-ddr-lease.sh

sim-goblindma-edge:
	@bash scripts/sim-goblindma-edge.sh

sim-goblindma-engine:
	@bash scripts/sim-goblindma-engine.sh

sim-goblindma-hip-bfm:
	@bash scripts/sim-goblindma-hip-bfm.sh

sim-goblindma-three-clients:
	@bash scripts/sim-goblindma-three-clients.sh

test-gdma3-fetch-prep:
	@bash scripts/test-gdma3-fetch-prep.sh

test-gdma3-order-events:
	@bash scripts/test-gdma3-order-events.sh

test-gdma3-seq-reset:
	@bash scripts/test-gdma3-seq-reset.sh

test-gdma3-timeout-race:
	@bash scripts/test-gdma3-timeout-race.sh

test-libgoblindma:
	@bash scripts/test-libgoblindma.sh

edge-fit:
	@bash scripts/build-goblindma-edge-fit.sh
