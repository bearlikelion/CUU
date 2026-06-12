# Camelot Unchained — 3D model format (reverse-engineering notes)

Status: **in progress.** The vertex-format *vocabulary* is fully recovered from
the executable; the on-disk mesh *container* is partially mapped. This documents
what is solid and what remains, honestly.

## Solid: the vertex-format vocabulary (from the exe)

`camelotunchained.exe` declares its vertex layouts as C++ templates
`VertexFormatTemplates::Format<A0..A15>` whose RTTI names survive in the binary.
`tools/model/vertexformats.py` parses all **240** of them into attribute lists +
strides (61 distinct signatures; see `docs/cu-vertex-formats.md`). Attribute
types and on-wire sizes:

| Token | dtype | bytes | role |
|-------|-------|-------|------|
| Float3 | 3×f32 | 12 | position |
| Float2 | 2×f32 | 8 | uv |
| Float4 | 4×f32 | 16 | generic |
| Half4 | 4×f16 | 8 | generic |
| ShortN4 | 4×snorm16 | 8 | tangent |
| SNormByte3 | 3×snorm8 | 3 | normal |
| UNormByte4 | 4×unorm8 | 4 | color |
| BoneIndex1/2/4 | n×u8 | 1/2/4 | skin indices |
| BoneWeight2/4 | n×unorm8 | 2/4 | skin weights |
| TexIndex4 / TexIndexShort1 | u8×4 / u16 | 4/2 | texture-array index |
| TexWeight4 | 4×unorm8 | 4 | texture-array blend |
| ModelDataOffset | u32 | 4 | per-vertex model-data ptr |
| Ignore / U-slots | — | 0 | unused channel |

100 of the 240 formats are **skinned** (have BoneIndex+BoneWeight) → character
meshes. Engine model classes (also from RTTI): `Model`, `AnimModel`,
`CharAnimModel` (skinned chars), `CelestialModel`; built by
`ModelFactory::CreateModelInternal<T, MeshResource>` from `ModelData` +
`MeshResource`. Texture-array attributes (`TexIndex/TexWeight`,
`TEXARRAY_PERMODEL`/`TEXARRAY_PERVERTEX_NOBLEND`) confirm CSE uses texture
arrays, matching the carved multi-DDS packs.

## Partially mapped: the on-disk binary families

Binary chunks (`extracted/binary/*.bin`) group by their first 2 bytes (LE). A
geometry-content score (fraction of plausible float32 in range; `tools/` probe)
ranks how mesh-like each family is:

| Header | ~count | geom-score | likely role |
|--------|--------|-----------|-------------|
| `0x0100` | ~1,456 | **0.80** | vertex/transform-heavy (meshes + node/skeleton transforms; also the multi-DDS texture packs when `DDS ` appears at +0x20) |
| `0x0138` | ~1,306 | 0.53 | structured container w/ stride-8 pointer table (`0xff0100NN`) at +0x44 |
| `0x0038` | ~905 | 0.53 | same container family as 0x0138, flag bit differs |
| `0x0300` | ~298 | 0.21 | string/index tables (one 1.2 MB file ≈ 2,000 ASCII names) |
| `0x0001` | ~375 | 0.17 | skeleton / animation (matrix & quaternion floats), low raw-float density |

### Observed `0x0038`/`0x0138` header (e.g. `abe99824…bin`, 4,082 B)
```
0x00  u16 magic 0x3800 + u16 flags
0x10  16-byte content hash/GUID (references another chunk)
0x1c  f32 0.5, 0x20 f32 0.9   (LOD/bound params)
0x3c  u32 = 560 (0x230)        first data-section offset (in-bounds)
0x40  u32 = 584                second offset
0x44  table of 0xff0100NN, NN = 0,8,16,24…  (stride-8 pointer/index table, ~41 entries)
0x230 nested records: counts 0x14a,0x14a,0x144 then a second stride-4 offset table;
      tail holds small float records (0.667, 1.0, 3.0 …)
```
This is a **multi-section container** (sub-tables + small float records), not a
flat vertex buffer — consistent with `ModelData` (per-model metadata, material
bindings, LOD descriptors) rather than the raw `MeshResource` vertex/index
buffers, which appear to live in a referenced chunk (the 16-byte GUID at 0x10).

## New findings from deeper reversing (this round)

- **Single-stream Float3 buffers exist** in the `0x0100` family. Several files
  are *exactly* `header + N×12` bytes of clean position data with no indices,
  e.g. `87e1f1eb….bin` = 3,283 verts forming a perfect **[-1,1]³** distribution,
  `49bebcd1….bin` = 704 verts. The math is exact (vertex region ends precisely at
  EOF; header carries the byte count, e.g. `0x01c=39412`=payload size). These are
  **collision / bounds / point primitives, not renderable skinned meshes** — no
  index buffer, no interleaved normals/UVs/bone data.
- **The 16-byte GUID at +0x10 of `0x0038`/`0x0138` is NOT a chunk content-hash**
  (0/1500 matched any extracted md5). So `ModelData` references its mesh by a
  **ResourceID/GUID resolved through the engine's resource system** (likely via
  the `0x0300` string/index tables), not by content hash. The "follow the GUID to
  a chunk" path is therefore a dead end without resolving that ID table.
- **No real FBX/intermediate files** (the `fBx`/`Kaydara` byte hits are
  coincidental).

## Where the renderable meshes actually are (open)

The interleaved buffers that use one of the 240 vertex formats (position+normal+
UV+bone data) + an index buffer have **not** surfaced in the families inspected.
They are reached through CSE's ResourceID system, so the next real step is one of:
1. **Resolve the ResourceID→chunk table** — find, in the exe or the `0x0300`
   tables, how a `ModelData` GUID maps to the vertex/index chunk. (Static, deep.)
2. **Runtime capture (RenderDoc)** on the now-booting client — dump a live vertex
   buffer + its bound layout, then byte-match it back to an on-disk chunk to
   anchor the format. (Usually much faster; recommended next.)

## What remains (the hard 20%)

1. **Locate the raw vertex/index buffers.** They're likely a separate chunk
   referenced by the 16-byte GUID, or a sub-section inside `0x0100`. Need to find
   vertexCount, indexCount, the **format selector** (index into the 240-table),
   vertex-buffer offset, index width (16/32-bit).
2. **Confirm the format selector encoding** so a given mesh maps to one of the
   240 layouts (→ correct stride & attribute decode).
3. **Skeleton/animation** (`0x0001`) — Phase 2; bind poses + keyframe timing
   still unmapped.

## Tooling produced
- `tools/model/vertexformats.py` — parses the 240 exe vertex formats (done, verified).
- Probes used for family scoring / header dumps (ad hoc).
- A Blender importer is **blocked on item 1 above**: the vertex decoder is ready,
  but we must first reliably find the vertex buffer + its format id on disk.
