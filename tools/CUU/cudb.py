"""Parser for Camelot Unchained's potato.cudb chunk index.

potato.cudb is a protobuf-encoded manifest that maps logical "chunks" to byte
ranges inside the assets/spuds/N.spud files. We don't have the .proto schema, so
this module implements just enough of the protobuf wire format to read it.

Verified field layout (see docs/unchained-engine-tech.md):

Top-level message:
    1: channel id (varint, e.g. 1200)
    2: manifest hash (16 bytes)
    3..5: source path metadata (strings) / per-file info
    3 (nested, repeated): the chunk table -- a message whose field 1 repeats,
        one sub-message per chunk.
    5 (nested): channel footer {1: {1: channel, 2: ...}}

Each chunk sub-message (the repeated field 1 inside the table):
    1: spud file number   (varint; ABSENT => 0)
    2: start offset       (varint; ABSENT => 0, i.e. start of file)
    3: end offset         (varint)
    4: compression        (varint; 2 = zstd, ABSENT => stored raw)
    5: decompressed size  (varint)
    6: content hash       (16 bytes)
"""

from __future__ import annotations

import struct
from dataclasses import dataclass
from typing import Iterator, NamedTuple

# protobuf wire types
WT_VARINT = 0
WT_I64 = 1
WT_LEN = 2
WT_I32 = 5


@dataclass(frozen=True)
class ChunkEntry:
    """One physical chunk: a zstd frame (or raw blob) inside a spud file."""

    file_no: int
    start: int
    end: int
    comp: int  # 2 = zstd, 0 = stored raw
    dsize: int  # decompressed size in bytes
    hash16: bytes  # 16-byte content hash

    @property
    def csize(self) -> int:
        """Compressed (on-disk) size."""
        return self.end - self.start

    @property
    def is_zstd(self) -> bool:
        return self.comp == 2


class _Reader:
    """Minimal forward-only protobuf field reader."""

    def __init__(self, buf: bytes, start: int = 0, end: int | None = None):
        self.buf = buf
        self.pos = start
        self.end = len(buf) if end is None else end

    def eof(self) -> bool:
        return self.pos >= self.end

    def _varint(self) -> int:
        result = 0
        shift = 0
        while True:
            b = self.buf[self.pos]
            self.pos += 1
            result |= (b & 0x7F) << shift
            if not (b & 0x80):
                return result
            shift += 7

    def field(self) -> tuple[int, int, object]:
        """Read one field. Returns (field_number, wire_type, value).

        value is an int for varint/i32/i64, or a (start, end) slice for length-
        delimited fields (so we can recurse without copying).
        """
        tag = self._varint()
        field_no = tag >> 3
        wire = tag & 0x07
        if wire == WT_VARINT:
            return field_no, wire, self._varint()
        if wire == WT_I64:
            v = struct.unpack_from("<Q", self.buf, self.pos)[0]
            self.pos += 8
            return field_no, wire, v
        if wire == WT_I32:
            v = struct.unpack_from("<I", self.buf, self.pos)[0]
            self.pos += 4
            return field_no, wire, v
        if wire == WT_LEN:
            length = self._varint()
            s = self.pos
            self.pos += length
            return field_no, wire, (s, e := s + length)
        raise ValueError(f"unsupported wire type {wire} at {self.pos}")


def _parse_chunk_submessage(buf: bytes, start: int, end: int) -> ChunkEntry:
    r = _Reader(buf, start, end)
    fields: dict[int, object] = {}
    while not r.eof():
        fno, wire, val = r.field()
        if wire == WT_LEN:
            s, e = val  # type: ignore[misc]
            fields[fno] = buf[s:e]
        else:
            fields[fno] = val
    return ChunkEntry(
        file_no=int(fields.get(1, 0)),
        start=int(fields.get(2, 0)),
        end=int(fields.get(3, 0)),
        comp=int(fields.get(4, 0)),
        dsize=int(fields.get(5, 0)),  # absent for empty chunks (start==end)
        hash16=fields.get(6, b""),  # type: ignore[arg-type]
    )


def parse_chunks(cudb_bytes: bytes) -> list[ChunkEntry]:
    """Parse potato.cudb into the ordered list of chunk entries.

    The chunk table is the top-level field 3 message; inside it, field 1 repeats
    once per chunk. (Top-level field 3 also appears as a plain string for the
    source path metadata -- we keep only the messages whose contents look like a
    chunk, i.e. that have field 3 (end offset) and field 5 (dsize).)
    """
    entries: list[ChunkEntry] = []
    # potato.cudb begins with a 4-byte little-endian length prefix
    # (== filesize - 4) before the protobuf message itself.
    body_start = 0
    if len(cudb_bytes) >= 4:
        prefix = struct.unpack_from("<I", cudb_bytes, 0)[0]
        if prefix == len(cudb_bytes) - 4:
            body_start = 4
    top = _Reader(cudb_bytes, body_start)
    # The chunk table is the single largest top-level field-3 length-delimited
    # message; other field-3 occurrences are short metadata strings ("Hawking").
    best: tuple[int, int] | None = None
    while not top.eof():
        fno, wire, val = top.field()
        if fno == 3 and wire == WT_LEN:
            s, e = val  # type: ignore[misc]
            if best is None or (e - s) > (best[1] - best[0]):
                best = (s, e)
    if best is None:
        return entries
    inner = _Reader(cudb_bytes, best[0], best[1])
    while not inner.eof():
        ifno, iwire, ival = inner.field()
        if ifno == 1 and iwire == WT_LEN:
            cs, ce = ival  # type: ignore[misc]
            entries.append(_parse_chunk_submessage(cudb_bytes, cs, ce))
    return entries


def iter_chunks(cudb_path: str) -> Iterator[ChunkEntry]:
    with open(cudb_path, "rb") as f:
        yield from parse_chunks(f.read())


if __name__ == "__main__":
    import sys
    from collections import Counter

    path = sys.argv[1] if len(sys.argv) > 1 else "assets/spuds/potato.cudb"
    chunks = list(iter_chunks(path))
    print(f"parsed {len(chunks)} chunks")
    by_file = Counter(c.file_no for c in chunks)
    for fno in sorted(by_file):
        print(f"  {fno}.spud: {by_file[fno]} chunks")
    comp = Counter(c.comp for c in chunks)
    print("compression types:", dict(comp))
    print("first 3:")
    for c in chunks[:3]:
        print(f"  file={c.file_no} {c.start}->{c.end} comp={c.comp} "
              f"dsize={c.dsize} hash={c.hash16.hex()}")
