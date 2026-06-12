# Camelot Unchained — Linux/Proton performance bug report

**Reporter platform:** Arch Linux, kernel 7.0.9, Steam Play / Proton
(`proton-cachyos-slr`, cachyos-11.0-20260506) via gamescope.
**Hardware:** Ryzen 5 3600 (6c/12t), GeForce RTX 3060 (NVIDIA 595.71.05), 32 GB.
**Client build:** 64-bit Final #218, 2026-06-02 19:07:25Z (from CSE-JENKINS2).
**Shard:** 8 (`hawkingapi.camelotunchained.com`), patch channel 1200.

---

## 1. Primary symptom (what I'm trying to get fixed)

After the loading screen, the client periodically drops to **~1 frame every
5–10 seconds** with the host CPU pegged at **1000%+** (most cores saturated),
making the whole machine unresponsive. In that frozen state, earlier logs show
the Coherent UI `Paint()` taking **2314–2337 ms** per call while the **GPU sits
near-idle** — i.e. the stall is CPU-side, not GPU throughput.

## ★ Conclusion so far

- **Shader-compile spam — a Proton issue, now FIXED and verified.** The client's
  runtime HLSL compile via `d3dcompiler_47` was hitting Wine's incomplete
  `libvkd3d-shader` (552 compile errors / 5 min). Installing Microsoft's real
  `d3dcompiler_47.dll` (`protontricks 3997970 d3dcompiler_47`) drops it to
  **0 errors** — confirmed by a follow-up capture (§4).
- **The hard freeze is NOT yet reproduced under capture.** Both profiled
  sessions ran healthily (worst Coherent `Paint()` CPU time 3.8–8.7 ms). The
  freeze (Coherent `Paint()` at **2337 ms**) only appears in earlier, un-profiled
  logs. So the shader fix is confirmed good, but whether it also cures the freeze
  is **still open** — it needs a capture taken while the freeze is happening
  (§3a, §6).
- **Standing CPU cost (both healthy runs):** ~44–50% of main-thread time is in
  the Coherent Gameface JS/V8 JIT, with `mainScreen.html` carrying **143 layers**
  (engine threshold 32). This is the most likely freeze mechanism to investigate
  if/when it's captured — but it is not proven yet.
- **A SEPARATE, reproducible GPU-bound stall (<10 fps) — captured.** A later
  session that couldn't exceed 10 fps was profiled (perf + a dedicated GPU
  diagnostic). It is the **opposite** of the CPU freeze: **GPU pinned at 100%
  util + 100% memory-controller** with the game process at **99% SM / 100% mem**
  (`nvidia-smi pmon`), at **full boost clocks (SM 2022 MHz, mem 7501 MHz), no
  throttling, 108/170 W** — while **graphics settings were at absolute minimum**
  (Shader Quality 0, Draw Distance 300, Shadows off, Textures 0, MSAA 0). An
  RTX 3060 doing 99% shader work at minimum settings for <10 fps is pathological.
  The game runs as GPU type **C+G** (compute *and* graphics) — it's executing
  heavy **compute** work. This is the most actionable open issue (§3b).

## 2. What I captured

I profiled a **5-minute live session** with `perf` (151k samples, dwarf
call-graphs), per-thread CPU sampling, gdb backtrace snapshots, and GPU
telemetry, alongside the client's own log. **This particular session did NOT hit
the hard freeze** — it loaded into zone 3093 and ran at ~75% GPU with a worst
Coherent paint of only 154 ms. So treat §3 as a *healthy-baseline* CPU profile,
and §4 as the **root cause of the constant shader-compile errors** (a Proton
shader-compiler limitation, now fixed) that reproduces in every session.

## 3. CPU attribution in the (healthy) profiled session

Hottest by thread / module (`perf`, retail build so user frames are
unsymbolized; see `raw/perf-by-module.txt`, `raw/perf-by-thread.txt`):

