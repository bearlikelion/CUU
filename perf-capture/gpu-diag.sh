#!/usr/bin/env bash
#
# gpu-diag.sh — GPU-bound diagnostic for Camelot Unchained (companion to capture.sh)
#
# The 20260603_073051 capture showed GPU pegged at 100% util + 100% memory-controller
# with VRAM ~11/12 GB at MINIMUM graphics settings and <10 fps. That's abnormal and
# GPU-bound (CPU threads were blocked waiting on the GPU). This script answers the
# split question: is it VRAM-CAPACITY bound, VRAM-BANDWIDTH bound, redundant DRAW
# work, or GPU CLOCK THROTTLING?
#
# It is attach-mode only: start the game via Steam first, then run this. It does NOT
# launch the game (so it can't set the game's env) — DXVK draw-call/memory telemetry
# comes from a dxvk.conf you place next to the exe (see ./install-dxvk-conf.sh), which
# DXVK reads with no env var. This script adds the GPU-side telemetry capture.sh lacks:
#   * nvidia-smi with CLOCKS + THROTTLE REASONS (detects throttling)
#   * nvidia-smi pmon (per-process sm%/mem% — the game's real GPU load)
#   * per-process VRAM attribution (proves the game owns the 11 GB)
#   * the DXVK *_d3d11.log / *_dxgi.log (device memory budget, swapchain/backbuffer
#     size, pipeline info), if dxvk.conf logging is on. DXVK writes these to
#     DXVK_LOG_PATH, else the launcher CWD (~/cu-perf-capture in practice), NOT next
#     to the exe — so this collects from all those locations.
#   * the game's own live Log_*.txt
#
set -u

CAPTURE_SECS="${CAPTURE_SECS:-120}"
GAME_DIR="/mnt/Storage/SteamLibrary/steamapps/common/Camelot Unchained"
TS="$(date +%Y%m%d_%H%M%S)"
OUT="$HOME/cu-perf-capture/gpu-$TS"
mkdir -p "$OUT"

log() { printf '%s | %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$OUT/gpu-diag.log"; }

command -v nvidia-smi >/dev/null 2>&1 || { echo "nvidia-smi not found"; exit 1; }

log "GPU diagnostic dir: $OUT  (window ${CAPTURE_SECS}s, attach mode)"

# --- find the game (same /proc scan as capture.sh) ---
find_game_pid() {
  local best="" bt=0 p c a n
  for p in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
    [ -d "/proc/$p" ] || continue
    c="$(cat /proc/$p/comm 2>/dev/null)"; a="$(tr '\0' '\n' < /proc/$p/cmdline 2>/dev/null | head -1)"
    case "$c$a" in *camelotunchain*)
      case "$a" in *gamescope*|*reaper*|*steam-launch*|*_v2-entry-point*|*/proton|*pv-bwrap*|*pressure-vessel*) continue;; esac
      n="$(ls /proc/$p/task 2>/dev/null | wc -l)"; [ "$n" -gt "$bt" ] && { bt="$n"; best="$p"; } ;;
    esac
  done
  echo "$best"
}

