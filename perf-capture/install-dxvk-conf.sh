#!/usr/bin/env bash
#
# install-dxvk-conf.sh — enable the DXVK HUD + log for Camelot Unchained.
#
# IMPORTANT: a dxvk.conf placed only next to the exe was NOT picked up (no HUD,
# no log). DXVK searches for dxvk.conf in this order: $DXVK_CONFIG_FILE, then the
# process CWD, then the exe dir. This game runs with CWD = the GAME ROOT (it loads
# assets/spuds relative to the parent), not windows_x64 — so the exe-dir copy can
# be missed. We therefore drop the conf in BOTH the game root (CWD) and next to
# the exe. The env-var method (printed below) is the most reliable fallback.
#
# Reversible: ./install-dxvk-conf.sh remove
#
set -u
ROOT="/mnt/Storage/SteamLibrary/steamapps/common/Camelot Unchained"
EXE_DIR="$ROOT/windows_x64"
CONFS=("$ROOT/dxvk.conf" "$EXE_DIR/dxvk.conf")

if [ "${1:-}" = "remove" ]; then
  for c in "${CONFS[@]}"; do [ -f "$c" ] && { rm -f "$c"; echo "removed $c"; }; done
  exit 0
fi

read -r -d '' BODY <<'EOF'
# Temporary diagnostic config (Camelot Unchained perf investigation).
# Remove with: install-dxvk-conf.sh remove

# On-screen HUD: fps, frametime graph, GPU load, draw calls, submissions,
# pipeline count, and VRAM/memory. This splits "VRAM full" from "drawing too much".
dxvk.hud = fps,frametimes,gpuload,drawcalls,submissions,pipelines,memory,version

# Make the HUD large enough to read inside gamescope's integer-scaled output.
dxvk.hudScale = 1.5

# Write DXVK's own log (memory allocations, pipeline compiles).
dxvk.logLevel = info
EOF

for c in "${CONFS[@]}"; do printf '%s\n' "$BODY" > "$c" && echo "wrote $c"; done

cat <<'NOTE'

Done. Two ways to get the HUD on the next launch:

A) The conf files above (CWD + exe dir) — try this first.

B) MORE RELIABLE — set it as a Steam launch option (env var, no file lookup):
   In Steam > Camelot Unchained > Properties > Launch Options, prepend:

     DXVK_HUD=fps,frametimes,gpuload,drawcalls,submissions,pipelines,memory,version DXVK_HUD_SCALE=1.5 %command%

   (Keep your gamescope wrapper after %command% as before.)

If the HUD STILL doesn't show under gamescope, the overlay may be composited
away — test once WITHOUT gamescope (run the bare proton command) to confirm DXVK
is drawing it, then we know it's a gamescope-layer issue, not DXVK.

Then capture:  CAPTURE_SECS=120 ~/cu-perf-capture/gpu-diag.sh
Clean up:      ~/cu-perf-capture/install-dxvk-conf.sh remove
NOTE