| What | Share of samples | Interpretation |
|------|------------------|----------------|
| `[JIT]` on the **main thread** | **~50%** | JIT-compiled code = **Coherent Gameface JS/V8** executing UI script (`coherentgtjs.dll` appears in stacks). The UI reports **143 layers** on `mainScreen.html` (Gameface's own threshold is 32) and recurring "JS execution / style+layout time high" warnings. |
| `dxvk-frame` thread | **~28%** | DXVK D3D11→Vulkan submit/present thread, one core saturated. |
| `ParLL N HIGH_F / ALTERN / BOTH` | remainder | engine parallel job-system workers. |

gdb snapshots also repeatedly caught **Audiokinetic Wwise** streaming
(`AK::StreamMgr`) on the main thread — likely secondary, but flagged.

**Takeaway:** even in a good session, the main thread spends ~half its time in
the Gameface UI JS layer. The 143-layer UI is expensive; under the conditions
that trigger the freeze this is a prime suspect for the 2.3 s paint times.

## 3a. Coherent UI paint times across the three sessions

The freeze signature is the Coherent **`View drawing time (Paint() call - CPU
time)`**. Comparing the worst value across captures:

| Session | Shader errors | Worst Coherent `Paint()` CPU time | State |
|---------|---------------|-----------------------------------|-------|
| Original logs (un-profiled) | 552 | **2337 ms** | **the freeze** |
| Capture 1 (pre-fix) | 552 | 8.7 ms | healthy |
| Capture 2 (post-fix) | **0** | 3.8 ms | healthy |

Neither profiled run hit the 2+ second paint — both were healthy sessions, so
this data does **not yet** explain the freeze, only rules the shader spam in/out
as a *constant* (it was present in capture 1, absent in capture 2; both ran
fine). The 143-layer `mainScreen.html` is a standing concern (engine threshold
32) and the prime suspect for the 2.3 s paints **when** the freeze occurs, but a
frozen-state capture is required to confirm. See §6.

## 3b. GPU-bound <10 fps stall ⚠️ **MOST ACTIONABLE**

A session that could not exceed ~10 fps was captured with a dedicated GPU
diagnostic (`nvidia-smi` clocks/throttle + `pmon` per-process + perf). Findings:

| Signal | Value | Rules out |
|--------|-------|-----------|
| GPU utilization | **100%** sustained | — |
| GPU memory-controller | **100%** sustained | — |
| Game process (`pmon`) | **SM 99%, MEM 100%, type C+G**, fb ~5.0 GB | — |
| SM clock | **2022 MHz** (full boost) | not throttling |
| Mem clock | **7501 MHz** (full GDDR6) | not throttling |
| Throttle reasons | `0x0` entire run | not thermal/power throttle |
| Power | 108 W / 170 W | not power-limited |
| VRAM | 10.7–11.0 GB / 12 GB | near full, but stable (not a runaway leak/capacity thrash) |
| **Graphics settings** | **Shader Quality 0, Draw Distance 300, Shadows OFF, Textures 0, MSAA 0, VSync off** | not "settings too high" |

**Interpretation:** the GPU's shader cores are genuinely **99% busy at full
clocks doing minimum-quality rendering**, yet deliver <10 fps. That is not a
normal rendering load — it is **pathologically expensive GPU work that ignores
the quality settings**. The process type **`C+G`** (compute + graphics) shows the
client is running substantial **compute shaders**; combined with 100%
memory-controller, the work is both ALU- and bandwidth-heavy. (Same session also
logged 201 `ImpostorResource` "completing with empty data" warnings and
`Physics | Failed to initialize GPU dispatcher, falling back to CPU dispatcher`.)

This is **distinct from both** the CPU freeze (§1/§3a, GPU idle) and the shader
spam (§4, fixed). It reproduces on demand and is the best lead for CSE to chase:
a compute/render pass that does full work regardless of the graphics preset.

**One measurement still needed** to name the exact mechanism: **DXVK draw-call /
dispatch counts** (via `dxvk.hud = drawcalls,submissions,pipelines` or a
`dxvk.conf` log). That distinguishes "millions of tiny draws" from "a few monster
compute dispatches." Capture pending.

## 4. Secondary (FIXED + VERIFIED): Proton's HLSL compiler rejected valid shaders

In the 5-minute window, **552 shader permutations failed to compile** (552
`ShaderLoader` + 552 `ShaderBuilder` errors). **These are NOT bugs in CSE's HLSL
— they are a Proton/Wine shader-compiler limitation.** Full list in
`raw/shader-errors-digest.txt`; affected shaders:

| Shader | Failing log lines | Error families |
|--------|-------------------|----------------|
| **`Model_Stealth_ps`** | **474** | `E5002` float2→float3, `E5008`/`E5000` array-size |
| `ShadowPrepass_vs` | 32 | `E5030` `sample` modifier, `E5008` |
| `Model_ps` | 22 | `E5002`, `E5008`/`E5000` |
| `ShadowCast_ps` / `PrePass_ps` / `ShadowPrepass_gs` | 8 each | `E5030` `sample` modifier |

**Diagnosis (confirmed by binary analysis):**

- The client compiles HLSL at **runtime** via `D3DCOMPILER_47.dll` (string
  `creating ShaderBuilder` + `D3DCOMPILER_47.dll` in `camelotunchained.exe`).
- The error codes `E5002 / E5008 / E5000 / E5030` are **not** Microsoft FXC codes
  (FXC uses `X####`). They are emitted by **`libvkd3d-shader-1.dll`** — Wine's
  open-source HLSL compiler that Proton's `d3dcompiler_47.dll` forwards to. The
  exact printf format strings live in that DLL:
  - `Can't implicitly convert from %s to %s.`  → E5002
  - `Unknown modifier %s.`                      → E5030
  - `Array size is not a positive integer constant.` → E5008
  - `Failed to evaluate constant expression.`   → E5000
- The prefix was loading Wine's **387 KB builtin** `d3dcompiler_47.dll` (vs
  Microsoft's ~4.3 MB real one). vkd3d-shader's HLSL front-end is **incomplete**
  and rejects valid HLSL that real FXC compiles fine — e.g.
  `sample float4 projPos : SV_POSITION;` (a legal SV_Position sample-frequency
  interpolation) triggers `E5030: Unknown modifier "sample"`.

**This is a Proton-side issue, not a CSE code bug.** The shaders are valid;
they would compile on Windows. (The corresponding source is shipped: the stealth
pixel shader is 87 lines of clean HLSL that `#include`s several `.hlsli`
headers — the high line numbers in the errors come from post-`#include`
expansion inside vkd3d-shader.)

### Fix (applied and VERIFIED — 552 → 0 errors)

Replace Wine's builtin d3dcompiler with the **real Microsoft `d3dcompiler_47.dll`**
in the game's Proton prefix:

```
protontricks 3997970 d3dcompiler_47
```

This installed MS `d3dcompiler_47.dll` (4.35 MB system32 / 3.66 MB syswow64) and
set the DLL override `*d3dcompiler_47=native`. With the real FXC-class compiler,
all four error families (`sample` modifier, float2→float3, constant array size)
are supported. **Confirmed:** a post-fix capture logged **0** shader errors
(down from 552), and the client log shrank from ~1 MB to ~81 KB.

**Why DXVK is not the fix here:** DXVK replaces the *runtime* D3D11→Vulkan layer
(`d3d11.dll`/`dxgi.dll`) and consumes already-compiled **DXBC bytecode** → SPIR-V;
it contains **no HLSL compiler** (no `D3DCompile` export). The failing step is
HLSL→DXBC, which is `d3dcompiler_47`'s job, not DXVK's. (The game already runs on
DXVK for rendering — confirmed in the DXVK init logs.)

**Relationship to the freeze:** failed permutations leave draw paths without a
valid shader; if the renderer re-attempts the failing compile each frame (the
errors recur continuously, not once at load), that matches the CPU-pegged /
GPU-idle freeze. Fixing the compiler should be the first thing to retest.

## 5. Other warnings observed (lower priority)

- **638 `Resources` warnings** — `completing TextureResource … with empty data`.
- **154 `BuildingController` warnings**.
- `A_OPUS audio codec not supported!` (Coherent), and one
  `NetClient | failed reading from stream` disconnect in earlier sessions.

## 6. Repro / next capture

To capture the **actual freeze** I can re-run the same harness during a
reproduction (attach mode finds the running client in seconds) and provide the
full `perf.data`. Tell me which build/zone reliably triggers it and I'll grab a
frozen-state profile + kernel stacks.

---

### Attached raw artifacts (`raw/`)
- `shader-errors-digest.txt` — deduplicated shader failures with file:line:col.
- `game-log_during-capture.txt` — the client's own log for the profiled session.
- `perf-by-module.txt`, `perf-by-thread.txt`, `perf-report.txt` — perf summaries.
- `thread-cpu.csv` — per-thread CPU over the run; `gpu.csv` — GPU util/VRAM/power.
- `environment.md` — full hardware/Proton/launch details; `capture.log` — run log.

_The full 1.3 GB `perf.data` is kept locally and available on request._
