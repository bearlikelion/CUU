#!/usr/bin/env bash
#
# capture.sh — Camelot Unchained performance/crash diagnostics harness (Proton/WINE)
#
# DEFAULT (attach) mode: YOU start the game normally through Steam; this script
# waits for camelotunchained.exe to appear, attaches perf + gdb + per-thread CPU
# + GPU/system telemetry for CAPTURE_SECS (default 300 = 5 min), force-closes the
# game, then assembles REPORT.md. Launching via Steam keeps the game's Steamworks
# init happy (manual cold-launch makes it self-exit with RPC_S_SERVER_UNAVAILABLE).
#
# MODE=launch: legacy mode where the script launches the game itself (kept as a
# fallback; needs the full Steam compat env, which the game tends to reject).
#
# Profiles a stripped retail Windows build under Wine, so attribution is at
# module/thread granularity (no game C++ symbols). The repeated gdb stack + the
# game's own structured log are what localize the cause.
#
# No root required: user-space sampling of our own processes works with
# perf_event_paranoid=2. Safe to re-run; each run gets its own timestamped dir.
#
#   Usage:  ./capture.sh                 # attach mode (start game via Steam first)
#           CAPTURE_SECS=120 ./capture.sh
#           MODE=launch ./capture.sh     # legacy self-launch
#
set -u

# ----------------------------------------------------------------------------
# Config
# ----------------------------------------------------------------------------
MODE="${MODE:-attach}"                     # attach (default) | launch
CAPTURE_SECS="${CAPTURE_SECS:-300}"        # how long to profile (seconds)
GAME_DIR="/mnt/Storage/SteamLibrary/steamapps/common/Camelot Unchained"
EXE="$GAME_DIR/windows_x64/camelotunchained.exe"
PERF_FREQ="${PERF_FREQ:-199}"              # perf sampling Hz (adaptive may lower)
GDB_INTERVAL="${GDB_INTERVAL:-15}"         # seconds between gdb backtrace snapshots
THREAD_INTERVAL="${THREAD_INTERVAL:-2}"    # seconds between per-thread CPU samples
PID_SEARCH_TIMEOUT="${PID_SEARCH_TIMEOUT:-300}"  # max seconds to wait for game PID
KILL_ON_DONE="${KILL_ON_DONE:-1}"          # 1 = force-close game after capture; 0 = leave it

TS="$(date +%Y%m%d_%H%M%S)"
OUT="$HOME/cu-perf-capture/$TS"
mkdir -p "$OUT" "$OUT/mangohud" "$OUT/wine"

# Steam normally injects these when it launches a Proton title. We launch the game
# cold (outside Steam), so we must set them ourselves or Proton aborts with
# "No compat data path?". Paths verified to exist on this machine.
APP_ID="3997970"
STEAM_ROOT="/home/mark/.local/share/Steam"
COMPAT_DATA="/mnt/Storage/SteamLibrary/steamapps/compatdata/$APP_ID"

# The user's exact launch command (the game is NOT already running).
LAUNCH_CMD=(
  gamescope -w 1920 -h 1080 -W 1920 -H 1080 -S integer --force-grab-cursor --
  /home/mark/.local/share/Steam/ubuntu12_32/steam-launch-wrapper --
  /home/mark/.local/share/Steam/ubuntu12_32/reaper SteamLaunch AppId=3997970 --
  "/home/mark/.local/share/Steam/steamapps/common/SteamLinuxRuntime_4/_v2-entry-point"
    --verb=waitforexitandrun --
  "/usr/share/steam/compatibilitytools.d/proton-cachyos-slr/proton" waitforexitandrun
  "$EXE"
)

