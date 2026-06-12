"""Camelot Unchained .spud asset extraction toolkit.

Modules:
    cudb      parse potato.cudb (the protobuf chunk index)
    spud      read + zstd-decompress chunks from N.spud, verify MD5
    identify  detect asset format from decompressed bytes
    convert   optional converters (DDS->PNG, wem/bnk->wav, JSON pretty)
    models    carve binary packs + analyse CSE proprietary binaries
    extract   CLI driver

See README.md and docs/unchained-engine-tech.md.
"""

from cudb import ChunkEntry, iter_chunks, parse_chunks
from spud import SpudStore
from identify import identify, Detected

__all__ = [
    "ChunkEntry",
    "iter_chunks",
    "parse_chunks",
    "SpudStore",
    "identify",
    "Detected",
]
