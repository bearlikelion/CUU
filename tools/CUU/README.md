# Camelot Unchained `.spud` asset extractor

Python toolkit to unpack Camelot Unchained's `assets/spuds/*.spud` asset store.
It parses the `potato.cudb` index, decompresses every chunk, identifies the
format, and (optionally) converts textures and audio to standard formats.

For the full format spec and engine tech breakdown, see
[`../../docs/unchained-engine-tech.md`](../../docs/unchained-engine-tech.md).

## What it recovers

| Type | Result |
|------|--------|
| Textures | `.dds` (BCn) → `.png` via `--convert` |
| Audio | Wwise `.wem` / `.bnk` → `.wav` via `--convert` |
| UI / data | `.json`, `.html`, `.css`, `.js`, `.xml` extracted as-is |
| Shaders | HLSL / source text (CSE ships them with an MPL header) |
| Fonts | `.ttf` / `.otf` / `.woff` |
| Binary packs | Carved into sub-assets (e.g. DDS mip tiers) via `--analyze` |
| CSE binaries | Model/anim/material blobs: extracted raw + a structural report |

> **Filenames are not recoverable.** The store is content-addressed (MD5); no
> original paths exist in the local files. Outputs are named by MD5 hash.

## Install

```bash
pip install -r ../requirements.txt        # zstandard, Pillow, texture2ddecoder
# For audio conversion also install vgmstream (e.g. `pacman -S vgmstream`).
```

Core extraction needs no Python deps if the system `zstd` CLI is installed.

## Usage

```bash
cd tools/CUU

# Identify-only pass over one spud file (no files written):
python extract.py --assets ../../assets/spuds --out ../../extracted \
    --file 0 --dry-run

# Extract everything, convert media, carve packs, verify hashes:
python extract.py --assets ../../assets/spuds --out ../../extracted \
    --convert --analyze --verify --progress
```

Key flags: `--file N` (one spud), `--limit K` (first K chunks),
`--convert` (DDS→PNG, audio→wav, pretty JSON), `--analyze` (carve packs + notes),
`--verify` (check MD5 per chunk), `--dry-run` (manifest only).

Output: `<out>/<group>/<md5>.<ext>` plus `<out>/manifest.csv` describing every
chunk (spud file, byte range, compression, size, md5, detected type).

## Module map

- `cudb.py` — minimal protobuf reader for `potato.cudb` → `ChunkEntry` list
- `spud.py` — `SpudStore`: seek/read/zstd-decompress chunks, MD5 verify
- `identify.py` — magic-number format detection
- `convert.py` — DDS→PNG, wem/bnk→wav, JSON pretty (all best-effort)
- `models.py` — pack carving + proprietary-binary structural analysis
- `extract.py` — CLI driver

Each module is runnable directly (`python <module>.py`) as a self-test.
