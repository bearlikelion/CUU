# Camelot Unchained — "Unchained Engine" technology & `.spud` asset format

A reverse-engineering write-up of the Camelot Unchained client shipped in
`windows_x64/`, covering the engine's third-party technology stack and the
custom `.spud` / `potato.cudb` asset packaging format, with companion Python
tooling in [`../tools/CUU`](../tools/CUU).

The engine is City State Entertainment's (CSE) in-house **"Unchained Engine"**;
its internal codebase name is **"Hawking"** (it appears verbatim in
`potato.cudb`).

> Scope: clean-room analysis of locally-installed game files — binary format
> study and decompression of owned content. No DRM is bypassed and no servers
> are touched.

---

## 1. Technology stack

Identified from the bundled DLLs and from symbol/string analysis of
`camelotunchained.exe`.

| Area | Library / solution | Evidence |
|------|--------------------|----------|
| **UI** | **Coherent Gameface** (HTML/CSS/JS UI in-game) | `coherentuigt.dll`, `coherentgtcore.dll`, `coherentgtjs.dll`, ICU (`coherenticuin/uc.dll`, `icudtcoherent53.dll`), `wtf.dll` (WebKit Template Framework); demangled symbols `Coherent::UIGT::*`; UI documents `mainScreen.html`, `projected.html` |
| **Renderer** | **Renoir** (CSE's render abstraction layer) | `renoircore.windowsdesktop.dll`; symbols `renoir::*`, `renoir::CSECoherentBackend` (the bridge that draws Gameface through Renoir) |
| **VOIP** | **Vivox** | `vivoxsdk.dll`; symbols `VivoxSystem::*`, `VivoxClient::*`, `VivoxStro::*` |
| **Audio** | **Audiokinetic Wwise** | `.wem` streams (`assets/audio/`), `.bnk` soundbanks (`BKHD` magic), strings `AK_DuplicateUniqueID`, `audioLoadAllSoundbanks`, `SoundBankResource` |
| **Physics** | **NVIDIA PhysX 3** | `physx3checked_x64.dll`, `physx3commonchecked_x64.dll`, `physx3cookingchecked_x64.dll`; `physx::*` symbols (checked build) |
| **Navigation / AI** | **Recast / Detour** navmesh | `netmessages` for navmesh queries (`FindRandomPointOnNavmesh`, `NavmeshRaycast`); build constants `navmeshMinObstacleTriangleArea`, `navmeshSimplifyMaxVolumeLoss*` |
| **Ambient occlusion** | **NVIDIA HBAO+** (GameWorks SSAO) | `gfsdk_ssao.win64.dll` |
| **Serialization** | **Google Protocol Buffers** | `libprotobuf.dll`; embedded `google.protobuf.*` descriptors; all net/patcher messages |
| **Networking / TLS** | **libcurl** + **OpenSSL** | curl error strings (`curl.se/docs/...`); `libcrypto-3-x64.dll`, `libssl-3-x64.dll`, plus legacy `libeay32.dll`/`ssleay32.dll` |
| **Compression** | **Zstandard** (assets) + **zlib** | `.spud` chunks are zstd frames; `zlib1.dll` for other paths |
| **Platform** | **Steamworks** | `steam_api64.dll`; `cmdline.json` → `"steam":"1"` |
| **Profiling** | NVIDIA NVTX | `nvtoolsext64_1.dll` |
| **Patcher / CDN** | CSE "Hawking" patcher | `patchernetmessages.*`, `patcherpipemessages.*`, `ClientPackFileData`, `DownloadCompressionType`; `cmdline.json` → `shardAPIUrl`, `patchResourceChannel:"1200"` |

### Networking is protobuf-driven

The client embeds full protobuf file descriptors. Three message packages:

- **`netmessages`** (~63 message types) — gameplay protocol (movement, navmesh
  queries, entity state, …).
- **`patchernetmessages`** (~42) — client↔patch-server protocol
  (`ServerLoginRequest`, `ClientDownloadResponse`, `ClientPackFileData`,
  `ClientAssetList`, `DownloadCompressionType`, …).
- **`patcherpipemessages`** (~36) — launcher↔client IPC
  (`LaunchChannelRequest`, `AcquireFileRequest`, `ChannelStatusUpdate`, …).

These descriptors can be dumped to `.proto` with `protoc` for a deeper protocol
map (out of scope here).

---

## 2. The `.spud` / `potato.cudb` asset format

`assets/spuds/` is a **content-addressed pack store** — the local mirror of the
patcher's CDN content channel (channel `1200`).

```
assets/
  audio/            loose Wwise .wem streams (RIFF/WAVE, Vorbis)
  spuds/
    0.spud .. 23.spud   24 data files, 1 GiB each (23.spud is the partial tail)
    potato.cudb         the chunk index (protobuf)
```

### 2.1 `N.spud` data files

Each `N.spud` is a flat concatenation of **independent chunks**. A chunk is
either a single **Zstandard frame** (magic `28 B5 2F FD`) or a raw blob. Chunks
are *not* self-describing — their boundaries, sizes, and compression come from
`potato.cudb`. There are **37,709 chunks** in total.

### 2.2 `potato.cudb` — the chunk index

A protobuf message with a **4-byte little-endian length prefix** (`= filesize − 4`)
before the message body. (`file` misidentifies it as a PGP key; it is protobuf —
verify with `protoc --decode_raw`, skipping the 4-byte prefix.)

Top-level fields:

| Field | Type | Meaning |
|-------|------|---------|
| 1 | varint | channel id (`1200`) |
| 2 | bytes(16) | manifest / self hash |
| 3 | string | codebase name (`"Hawking"`) |
| 4 | string | source dir (`bin\1200\Client`) |
| 5 | string | source exe path |
| 6, 7 | varint | counters |
| **3** | message | **the chunk table** (largest field-3; the rest are the short strings above) |
| 5 | message | channel footer `{1:{1:1200, 2:1}}` |

The chunk table is a message whose **field 1 repeats once per chunk**. Each chunk
sub-message:

| Field | Type | Meaning | Default if absent |
|-------|------|---------|-------------------|
| 1 | varint | **spud file number** (which `N.spud`) | `0` |
| 2 | varint | **start offset** within that file | `0` (start of file) |
| 3 | varint | **end offset** within that file | `0` (empty chunk) |
| 4 | varint | **compression**: `2` = zstd | `0` = stored raw |
| 5 | varint | **decompressed size** | `0` |
| 6 | bytes(16) | **content hash** (MD5 of decompressed bytes) | — |

Offsets are **per-file** (they reset at the start of each `N.spud`). Compression
type `2` = zstd; absent ⇒ stored raw (≈ 6,930 of the chunks are raw).

### 2.3 Verified facts

- cudb `(start, end)` ranges line up exactly with the zstd frame boundaries
  found by scanning `0.spud`.
- Decompressed length always equals field 5 (`dsize`).
- **The 16-byte hash is MD5 of the decompressed bytes.** Proof: an empty chunk
  (`start == end`, no `dsize`) carries hash
  `d41d8cd98f00b204e9800998ecf8427e` = `MD5("")`. A random sample of chunks
  across all 24 files verifies 100% (size + MD5).
- Per-file chunk counts (sum 37,709): files 0–21 hold ~1,000–1,500 each;
  `22.spud` = 2,328; `23.spud` = 7,321 (lots of small tail assets).

### 2.4 What a chunk contains

Most chunks are a **single, directly-typed asset**. A random sample of 1,500
chunks broke down roughly as:

| First-bytes type | Share |
|------------------|-------|
| DDS texture | ~52% |
| PNG | ~18% |
| binary / pack (CSE formats) | ~29% |
| fonts / JSON / HTML / bnk / OGG / JPEG | the remainder |

So the cudb chunk **is essentially the asset granularity** — there is no
universal second-level directory. The minority "binary" chunks are either:

- **Packs**: a small leading `uint32` offset table whose entries land on
  recognisable magics (commonly several **DDS mip/quality tiers** of one
  texture). Example verified chunk: a 13.97 MB blob with header offsets
  `28, 5591216, 11182384` pointing at three DDS textures. These carve cleanly.
- **Leaf binaries**: CSE's proprietary **model / animation / material** formats.
  Common headers begin `01 00 00 00`, `01 38 00 00`, `00 38 00 00`, `01 08 00 00`,
  often followed by `00 00 80 3F` (float `1.0`, i.e. transform/identity data);
  leaf blobs are frequently ~80–90% plausible float32 data (geometry/anim). No
  public schema exists for these; the toolkit extracts them raw and writes a
  structural report rather than claiming a full conversion.

### 2.5 Recoverability summary

| Outcome | Assets |
|---------|--------|
| **Fully recovered** (bytes + usable format) | JSON config/data, HTML/CSS/JS UI, HLSL/shader source, DDS/PNG/JPEG textures, fonts, Wwise `.wem`/`.bnk` audio |
| **Recovered bytes, layout undocumented** | CSE model/animation/material binaries — extractable & analysable, no public schema |
| **Not recoverable from local files** | **original filenames/paths** — the store is content-addressed (MD5 only); names live in the server-side patch manifest |

---

## 3. The tooling

See [`../tools/CUU/README.md`](../tools/CUU/README.md). Pipeline:

```
potato.cudb ─cudb.py─▶ ChunkEntry[]
                          │
   N.spud ──spud.py──────▶ decompress + MD5 verify
                          │
                identify.py ─▶ format/extension
                          │
        ┌─────────────────┼──────────────────┐
   convert.py         models.py            extract.py
   DDS→PNG            carve packs          writes <md5>.<ext>
   wem/bnk→wav        analyse binaries     + manifest.csv
   JSON pretty
```

Validated end-to-end: chunk MD5s verify 100% on sampling; DDS→PNG produces
correct images (BC1/BC3/BC4/BC7); `.wem`→`.wav` decodes Wwise Vorbis via
vgmstream; binary packs carve into valid sub-DDS textures.