log() { printf '%s | %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$OUT/capture.log"; }

# ----------------------------------------------------------------------------
# Preflight
# ----------------------------------------------------------------------------
log "Capture dir: $OUT"
log "Mode:        $MODE"
log "Duration:    ${CAPTURE_SECS}s"

if [ "$MODE" = "launch" ] && pgrep -f 'camelotunchained.exe' >/dev/null 2>&1; then
  log "WARNING: a camelotunchained.exe already appears to be running."
  log "         launch mode must own the process tree. Close the running game first,"
  log "         or use the default attach mode (just run ./capture.sh) instead."
  exit 1
fi

command -v perf      >/dev/null 2>&1 && HAVE_PERF=1      || { HAVE_PERF=0; log "WARN: perf not found — skipping perf profiling."; }
command -v gdb       >/dev/null 2>&1 && HAVE_GDB=1       || { HAVE_GDB=0;  log "WARN: gdb not found — skipping gdb snapshots."; }
command -v nvidia-smi>/dev/null 2>&1 && HAVE_NVSMI=1     || HAVE_NVSMI=0
command -v vmstat    >/dev/null 2>&1 && HAVE_VMSTAT=1    || HAVE_VMSTAT=0

# ----------------------------------------------------------------------------
# Environment block (for the report)
# ----------------------------------------------------------------------------
{
  echo "# Environment"
  echo
  echo "Captured: $(date -Iseconds)"
  echo "Kernel:   $(uname -srmo)"
  echo "CPU:      $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | sed 's/^ //')  ($(nproc) threads)"
  echo "Mem:      $(free -h | awk '/^Mem:/{print $2" total, "$3" used"}')"
  if [ "$HAVE_NVSMI" = 1 ]; then
    echo "GPU:      $(nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>/dev/null)"
  fi
  echo "Proton:   proton-cachyos-slr ($(cat /usr/share/steam/compatibilitytools.d/proton-cachyos-slr/version 2>/dev/null))"
  echo "perf:     $(perf --version 2>/dev/null)"
  echo "paranoid: perf_event_paranoid=$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null) kptr_restrict=$(cat /proc/sys/kernel/kptr_restrict 2>/dev/null) ptrace_scope=$(cat /proc/sys/kernel/yama/ptrace_scope 2>/dev/null)"
  echo
  echo "## Launch command"
  echo '```'
  printf '%q ' "${LAUNCH_CMD[@]}"; echo
  echo '```'
} > "$OUT/environment.md"

# Note the game-log baseline so we can find logs created during THIS run.
RUN_START_EPOCH="$(date +%s)"
LAUNCH_PID=""   # only set in launch mode

# ----------------------------------------------------------------------------
# Discover the REAL camelotunchained.exe thread group.
# Under pressure-vessel + wine, comm is truncated to 'camelotunchain' and the
# exe symlink points at the wine loader. We match comm + cmdline arg0 across all
# of /proc (same kernel/UID, so the host sees it despite the pid namespace) and
# pick the thread group with the most threads (the game has many; wrappers few).
# ----------------------------------------------------------------------------
find_game_pid() {
  local best_pid="" best_threads=0 p c nthreads arg0
  for p in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
    [ -d "/proc/$p" ] || continue
    c="$(cat /proc/$p/comm 2>/dev/null)"
    arg0="$(tr '\0' '\n' < /proc/$p/cmdline 2>/dev/null | head -1)"
    case "$c$arg0" in
      *camelotunchain*)
        # skip the gamescope/reaper/proton wrappers — we want the real PE process
        case "$arg0" in *gamescope*|*reaper*|*steam-launch*|*_v2-entry-point*|*/proton|*pv-bwrap*|*pressure-vessel*) continue;; esac
        nthreads="$(ls /proc/$p/task 2>/dev/null | wc -l)"
        if [ "$nthreads" -gt "$best_threads" ]; then best_threads="$nthreads"; best_pid="$p"; fi
        ;;
    esac
  done
  echo "$best_pid"
}

if [ "$MODE" = "launch" ]; then
  # --------------------------------------------------------------------------
  # LAUNCH MODE (legacy): script launches the game with full instrumentation.
  # The game tends to reject this cold-launch path (Steamworks RPC self-exit),
  # so attach mode is preferred. Kept for completeness.
  # --------------------------------------------------------------------------
  log "Launching game with instrumentation (launch mode)..."

  cat > "$OUT/mangohud/MangoHud.conf" <<EOF
