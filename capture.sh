#!/bin/bash
# capture.sh: record a Caldera / Snapjack multi-room session for protocol work.
#
# Caldera nodes talk over several channels (see README.md). This script captures all of them
# into a timestamped run dir, alongside a correlated tail of the Caldera log and before/after
# snapshots of the node's config, so wire traffic can be lined up against state changes.
#
# Important lesson, baked into the default filter: the xita audio port is dynamically
# negotiated (e.g. 5000 or 9999), and the audio is unicast between the two nodes. A filter
# scoped only to "known ports" will silently miss the PCM. Always include the peer node's host
# address so every port (including the negotiated xita port) is captured.
#
# Usage:
#   IFACE=eth0 PEER=192.168.1.20 ./capture.sh
#
# Requires tcpdump runnable without root (one-time):
#   sudo setcap cap_net_raw,cap_net_admin+eip /usr/bin/tcpdump
# ...or just run this script with sudo. tshark is recommended for offline analysis.
#
# Stop with Ctrl-C; everything is flushed on exit.

set -euo pipefail

# configuration (override via env) -- set these to YOUR interface and the OTHER node's IP
IFACE="${IFACE:-eth0}"                              # LAN interface Caldera pins multicast to
PEER="${PEER:-192.168.1.20}"                        # the OTHER Caldera node (full host capture)
CFG="${CFG:-$HOME/.config/caldera-music}"           # Caldera config dir
LOG="${LOG:-$CFG/Caldera Music.log}"                # Caldera log file
OUTROOT="${OUTROOT:-$HOME/caldera-capture}"         # where run dirs are written
EXCLUDE_PORTS="${EXCLUDE_PORTS:-22 22000}"          # ssh + Syncthing(QUIC) noise

OUT="$OUTROOT/run-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"

# Build the BPF filter: capture everything to/from the peer node (any port, including the
# negotiated xita PCM port) + Snapjack discovery multicast + the fixed control ports, minus noise.
EXCL=""
for p in $EXCLUDE_PORTS; do EXCL="$EXCL and not port $p"; done
FILTER="(host $PEER or net 224.0.0.0/4 or port 1998 or port 2000 or port 9999 or port 44201 or port 45290 or port 32412 or port 32500)$EXCL"

echo ">> run dir : $OUT"
echo ">> iface   : $IFACE   peer: $PEER"
echo ">> filter  : $FILTER"

echo ">> snapshotting pre-state..."
cp -f "$CFG/devices.json"         "$OUT/devices.before.json" 2>/dev/null || true
cp -f "$CFG/preferences.json"     "$OUT/preferences.before.json" 2>/dev/null || true
cp -f "$CFG/snapjack/State.json"  "$OUT/state.before.json"   2>/dev/null || true
ss -taupn 2>/dev/null | grep -i caldera > "$OUT/sockets.before.txt" || true

echo ">> tailing caldera log..."
tail -n0 -F "$LOG" > "$OUT/caldera.log.tail" 2>/dev/null &
TAIL_PID=$!

cleanup() {
  echo; echo ">> stopping..."
  kill "$TAIL_PID" 2>/dev/null || true
  cp -f "$CFG/devices.json"        "$OUT/devices.after.json" 2>/dev/null || true
  cp -f "$CFG/snapjack/State.json" "$OUT/state.after.json"   2>/dev/null || true
  ss -taupn 2>/dev/null | grep -i caldera > "$OUT/sockets.after.txt" || true
  echo ">> saved to: $OUT"
  ls -la "$OUT"
}
trap cleanup EXIT INT TERM

echo ">>> NOW: in Plexamp, form a multi-room group that includes this local Caldera node,"
echo ">>>      start playback and let it run ~20-30s, nudge the group volume, skip a track,"
echo ">>>      then ungroup. Press Ctrl-C here when finished."
# -s 0 full payloads; -U flush per packet so a kill never loses data; -w pcap.
exec tcpdump -i "$IFACE" -s 0 -U -w "$OUT/traffic.pcap" $FILTER
