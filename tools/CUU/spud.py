"""Reader for assets/spuds/N.spud chunk data.

Each chunk is a byte range [start, end) inside one N.spud file. If comp==2 the
range is an independent zstd frame; otherwise it is stored raw. The decompressed
bytes hash (MD5) to the entry's hash16 -- verified against the empty chunk whose
hash is MD5("") == d41d8cd98f00b204e9800998ecf8427e.
"""

from __future__ import annotations

import hashlib
import os

from cudb import ChunkEntry

try:
    import zstandard as _zstd

    _DCTX = _zstd.ZstdDecompressor()

    def _zstd_decompress(data: bytes, dsize: int) -> bytes:
        # Frames carry their content size, but pass max_output_size as a guard.
        return _DCTX.decompress(data, max_output_size=dsize or 0) if dsize else \
            _DCTX.decompress(data)
except ImportError:  # fall back to the system zstd CLI (present on this box)
    import subprocess

    def _zstd_decompress(data: bytes, dsize: int) -> bytes:
        p = subprocess.run(
            ["zstd", "-d", "-c"], input=data, capture_output=True, check=True
        )
        return p.stdout


class SpudStore:
    """Lazily opens N.spud files and reads/decompresses chunks on demand."""

    def __init__(self, spuds_dir: str):
        self.dir = spuds_dir
        self._handles: dict[int, object] = {}

    def _handle(self, file_no: int):
        h = self._handles.get(file_no)
        if h is None:
            path = os.path.join(self.dir, f"{file_no}.spud")
            h = open(path, "rb")
            self._handles[file_no] = h
        return h

    def read_raw(self, entry: ChunkEntry) -> bytes:
        """Read the on-disk (possibly compressed) bytes for a chunk."""
        if entry.csize == 0:
            return b""
        f = self._handle(entry.file_no)
        f.seek(entry.start)  # type: ignore[attr-defined]
        return f.read(entry.csize)  # type: ignore[attr-defined]

    def read(self, entry: ChunkEntry) -> bytes:
        """Read and decompress a chunk to its original bytes."""
        raw = self.read_raw(entry)
        if not raw:
            return b""
        if entry.is_zstd:
            return _zstd_decompress(raw, entry.dsize)
        return raw

    def verify(self, entry: ChunkEntry) -> tuple[bool, bool]:
        """Return (size_ok, hash_ok) for a chunk's decompressed bytes."""
        data = self.read(entry)
        size_ok = (entry.dsize == 0) or (len(data) == entry.dsize)
        hash_ok = (not entry.hash16) or (hashlib.md5(data).digest() == entry.hash16)
        return size_ok, hash_ok

    def close(self) -> None:
        for h in self._handles.values():
            h.close()  # type: ignore[attr-defined]
        self._handles.clear()

    def __enter__(self) -> "SpudStore":
        return self

    def __exit__(self, *exc) -> None:
        self.close()


if __name__ == "__main__":
    import sys
    import random
    from cudb import iter_chunks

    spuds = sys.argv[1] if len(sys.argv) > 1 else "assets/spuds"
    chunks = list(iter_chunks(os.path.join(spuds, "potato.cudb")))
    print(f"{len(chunks)} chunks; verifying a random sample of 30...")
    random.seed(1)
    sample = random.sample(chunks, 30)
    with SpudStore(spuds) as store:
        good = 0
        for c in sample:
            size_ok, hash_ok = store.verify(c)
            mark = "OK " if (size_ok and hash_ok) else "BAD"
            if size_ok and hash_ok:
                good += 1
            print(f"  [{mark}] file={c.file_no} {c.start}->{c.end} "
                  f"comp={c.comp} dsize={c.dsize} size_ok={size_ok} hash_ok={hash_ok}")
        print(f"{good}/{len(sample)} verified (size + MD5)")