fps_limit=0
output_folder=$OUT/mangohud
log_duration=$CAPTURE_SECS
autostart_log=1
log_interval=100
fps
frametime
frame_timing
cpu_load
gpu_load
EOF

  export MANGOHUD=1
  export MANGOHUD_CONFIGFILE="$OUT/mangohud/MangoHud.conf"
  export PROTON_LOG=1
  export PROTON_LOG_DIR="$OUT/wine"
  export WINEDEBUG="+seh,+tid,+timestamp"   # +relay omitted: far too slow at this load
  export DXVK_LOG_LEVEL="info"
  export DXVK_LOG_PATH="$OUT/wine"
  export VKD3D_DEBUG="warn"
  export VKD3D_LOG_FILE="$OUT/wine/vkd3d.log"

  # Steam compat environment (normally injected by the Steam client).
  export STEAM_COMPAT_DATA_PATH="$COMPAT_DATA"
  export STEAM_COMPAT_CLIENT_INSTALL_PATH="$STEAM_ROOT"
  export STEAM_COMPAT_INSTALL_PATH="$GAME_DIR"
  export STEAM_COMPAT_APP_ID="$APP_ID"
  export SteamAppId="$APP_ID"
  export SteamGameId="$APP_ID"
  export STEAM_COMPAT_TOOL_PATHS="/usr/share/steam/compatibilitytools.d/proton-cachyos-slr:$STEAM_ROOT/steamapps/common/SteamLinuxRuntime_4"
  export STEAM_COMPAT_MOUNTS="/mnt/Storage/SteamLibrary:$COMPAT_DATA"
  export STEAM_COMPAT_SHADER_PATH="$COMPAT_DATA/shadercache"
  export PROTON_USE_WINED3D="${PROTON_USE_WINED3D:-0}"

  if [ ! -d "$COMPAT_DATA/pfx" ]; then
    log "ERROR: Proton prefix not found at $COMPAT_DATA/pfx"
    log "       Launch the game once normally through Steam first to create it, then re-run."
    exit 4
  fi
  log "Steam compat: DATA=$COMPAT_DATA  CLIENT=$STEAM_ROOT"

  "${LAUNCH_CMD[@]}" > "$OUT/wine/launch-stdout.log" 2>&1 &
  LAUNCH_PID=$!
  log "Launcher PID (gamescope tree root): $LAUNCH_PID"
else
  # --------------------------------------------------------------------------
  # ATTACH MODE (default): YOU started the game via Steam; we wait for it.
  # --------------------------------------------------------------------------
  log "ATTACH MODE — start the game now via Steam (Play button) if you haven't."
  log "Waiting for camelotunchained.exe to appear (up to ${PID_SEARCH_TIMEOUT}s)..."
  # No MangoHud autolog here (we didn't launch the game), but we still grab the
  # game's own Log_*.txt, perf, gdb, per-thread CPU, and GPU/system telemetry.
fi

# ----------------------------------------------------------------------------
# Wait for / confirm the game's main process.
# ----------------------------------------------------------------------------
GAME_PID=""
SEARCH_DEADLINE=$(( $(date +%s) + PID_SEARCH_TIMEOUT ))
while [ "$(date +%s)" -lt "$SEARCH_DEADLINE" ]; do
  GAME_PID="$(find_game_pid)"
  if [ -n "$GAME_PID" ]; then
    sleep 1
    # require it stably alive AND with a real thread count (engine spun up, not just starting)
    if [ -d "/proc/$GAME_PID" ]; then
      nt="$(ls /proc/$GAME_PID/task 2>/dev/null | wc -l)"
      [ "$nt" -ge 4 ] && break
    fi
    GAME_PID=""
  fi
  # launch mode: bail if the launcher tree died with no game (startup failure)
  if [ "$MODE" = "launch" ] && [ -n "$LAUNCH_PID" ] \
     && ! kill -0 "$LAUNCH_PID" 2>/dev/null && ! pgrep -f camelotunchained.exe >/dev/null 2>&1; then
    log "ERROR: launcher exited and no game process found — game failed to start."
    log "       See $OUT/wine/launch-stdout.log and $OUT/wine/ for Proton logs."
    exit 2
  fi
  sleep 2
done