log "Waiting for camelotunchained.exe (start it via Steam now if needed)..."
GAME_PID=""; deadline=$(( $(date +%s) + 180 ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  GAME_PID="$(find_game_pid)"
  [ -n "$GAME_PID" ] && [ -d "/proc/$GAME_PID" ] && [ "$(ls /proc/$GAME_PID/task 2>/dev/null | wc -l)" -ge 4 ] && break
  GAME_PID=""; sleep 2
done
[ -z "$GAME_PID" ] && { log "ERROR: game not found within 180s."; exit 2; }
log "Game PID $GAME_PID — starting GPU telemetry."

# --- 1. fine GPU telemetry WITH clocks + throttle reasons (1 Hz) ---
( timeout "$CAPTURE_SECS" nvidia-smi \
    --query-gpu=timestamp,utilization.gpu,utilization.memory,memory.used,memory.total,clocks.sm,clocks.mem,temperature.gpu,power.draw,power.limit,clocks_throttle_reasons.active \
    --format=csv -lms 1000 > "$OUT/gpu-detailed.csv" 2>/dev/null ) &

# --- 2. per-process GPU load (sm%/mem%/enc/dec) — the game's actual GPU work ---
( timeout "$CAPTURE_SECS" nvidia-smi pmon -d 1 -s um > "$OUT/gpu-pmon.txt" 2>/dev/null ) &

# --- 3. per-process VRAM attribution, every 2s (proves who owns the 11 GB) ---
( end=$(( $(date +%s) + CAPTURE_SECS ))
  echo "timestamp,pid,used_gpu_memory_MiB,process_name" > "$OUT/gpu-vram-by-proc.csv"
  while [ "$(date +%s)" -lt "$end" ]; do
    ts="$(date +%H:%M:%S)"
    nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader 2>/dev/null \
      | while IFS=, read -r pid mem; do printf '%s,%s,%s,compute\n' "$ts" "$(echo $pid|tr -d ' ')" "$(echo $mem|tr -d ' MiB')"; done >> "$OUT/gpu-vram-by-proc.csv"
    # graphics apps (the game) via nvidia-smi default process list
    nvidia-smi --query-gpu=memory.used --format=csv,noheader 2>/dev/null | sed "s/^/$ts,ALL_GPU,/; s/ MiB/,total/" >> "$OUT/gpu-vram-by-proc.csv"
    sleep 2
  done ) &

# --- 4. grab the DXVK log if dxvk.conf logging produced one (game dir or prefix) ---
log "Collecting for ${CAPTURE_SECS}s..."
end=$(( $(date +%s) + CAPTURE_SECS ))
while [ "$(date +%s)" -lt "$end" ]; do [ -d "/proc/$GAME_PID" ] || { log "game exited early"; break; }; sleep 5; done
wait 2>/dev/null

# DXVK writes camelotunchained_d3d11.log / _dxgi.log to DXVK_LOG_PATH, else the
# process CWD (= the dir Steam launched from, in practice ~/cu-perf-capture/), and
# only sometimes next to the exe. Search all of them and copy the newest match of
# each name. NOTE: DXVK rewrites these per game launch (not per capture), so they
# may be older than this window — copy regardless of mtime, but warn if stale.
DXVK_DIRS=( "${DXVK_LOG_PATH:-}" "$HOME/cu-perf-capture" "$GAME_DIR/windows_x64" "$GAME_DIR" )
copy_newest() {
  # copy_newest <name-glob> <dest-basename> <search-dir>...
  local glob="$1" dest="$2"; shift 2
  local newest="" f
  for d in "$@"; do
    [ -n "$d" ] && [ -d "$d" ] || continue
    for f in "$d"/$glob; do
      [ -f "$f" ] || continue
      [ -z "$newest" ] || [ "$f" -nt "$newest" ] && newest="$f"
    done
  done
  if [ -n "$newest" ]; then
    cp -f "$newest" "$OUT/$dest"
    # flag if the file predates this capture window (likely a stale prior-launch log)
    if [ -z "$(find "$newest" -newermt "@$(( $(date +%s) - CAPTURE_SECS - 60 ))" 2>/dev/null)" ]; then
      log "  WARNING: $dest is older than this window (from a prior game launch): $newest"
    else
      log "  copied $dest <- $newest"
    fi
  else
    log "  MISSING: no $glob found in: $*"
  fi
}

log "Collecting logs..."
copy_newest 'camelotunchained_d3d11.log' 'camelotunchained_d3d11.log' "${DXVK_DIRS[@]}"
copy_newest 'camelotunchained_dxgi.log'  'camelotunchained_dxgi.log'  "${DXVK_DIRS[@]}"

# The game's own log: always grab the most recent Log_*.txt from the game dir
# (the game keeps it open and appends; mtime updates continuously while running),
# regardless of the mtime window — the live log is the one we want.
GAME_LOG="$(ls -t "$GAME_DIR"/Log_*.txt 2>/dev/null | head -1)"
if [ -n "$GAME_LOG" ]; then
  cp -f "$GAME_LOG" "$OUT/$(basename "$GAME_LOG")"
  log "  copied game log <- $GAME_LOG"
else
  log "  MISSING: no Log_*.txt in $GAME_DIR"
fi

# --- analysis ---
log "Analyzing..."
{
  echo "# GPU diagnostic — $(date -Iseconds)"
  echo
  echo "## GPU utilization / VRAM / clocks / throttle"
  awk -F, 'NR>1{
    gsub(/[^0-9]/,"",$2);  gu+=$2; n++; if($2+0>mxgu)mxgu=$2;
    gsub(/[^0-9]/,"",$3);  mu+=$3; if($3+0>mxmu)mxmu=$3;
    gsub(/[^0-9]/,"",$4);  if($4+0>mxv)mxv=$4; if(mnv==""||$4+0<mnv)mnv=$4;
    gsub(/[^0-9]/,"",$6);  sm+=$6;
    gsub(/[^0-9]/,"",$7);  mc+=$7;
    gsub(/[^0-9.]/,"",$9); pw+=$9;
  } END{ if(n){
    printf "GPU util:        avg %.0f%%  max %d%%\n", gu/n, mxgu;
    printf "Mem-ctrl util:   avg %.0f%%  max %d%%   (high = VRAM BANDWIDTH bound)\n", mu/n, mxmu;
    printf "VRAM used:       %d - %d MiB  of total (12288)\n", mnv, mxv;
    printf "SM clock avg:    %.0f MHz\n", sm/n;
    printf "Mem clock avg:   %.0f MHz\n", mc/n;
    printf "Power avg:       %.0f W\n", pw/n;
  }}' "$OUT/gpu-detailed.csv"
  echo
  echo "## Throttle reasons seen (anything other than 0x...0001 'Idle' / 0x0 means throttling)"
  awk -F, 'NR>1{print $NF}' "$OUT/gpu-detailed.csv" | sort | uniq -c | sort -rn | head
  echo
  echo "## Per-process GPU load (pmon: sm% = compute/3D, mem% = memory) — top lines for the game"
  grep -iE 'camelot|C \+G|  G ' "$OUT/gpu-pmon.txt" 2>/dev/null | awk '{print}' | sort | uniq -c | sort -rn | head -10
  echo "(full pmon in gpu-pmon.txt)"
  echo
  echo "## Interpretation guide"
  echo "- VRAM pinned near 12288 + mem-ctrl ~100%  => VRAM CAPACITY+BANDWIDTH bound."
  echo "- SM clock far below ~1700 MHz or throttle reasons set => GPU THROTTLING."
  echo "- High sm% in pmon with low fps at min settings => redundant DRAW work."
  echo "- DXVK *_d3d11.log (if present) shows draw-call/submission counts."
} > "$OUT/GPU-FINDINGS.md"

cat "$OUT/GPU-FINDINGS.md"
log "DONE. Findings: $OUT/GPU-FINDINGS.md"
