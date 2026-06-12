"""Extract Camelot Unchained .spud assets.

Usage:
    python -m spud.extract --assets <dir> --out <dir> [options]
    python extract.py --assets ../../assets/spuds --out ../../extracted

Each cudb chunk is decompressed and written as <hash>.<ext> under a per-type
subdirectory of --out, with a manifest.csv describing every chunk. Original
filenames are not recoverable from local files (the store is content-addressed),
so files are named by their MD5 content hash.
"""

from __future__ import annotations

import argparse
import csv
import os
import sys
from collections import Counter

from cudb import iter_chunks, ChunkEntry
from spud import SpudStore
from identify import identify
import models


def _out_path(out_dir: str, group: str, name: str, ext: str) -> str:
    d = os.path.join(out_dir, group)
    os.makedirs(d, exist_ok=True)
    return os.path.join(d, f"{name}.{ext}")


def _handle_binary(out_dir: str, name: str, data: bytes) -> None:
    """Carve sub-assets from binary packs; write analysis notes for leaves."""
    a = models.analyse(data)
    if a.is_pack:
        carve_dir = os.path.join(out_dir, "binary", "_carved", name)
        os.makedirs(carve_dir, exist_ok=True)
        for i, e in enumerate(a.entries):
            sub = data[e.offset:e.offset + e.size]
            with open(os.path.join(carve_dir, f"{i:03d}.{e.ext}"), "wb") as f:
                f.write(sub)
    analysis_dir = os.path.join(out_dir, "binary", "_analysis")
    os.makedirs(analysis_dir, exist_ok=True)
    with open(os.path.join(analysis_dir, f"{name}.txt"), "w") as f:
        f.write(a.report + "\n")


def run(args: argparse.Namespace) -> int:
    cudb = os.path.join(args.assets, "potato.cudb")
    if not os.path.exists(cudb):
        print(f"error: {cudb} not found", file=sys.stderr)
        return 2

    chunks = list(iter_chunks(cudb))
    if args.file is not None:
        chunks = [c for c in chunks if c.file_no == args.file]
    if args.limit:
        chunks = chunks[: args.limit]

    os.makedirs(args.out, exist_ok=True)
    manifest_path = os.path.join(args.out, "manifest.csv")
    counts: Counter[str] = Counter()
    bad = 0
    written = 0

    convert = None
    if args.convert:
        try:
            import convert as _convert  # local module

            convert = _convert
        except Exception as e:  # pragma: no cover
            print(f"warning: --convert requested but convert.py unavailable: {e}",
                  file=sys.stderr)

    store = SpudStore(args.assets)
    with open(manifest_path, "w", newline="") as mf:
        w = csv.writer(mf)
        w.writerow(["spud", "start", "end", "comp", "dsize",
                    "md5", "ext", "group", "note", "out_path"])
        for i, c in enumerate(chunks):
            data = store.read(c)
            if args.verify:
                import hashlib
                if c.hash16 and hashlib.md5(data).digest() != c.hash16:
                    bad += 1
            det = identify(data)
            counts[det.group] += 1
            name = (c.hash16 or b"").hex() or f"{c.file_no}_{c.start}"
            rel = ""
            if not args.dry_run:
                path = _out_path(args.out, det.group, name, det.ext)
                with open(path, "wb") as fout:
                    fout.write(data)
                rel = os.path.relpath(path, args.out)
                written += 1
                if convert is not None:
                    try:
                        convert.maybe_convert(path, det, data)
                    except Exception as e:
                        print(f"  convert failed for {rel}: {e}", file=sys.stderr)
                if args.analyze and det.group == "binary":
                    _handle_binary(args.out, name, data)
            w.writerow([c.file_no, c.start, c.end, c.comp, c.dsize,
                        name, det.ext, det.group, det.note, rel])
            if args.progress and (i + 1) % 1000 == 0:
                print(f"  ...{i + 1}/{len(chunks)} chunks", file=sys.stderr)
    store.close()

    print(f"processed {len(chunks)} chunks; wrote {written} files to {args.out}")
    print("by group:")
    for g, n in counts.most_common():
        print(f"  {g:10s} {n}")
    if args.verify:
        print(f"hash mismatches: {bad}")
    print(f"manifest: {manifest_path}")
    return 0


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Extract Camelot Unchained .spud assets")
    p.add_argument("--assets", default="assets/spuds",
                   help="directory containing N.spud + potato.cudb")
    p.add_argument("--out", default="extracted", help="output directory")
    p.add_argument("--file", type=int, default=None,
                   help="only process this spud file number")
    p.add_argument("--limit", type=int, default=0,
                   help="only process the first N chunks (after --file filter)")
    p.add_argument("--convert", action="store_true",
                   help="run format converters (DDS->PNG, wem->ogg, ...)")
    p.add_argument("--verify", action="store_true",
                   help="verify each chunk's MD5 while extracting")
    p.add_argument("--analyze", action="store_true",
                   help="carve sub-assets from binary packs + write analysis notes")
    p.add_argument("--dry-run", action="store_true",
                   help="identify and write manifest only; do not write asset files")
    p.add_argument("--progress", action="store_true", help="print progress")
    return run(p.parse_args(argv))


if __name__ == "__main__":
    raise SystemExit(main())