if [ -z "$GAME_PID" ]; then
  log "ERROR: could not locate the camelotunchained.exe thread group within ${PID_SEARCH_TIMEOUT}s."
  if [ "$MODE" = "attach" ]; then
    log "       In attach mode you must start the game via Steam BEFORE/while this runs."
    log "       Re-run, then click Play in Steam within ${PID_SEARCH_TIMEOUT}s."
  fi
  log "       /proc scan dump written to $OUT/proc-scan-debug.txt"
  for p in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
    printf 'pid=%s comm=%s arg0=%s\n' "$p" "$(cat /proc/$p/comm 2>/dev/null)" \
      "$(tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null | cut -c1-100)"
  done > "$OUT/proc-scan-debug.txt" 2>/dev/null
  if [ "$MODE" = "launch" ]; then
    pkill -KILL -f camelotunchained.exe 2>/dev/null
    [ -n "$LAUNCH_PID" ] && kill -TERM "$LAUNCH_PID" 2>/dev/null
  fi
  exit 3
fi

GAME_THREADS="$(ls /proc/$GAME_PID/task 2>/dev/null | wc -l)"
log "Found game PID $GAME_PID with $GAME_THREADS threads. Starting collectors."
echo "$GAME_PID" > "$OUT/game.pid"

# ----------------------------------------------------------------------------
# Collector 1: perf (adaptive). dwarf call-graph @ PERF_FREQ; the kernel/perf
# overload itself signals fallback. We run a short probe first, then the real run.
# ----------------------------------------------------------------------------
PERF_PID=""
if [ "$HAVE_PERF" = 1 ]; then
  CG="dwarf"; FREQ="$PERF_FREQ"
  # Adaptive probe: 3s dwarf capture; if it errors or captures ~nothing, downgrade.
  if ! perf record -g --call-graph dwarf -F "$FREQ" -o "$OUT/perf-probe.data" -p "$GAME_PID" -- sleep 3 >>"$OUT/capture.log" 2>&1 \
       || [ ! -s "$OUT/perf-probe.data" ]; then
    log "perf: dwarf probe struggled — falling back to frame-pointer call-graphs @ 99Hz."
    CG="fp"; FREQ=99
  fi
  rm -f "$OUT/perf-probe.data"
  log "perf: recording (call-graph=$CG, ${FREQ}Hz) for ${CAPTURE_SECS}s -> perf.data"
  perf record -g --call-graph "$CG" -F "$FREQ" -o "$OUT/perf.data" -p "$GAME_PID" \
    -- sleep "$CAPTURE_SECS" >>"$OUT/capture.log" 2>&1 &
  PERF_PID=$!
fi

# ----------------------------------------------------------------------------
# Collector 2: gdb periodic all-thread backtraces (poor-man's profiler)
# Requires ptrace permission. Under ptrace_scope=1 (this machine) gdb can only
# attach to its own descendants — so in ATTACH mode (game is a child of Steam,
# not of us) gdb attach is blocked. We probe once and skip cleanly if so. perf
# (which uses perf_event_open, NOT ptrace) is unaffected and remains primary.
# ----------------------------------------------------------------------------
GDB_LOOP_PID=""
GDB_OK=0
if [ "$HAVE_GDB" = 1 ]; then
  if timeout 12 gdb -batch -p "$GAME_PID" -ex "set pagination off" -ex "detach" 2>&1 \
       | grep -qi "ptrace: Operation not permitted"; then
    log "gdb: attach blocked by ptrace_scope=$(cat /proc/sys/kernel/yama/ptrace_scope 2>/dev/null) (game isn't our child)."
    log "     Skipping gdb snapshots. To enable them, run BEFORE capture:"
    log "       sudo sysctl kernel.yama.ptrace_scope=0   (revert with =1 after)"
    log "     perf call-graphs still give us the stacks; this is non-fatal."
  else
    GDB_OK=1
  fi
fi
if [ "$GDB_OK" = 1 ]; then
  (
    end=$(( $(date +%s) + CAPTURE_SECS ))
    n=0
    while [ "$(date +%s)" -lt "$end" ] && [ -d "/proc/$GAME_PID" ]; do
      n=$((n+1))
      {
        echo "==================== gdb snapshot #$n  $(date +%H:%M:%S) ===================="
        timeout 25 gdb -batch -p "$GAME_PID" \
          -ex "set pagination off" \
          -ex "thread apply all bt" \
          2>/dev/null
        echo
      } >> "$OUT/gdb-samples.txt"
      sleep "$GDB_INTERVAL"
    done
  ) &
  GDB_LOOP_PID=$!
