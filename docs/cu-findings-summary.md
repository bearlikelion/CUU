# Camelot Unchained — extracted-asset analysis: findings summary

Covers the four investigations on the fully-extracted game (`extracted/`, 71 GB).
All work is read-only analysis of locally-owned files; no servers were contacted.

## 1. JavaScript deobfuscation ✅

The UI is React + webpack, **minified but not obfuscated** (identifiers intact).
`sourceMappingURL` points to external `.map` files that were not shipped, so we
unbundle instead of using sourcemaps.

- Tool: `tools/jsdeob/deob.mjs` (Babel splitter + prettier; handles both webpack
  object-map and sparse-array module forms).
- Result: **~4,600 readable modules** in `analysis/js/` (HUD bundles alone =
  772 + 600 React modules). Index: `analysis/js/INDEX.md`.

## 2. Server API / protocols ✅

Tool: `tools/api/extract_graphql.mjs`; doc: `docs/cu-api.md`.

- **GraphQL** (queries/mutations over HTTPS; subscriptions over WebSocket) +
  **SignalR** realtime hub, both at `api.camelotunchained.com`.
- Shard hosts: `hatcheryapi/hatchery/hatcheryd/fledgling.camelotunchained.com`.
- **5 precompiled GraphQL queries** recovered to SDL (`analysis/api/operations/`):
  CharacterInfo, InventoryBase, ItemAdded, PaperDollContainer, TradeWindow
  (+24 fragments; schema types like `CUCharacter`). No precompiled
  mutations/subscriptions ship in the bundles.
- Auth: `Authorization: Bearer ${game.accessToken}` — token injected at runtime
  by the native client (`cuAPI`/`game` bridge), not embedded.

## 3. Secrets audit ✅

Tool: `tools/api/secrets_scan.py`; report: `docs/cu-secrets-audit.md`.

- **0 privileged secrets** (no AWS/Stripe/Google/Slack keys, JWTs, or private
  keys).
- 3 distinct **Sentry ingest DSNs** are embedded — these are public,
  ingest-only client keys designed to ship; not a leak.

## 4. 3D models / Blender importer 🟡 (partial)

Docs: `docs/cu-model-format.md`, `docs/cu-vertex-formats.md`;
tool: `tools/model/vertexformats.py`.

- **Done:** the vertex-format *decoder*. The exe RTTI enumerates **240
  `VertexFormatTemplates::Format<…>`** layouts (61 distinct signatures, 100
  skinned); parsed to attribute lists + strides. Engine model classes: `Model`,
  `AnimModel`, `CharAnimModel`, `CelestialModel`.
- **Found but not it:** `0x0100` single-stream Float3 buffers are
  collision/bounds primitives (exact `header + N×12` files; one is a perfect
  [-1,1]³ point set), not renderable meshes.
- **Blocker:** the renderable interleaved vertex/index buffers are referenced by
  CSE's **ResourceID system**, not by content hash (the 16-byte GUID in
  `ModelData` matched 0/1500 chunk md5s). They haven't surfaced via static
  analysis.
- **Recommended next step:** **RenderDoc** capture on the now-booting client —
  dump a live vertex buffer + its bound layout, byte-match it to an on-disk
  chunk, then anchor the header format from a known-good example. (Blender
  headless rendering is already verified working for when the importer lands.)

## Tooling map
```
tools/jsdeob/   deob.mjs        unbundle+prettify UI JS        (Node)
tools/api/      extract_graphql.mjs  GraphQL ops -> SDL        (Node)
                secrets_scan.py      secrets audit             (Python)
tools/model/    vertexformats.py     240 exe vertex formats    (Python)
tools/CUU/      extract.py           .spud extraction toolkit
```
