"""Analysis + carving for CSE's proprietary binary chunks.

The chunks identify.py tags as group "binary" fall into two cases:

  1. Packs: a small leading uint32 offset table whose entries point at
     recognisable sub-assets (commonly several DDS mip/quality tiers of one
     texture). We can carve those sub-assets out losslessly.

  2. Leaf binary assets: CSE's own model / animation / material formats. We
     can't fully decode these without the engine's schema, so we emit a short
     structural report (header ints, float runs, embedded magics, record-stride
     guesses) to help future reverse-engineering.

No claim is made to fully convert CSE meshes/anims -- this is carving + notes.
"""

from __future__ import annotations

import struct
from dataclasses import dataclass, field

# Sub-asset magics worth carving out of a pack.
_CARVE_MAGICS = {
    b"DDS ": "dds",
    b"\x89PNG": "png",
    b"BKHD": "bnk",
    b"RIFF": "wem",
    b"OggS": "ogg",
}


@dataclass
class PackEntry:
    offset: int
    size: int
    ext: str


@dataclass
class Analysis:
    is_pack: bool = False
    entries: list[PackEntry] = field(default_factory=list)
    report: str = ""


def _magic_at(data: bytes, off: int) -> str | None:
    if 0 <= off <= len(data) - 4:
        if data[off:off + 4] in _CARVE_MAGICS:
            return _CARVE_MAGICS[data[off:off + 4]]
    return None


def try_carve(data: bytes) -> list[PackEntry]:
    """Detect a leading uint32 offset table that points at known sub-assets.

    Returns carved sub-asset entries, or [] if this doesn't look like a pack.
    """
    if len(data) < 16:
        return []
    # Read a generous run of leading uint32s as candidate offsets; keep those
    # that land exactly on a recognisable magic and are strictly increasing.
    max_words = min(64, len(data) // 4)
    words = struct.unpack_from(f"<{max_words}I", data, 0)
    hits: list[int] = []
    for w in words:
        if _magic_at(data, w):
            hits.append(w)
    # require at least one in-bounds magic-aligned offset; dedupe + sort
    offs = sorted(set(o for o in hits if 0 < o < len(data)))
    if not offs:
        # also handle the common case where the very first sub-asset starts at a
        # small fixed offset (e.g. 28) -- already covered if it's in the table.
        return []
    entries: list[PackEntry] = []
    for i, o in enumerate(offs):
        end = offs[i + 1] if i + 1 < len(offs) else len(data)
        ext = _magic_at(data, o) or "bin"
        entries.append(PackEntry(o, end - o, ext))
    return entries


def _float_runs(data: bytes, min_run: int = 8) -> int:
    """Count plausible float32 values (finite, |x|<1e6) to gauge geometry data."""
    n = len(data) // 4
    if n == 0:
        return 0
    vals = struct.unpack_from(f"<{n}f", data, 0)
    good = 0
    for v in vals:
        if v == v and abs(v) < 1e6 and (v == 0.0 or abs(v) > 1e-6):
            good += 1
    return good


def analyse(data: bytes) -> Analysis:
    entries = try_carve(data)
    if entries:
        return Analysis(is_pack=True, entries=entries,
                        report=f"pack with {len(entries)} sub-asset(s): "
                               + ", ".join(f"{e.ext}@{e.offset}+{e.size}"
                                           for e in entries[:8]))
    # leaf binary: structural notes
    head = struct.unpack_from(f"<{min(8, len(data)//4)}I", data, 0)
    floats = _float_runs(data)
    lines = [
        f"size={len(data)}",
        f"head_u32={head}",
        f"head_hex={data[:16].hex()}",
        f"plausible_float32_count={floats} ({100*floats*4//max(1,len(data))}% of bytes)",
    ]
    # embedded magics anywhere (might be an undeclared pack)
    for mg, ext in _CARVE_MAGICS.items():
        c = data.count(mg)
        if c:
            lines.append(f"contains {c}x {ext} magic ({mg!r})")
    return Analysis(is_pack=False, report="\n".join(lines))


if __name__ == "__main__":
    import sys
    from cudb import iter_chunks
    from spud import SpudStore
    from identify import identify

    assets = sys.argv[1] if len(sys.argv) > 1 else "assets/spuds"
    chunks = list(iter_chunks(f"{assets}/potato.cudb"))
    store = SpudStore(assets)
    packs = leaves = 0
    import random
    random.seed(5)
    for c in random.sample(chunks, 400):
        d = store.read(c)
        if identify(d).group != "binary":
            continue
        a = analyse(d)
        if a.is_pack:
            packs += 1
        else:
            leaves += 1
    store.close()
    print(f"sampled binary chunks: packs={packs} leaves={leaves}")