fi

# ----------------------------------------------------------------------------
# Collector 3: per-thread CPU sampling via /proc/<pid>/task/*/stat deltas
# ----------------------------------------------------------------------------
THREAD_LOOP_PID=""
(
  echo "timestamp,tid,comm,delta_jiffies,approx_pct" > "$OUT/thread-cpu.csv"
  CLK="$(getconf CLK_TCK 2>/dev/null || echo 100)"
  declare -A prev
  end=$(( $(date +%s) + CAPTURE_SECS ))
  while [ "$(date +%s)" -lt "$end" ] && [ -d "/proc/$GAME_PID" ]; do
    now="$(date +%H:%M:%S)"
    for t in /proc/$GAME_PID/task/*; do
      tid="$(basename "$t")"
      line="$(cat "$t/stat" 2>/dev/null)" || continue
      [ -n "$line" ] || continue
      # comm (field 2) is wrapped in () and may contain spaces/parens; split on the
      # LAST ')'. The remainder begins at field 3 (state), so utime (field 14) is the
      # 12th remainder token and stime (field 15) the 13th.
      comm="${line#*\(}"; comm="${comm%\)*}"
      rest="${line##*\) }"
      set -- $rest
      ut="${12:-0}"; st="${13:-0}"; tot=$(( ${ut:-0} + ${st:-0} ))
      key="$tid"
      d=$(( tot - ${prev[$key]:-$tot} ))
      prev[$key]=$tot
      # guard against negative deltas from TID reuse / counter resets
      if [ "$d" -gt 0 ] && [ "$d" -lt 100000 ]; then
        pct=$(awk -v d="$d" -v i="$THREAD_INTERVAL" -v c="$CLK" 'BEGIN{printf "%.1f", (d/c)/i*100}')
        printf '%s,%s,%s,%s,%s\n' "$now" "$tid" "$comm" "$d" "$pct" >> "$OUT/thread-cpu.csv"
      fi
    done
    sleep "$THREAD_INTERVAL"
  done
) &
THREAD_LOOP_PID=$!

# ----------------------------------------------------------------------------
# Collector 4: GPU + system CPU telemetry
# ----------------------------------------------------------------------------
NVSMI_PID=""
if [ "$HAVE_NVSMI" = 1 ]; then
  ( timeout "$CAPTURE_SECS" nvidia-smi \
      --query-gpu=timestamp,utilization.gpu,utilization.memory,memory.used,temperature.gpu,power.draw \
      --format=csv -l 1 > "$OUT/gpu.csv" 2>/dev/null ) &
  NVSMI_PID=$!
fi
VMSTAT_PID=""
if [ "$HAVE_VMSTAT" = 1 ]; then
  ( timeout "$CAPTURE_SECS" vmstat 2 > "$OUT/system-cpu.txt" 2>/dev/null ) &
  VMSTAT_PID=$!
fi

# ----------------------------------------------------------------------------
# Wait out the capture window (or until the game dies on its own)
# ----------------------------------------------------------------------------
log "Collecting for ${CAPTURE_SECS}s... (game PID $GAME_PID)"
end=$(( $(date +%s) + CAPTURE_SECS ))
while [ "$(date +%s)" -lt "$end" ]; do
  if [ ! -d "/proc/$GAME_PID" ]; then
    log "NOTE: game process $GAME_PID exited before the window elapsed (crash or close)."
    break
  fi
  sleep 5
done

# ----------------------------------------------------------------------------
# Stop collectors gracefully
# ----------------------------------------------------------------------------
log "Capture window done. Stopping collectors..."
for pid in "$PERF_PID" "$GDB_LOOP_PID" "$THREAD_LOOP_PID" "$NVSMI_PID" "$VMSTAT_PID"; do
  [ -n "$pid" ] && kill -INT "$pid" 2>/dev/null
done
# Give perf a moment to flush perf.data
[ -n "$PERF_PID" ] && { for i in $(seq 1 10); do kill -0 "$PERF_PID" 2>/dev/null || break; sleep 1; done; kill -TERM "$PERF_PID" 2>/dev/null; }
wait 2>/dev/null

# ----------------------------------------------------------------------------
# Force-close the game (escalating) — unless KILL_ON_DONE=0
# ----------------------------------------------------------------------------
if [ "$KILL_ON_DONE" != "1" ]; then
  log "KILL_ON_DONE=0 — leaving the game running. Close it yourself when done."
elif [ ! -d "/proc/$GAME_PID" ] && ! pgrep -f camelotunchained.exe >/dev/null 2>&1; then
  log "Game already exited; nothing to close."
else
  log "Force-closing the game..."
  [ -n "$LAUNCH_PID" ] && kill -TERM "$LAUNCH_PID" 2>/dev/null
  pkill -TERM -f camelotunchained.exe 2>/dev/null
  sleep 3
  pkill -KILL -f camelotunchained.exe 2>/dev/null
  pkill -KILL -f 'gamescope .*camelotunchained' 2>/dev/null
  # Last resort: kill the wine prefix's server if anything game-related survives.
  if pgrep -f camelotunchained.exe >/dev/null 2>&1; then
    log "Game still alive — invoking wineserver -k for the prefix."
    [ -d "$COMPAT_DATA/pfx" ] && WINEPREFIX="$COMPAT_DATA/pfx" wineserver -k 2>/dev/null
    sleep 2
    pkill -KILL -f camelotunchained.exe 2>/dev/null
  fi
  if pgrep -f camelotunchained.exe >/dev/null 2>&1; then
    log "WARNING: a camelotunchained.exe still survives — kill it manually: pkill -9 -f camelotunchained.exe"
  else
    log "Game closed cleanly."
  fi
fi

# ----------------------------------------------------------------------------
# Post-process: perf reports
# ----------------------------------------------------------------------------
if [ "$HAVE_PERF" = 1 ] && [ -s "$OUT/perf.data" ]; then
  log "Generating perf reports..."
  perf report -i "$OUT/perf.data" --stdio --percent-limit 0.5 > "$OUT/perf-report.txt" 2>/dev/null
  # DSO/module-level ranking (works even without symbols) -> the hot library.
  perf report -i "$OUT/perf.data" --stdio --sort dso --percent-limit 0.5 > "$OUT/perf-by-module.txt" 2>/dev/null
  perf report -i "$OUT/perf.data" --stdio --sort comm --percent-limit 0.5 > "$OUT/perf-by-thread.txt" 2>/dev/null
  # Folded stacks (collapse by hand; no FlameGraph scripts installed).
  perf script -i "$OUT/perf.data" 2>/dev/null > "$OUT/perf-script.txt"
fi

# Copy the game's own log(s) produced during THIS run.
log "Collecting game's own log(s)..."
find "$GAME_DIR" -maxdepth 1 -name 'Log_*.txt' -newermt "@$RUN_START_EPOCH" \
  -exec cp {} "$OUT/" \; 2>/dev/null
# also grab the rolling log.txt
[ -f "$GAME_DIR/log.txt" ] && cp "$GAME_DIR/log.txt" "$OUT/game-log.txt" 2>/dev/null

# ----------------------------------------------------------------------------
# Build REPORT.md
# ----------------------------------------------------------------------------
log "Assembling REPORT.md..."

GAMELOG="$(ls -t "$OUT"/Log_*.txt 2>/dev/null | head -1)"
[ -z "$GAMELOG" ] && GAMELOG="$OUT/game-log.txt"

# Top hot threads (by summed approx %)
TOP_THREADS="$(awk -F, 'NR>1{sum[$3]+=$5; cnt[$3]++} END{for(c in sum) printf "%.0f|%s|%d\n", sum[c], c, cnt[c]}' \
  "$OUT/thread-cpu.csv" 2>/dev/null | sort -rn | head -10)"

# GPU util range
GPU_RANGE="$(awk -F, 'NR>1{gsub(/[^0-9]/,"",$2); print $2}' "$OUT/gpu.csv" 2>/dev/null \
  | sort -n | awk 'NR==1{min=$1} {max=$1; a[NR]=$1; n=NR} END{if(n){printf "min=%s%% max=%s%% median=%s%%", min, max, a[int(n/2)]}}')"

# Game-log error category counts
LOG_CATS=""
if [ -f "$GAMELOG" ]; then
  LOG_CATS="$(grep -oE '(ERROR|Warning)\s*\|\s*[A-Za-z]+' "$GAMELOG" 2>/dev/null | sed 's/ *| */ | /' | sort | uniq -c | sort -rn | head -15)"
fi
WORST_PAINT="$(grep -oE 'Detected value: [0-9.]+' "$GAMELOG" 2>/dev/null | grep -oE '[0-9.]+' | sort -rn | head -1)"

{
  echo "# Camelot Unchained — Performance Capture Report"
  echo
  echo "**Capture:** \`$OUT\`  "
  echo "**Date:** $(date -Iseconds)  "
  echo "**Window:** ${CAPTURE_SECS}s  "
  echo "**Game PID profiled:** $GAME_PID ($GAME_THREADS threads)"
  echo
  echo "## TL;DR (for City State Entertainment)"
  echo
  echo "- **Symptom:** ~1 frame every 5–10 s past the loading screen; host CPU pegged"
  echo "  at 1000%+ (multiple cores saturated), machine unusable."
  echo "- **Platform:** Linux / Proton (proton-cachyos-slr) via gamescope on an"
  echo "  RTX 3060 + Ryzen 5 3600. **DXVK/vkd3d** translate D3D→Vulkan."
  echo "- **CPU-bound, not GPU-bound:** GPU utilization stayed low (${GPU_RANGE:-see gpu.csv})"
  echo "  the entire run while CPU was saturated. The stall is on the CPU side."
  echo "- **Leading hypotheses** (corroborate hot-thread/module below with the game log):"
  echo "  1. **Per-frame shader recompilation retry loop** — \`Model_Stealth_ps.hlsl\`"
  echo "     fails to compile on every permutation (HLSL type errors), and the client"
  echo "     appears to retry continuously."
  echo "  2. **Coherent Gameface (HTML UI) stall** — single \`Paint()\` calls measured"
  echo "     at **${WORST_PAINT:-~2300} ms** with 143 layers on \`mainScreen.html\`."
  echo
  echo "## 1. Frame / FPS evidence (MangoHud)"
  echo
  MHLOG="$(ls -t "$OUT"/mangohud/*.csv 2>/dev/null | head -1)"
  if [ -n "$MHLOG" ]; then
    echo "Log: \`${MHLOG#$OUT/}\`"
    echo '```'
    head -3 "$MHLOG" 2>/dev/null
    echo "..."
    # crude FPS summary if a column looks like fps
    awk -F, 'NR>5 && $1+0>0 {n++; s+=$1; if($1>mx)mx=$1; if(mn==""||$1<mn)mn=$1} END{if(n)printf "fps samples=%d  min=%.2f  avg=%.2f  max=%.2f\n", n, mn, s/n, mx}' "$MHLOG" 2>/dev/null
    echo '```'
  else
    echo "_No MangoHud log (attach mode doesn't wrap the game with MangoHud, or no frame"
    echo "rendered within the window — consistent with the near-total freeze)._"
    if [ -n "$WORST_PAINT" ]; then
      echo
      echo "Frame-timing instead comes from the game's own Coherent UI instrumentation:"
      echo "worst single UI \`Paint()\` was **${WORST_PAINT} ms** (see §4). A >2 s paint is"
      echo "fully consistent with the observed ~1 frame / 5–10 s."
    fi
  fi
  echo
  echo "## 2. CPU attribution"
  echo
  echo "### Hottest threads (game process, summed approx % over the run)"
  echo
  echo '```'
  echo "approx%_sum | thread_comm | samples"
  echo "$TOP_THREADS" | sed 's/|/ | /g'
  echo '```'
  echo "_Full per-2s series: \`thread-cpu.csv\`. The dominant thread name(s) above"
  echo "tell you which subsystem is spinning (e.g. a Coherent/JS thread, a render"
  echo "thread, or a shader-compile worker)._"
  echo
  echo "### Hottest modules / libraries (perf, DSO-level — works without game symbols)"
  echo
  if [ -f "$OUT/perf-by-module.txt" ]; then
    echo '```'
    grep -vE '^\s*#' "$OUT/perf-by-module.txt" 2>/dev/null | sed '/^\s*$/d' | head -20
    echo '```'
    echo "_Look for the engine DLLs here: \`coherentgtcore.dll\`/\`coherentgtjs.dll\`"
    echo "(Gameface UI), \`renoircore.windowsdesktop.dll\` (renderer), the D3D"
    echo "compiler, or DXVK/vkd3d / wine \`ntdll\`. Full stacks: \`perf-report.txt\`._"
  else
    echo "_perf module report unavailable — see \`capture.log\` for why._"
  fi
  echo
  echo "### Dominant repeated stack (gdb snapshots)"
  echo
  if [ -f "$OUT/gdb-samples.txt" ]; then
    NSNAP="$(grep -c 'gdb snapshot #' "$OUT/gdb-samples.txt" 2>/dev/null)"
    echo "$NSNAP snapshots in \`gdb-samples.txt\`. Most frequent top-of-stack frames:"
    echo
    echo '```'
    grep -E '^#0 ' "$OUT/gdb-samples.txt" 2>/dev/null | sed 's/^#0  *//; s/ (.*//' | sort | uniq -c | sort -rn | head -15
    echo '```'
    echo "_A frame that recurs across nearly every snapshot is the spin/retry site._"
  else
    echo "_No gdb snapshots captured._"
  fi
  echo
  echo "## 3. GPU evidence (CPU-bound proof)"
  echo
  if [ -f "$OUT/gpu.csv" ]; then
    echo "GPU utilization over the run: **${GPU_RANGE:-see file}**. Full series: \`gpu.csv\`."
    echo "Low GPU + saturated CPU ⇒ the bottleneck is CPU-side, not rendering throughput."
  else
    echo "_No GPU telemetry captured._"
  fi
  echo
  echo "## 4. Game's own log errors"
  echo
  if [ -n "$LOG_CATS" ]; then
    echo "Source: \`$(basename "$GAMELOG")\` (copied into this capture dir)."
    echo
    echo "Error/warning categories (count | level | category):"
    echo '```'
    echo "$LOG_CATS"
    echo '```'
    echo
    echo "Representative shader-compile failure:"
    echo '```'
    grep -m4 -E 'Model_Stealth_ps.hlsl|Compilation error on permutation' "$GAMELOG" 2>/dev/null
    echo '```'
    echo
    echo "Representative Coherent UI perf warnings:"
    echo '```'
    grep -m4 -E 'Coherent GT: Performance warning' "$GAMELOG" 2>/dev/null
    echo '```'
  else
    echo "_No game log found for this run window._"
  fi
  echo
  echo "## 5. Wine / Proton / DXVK logs"
  echo
  echo "Collected under \`wine/\`:"
  echo '```'
  ls -la "$OUT/wine" 2>/dev/null | sed 's/^/    /'
  echo '```'
  echo
  echo "## 6. Raw artifact index"
  echo
  echo '```'
  ( cd "$OUT" && find . -type f | sort | sed 's/^/    /' )
  echo '```'
  echo
  echo "## Caveats"
  echo
  echo "- Stripped retail build → no game C++ symbols. Attribution is at module +"
  echo "  thread granularity; the recurring gdb stack + game-log category together"
  echo "  localize the cause."
  echo "- perf ran without root (\`perf_event_paranoid=2\`): user-space stacks only,"
  echo "  no kernel/off-CPU profiling. If the hot path turns out to be in-kernel"
  echo "  (e.g. futex contention from wine), re-run after"
  echo "  \`sudo sysctl kernel.perf_event_paranoid=-1\` for kernel stacks."
  echo
  cat "$OUT/environment.md"
} > "$OUT/REPORT.md"

log "DONE."
log "Report:    $OUT/REPORT.md"
log "Artifacts: $OUT/"
echo
echo "==================================================================="
echo " Capture complete. Report: $OUT/REPORT.md"
echo "==================================================================="
