#!/bin/sh
# Spec 476 — write a template layer that holds only what differs from its base.
#
#   qcow2-layer.sh <disk.raw> <base.qcow2> <output.qcow2>
#
# Run it in the directory of <base.qcow2>: the base path is stored in the layer
# as given, and dom0 resolves it inside one template generation.
#
# `qemu-img convert -B <base>` on a raw disk is NOT a delta: convert only skips
# clusters its source leaves unallocated, and every cluster of a raw file is
# allocated. Every layer therefore carried a full copy of studio-desktop
# (measured on atp7 2026-12-04: hello 977 MB, real delta 17 MB). `rebase` is
# the qemu-img step that compares content: an empty overlay on the finished raw
# disk, rebased onto the base, receives exactly the clusters whose content
# differs from the base. That overlay is then compressed against the same base,
# and convert copies only its own clusters.
set -eu

RAW="${1:?usage: qcow2-layer.sh <disk.raw> <base.qcow2> <output.qcow2>}"
BASE="${2:?usage: qcow2-layer.sh <disk.raw> <base.qcow2> <output.qcow2>}"
OUT="${3:?usage: qcow2-layer.sh <disk.raw> <base.qcow2> <output.qcow2>}"

[ -f "$RAW" ] || { echo "qcow2-layer: missing raw disk $RAW" >&2; exit 1; }
[ -f "$BASE" ] || { echo "qcow2-layer: missing base $BASE (run in its directory)" >&2; exit 1; }

DELTA="$(dirname "$OUT")/.$(basename "$OUT").delta"
rm -f "$DELTA"
trap 'rm -f "$DELTA"' EXIT INT TERM

qemu-img create -q -f qcow2 -b "$RAW" -F raw "$DELTA"
qemu-img rebase -f qcow2 -b "$BASE" -F qcow2 "$DELTA"
qemu-img convert -f qcow2 -O qcow2 -c -m 8 -W -B "$BASE" -F qcow2 "$DELTA" "$OUT"
# The layer must read exactly like the disk the recipe produced.
qemu-img compare -q -f raw -F qcow2 "$RAW" "$OUT"
