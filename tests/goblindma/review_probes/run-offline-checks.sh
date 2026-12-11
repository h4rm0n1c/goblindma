#!/usr/bin/env bash
# Offline only: no make, hardware, VFIO open, PCI config, JTAG or I2C.
set -euo pipefail
cd -- "$(dirname -- "$0")"
cc -std=c11 -O2 -Wall -Wextra -Werror -o vdma-selftest \
  snapshot/libvdma/vdma.c snapshot/libvdma/vdma_model.c snapshot/libvdma/vdma-tool.c
./vdma-selftest --selftest > selftest.log 2>&1
cc -std=c11 -O2 -Wall -Wextra -Werror -o host-adversarial \
  host-adversarial.c snapshot/libvdma/vdma_model.c
./host-adversarial > host-adversarial.log 2>&1
iverilog -g2012 -s channel_adversarial -o channel-adversarial.vvp \
  channel-adversarial.sv snapshot/vdma/rtl/vdma_channel.sv
vvp channel-adversarial.vvp > channel-adversarial.log 2>&1
cat selftest.log host-adversarial.log channel-adversarial.log
