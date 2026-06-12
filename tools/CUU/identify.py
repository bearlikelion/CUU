"""Format detection for decompressed spud chunks.

Most chunks are a single, directly-identifiable asset (DDS, PNG, JPEG, fonts,
HLSL/shader text, JSON, HTML/CSS/JS, Wwise bnk). A minority are CSE's
proprietary binary formats (models / animations / materials), recognised here
only by family so they can be carved out for analysis.

Original filenames are NOT stored anywhere in the local files, so outputs are
named by content hash + a detected extension.
"""

from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class Detected:
    ext: str  # file extension WITHOUT the dot
    group: str  # output subdirectory / coarse category
    note: str = ""  # human-readable detail


# CSE ships source/shader text under the Mozilla Public License; its header is a
# reliable signal that a "binary" chunk is actually a text shader/source file.
_MPL_HINT = b"This Source Code Form"


def _looks_text(data: bytes) -> bool:
    head = data[:512]
    if not head:
        return False
    printable = sum(1 for b in head if b == 9 or b == 10 or b == 13 or 32 <= b < 127)
    return printable / len(head) > 0.95


def identify(data: bytes) -> Detected:
    if len(data) == 0:
        return Detected("empty", "misc", "zero-length chunk")
    b4 = data[:4]
    b8 = data[:8]

    # --- container/media formats by magic ------------------------------------
    if b4 == b"DDS ":
        return Detected("dds", "textures", "Direct Draw Surface")
    if b8 == b"\x89PNG\r\n\x1a\n":
        return Detected("png", "textures", "PNG")
    if b4 == b"\xff\xd8\xff\xe0" or b4 == b"\xff\xd8\xff\xe1" or b4 == b"\xff\xd8\xff\xdb":
        return Detected("jpg", "textures", "JPEG")
    if b4 == b"BKHD":
        return Detected("bnk", "audio", "Wwise SoundBank")
    if b4 == b"RIFF":
        if data[8:12] == b"WAVE":
            return Detected("wem", "audio", "RIFF/WAVE (Wwise wem)")
        return Detected("riff", "audio", "RIFF")
    if b4 == b"OggS":
        return Detected("ogg", "audio", "Ogg")

    # --- fonts ----------------------------------------------------------------
    if b4 == b"OTTO":
        return Detected("otf", "fonts", "OpenType (CFF)")
    if b4 == b"wOFF":
        return Detected("woff", "fonts", "WOFF")
    if b4 == b"wOF2":
        return Detected("woff2", "fonts", "WOFF2")
    if b4 == b"true" or b4 == b"ttcf" or b4 == b"\x00\x01\x00\x00":
        # 00010000 is the TrueType sfnt version; GPOS/GSUB tables confirm a font.
        if b"GPOS" in data[:64] or b"GSUB" in data[:64] or b"glyf" in data[:128] \
                or b"cmap" in data[:128]:
            return Detected("ttf", "fonts", "TrueType")
        # otherwise it's just a u32==1 header (a CSE binary asset); fall through

    # --- gzip (re-sniffable) --------------------------------------------------
    if b4[:2] == b"\x1f\x8b":
        return Detected("gz", "misc", "gzip stream")

    # --- text formats ---------------------------------------------------------
    if _looks_text(data):
        stripped = data.lstrip()[:1]
        head = data[:256]
        if _MPL_HINT in data[:256] or head.startswith(b"#define") \
                or head.startswith(b"#include") or head.startswith(b"#ifndef") \
                or head.startswith(b"/*") or head.startswith(b"//"):
            return Detected("hlsl", "shaders", "shader/source (MPL header)")
        if stripped in (b"{", b"["):
            return Detected("json", "data", "JSON")
        low = head.lstrip().lower()
        if low.startswith(b"<!doctype html") or low.startswith(b"<html"):
            return Detected("html", "ui", "HTML")
        if low.startswith(b"<?xml") or stripped == b"<":
            return Detected("xml", "ui", "XML")
        if head.lstrip().startswith(b"(function") or b"function" in head:
            return Detected("js", "ui", "JavaScript")
        return Detected("txt", "data", "text")

    # --- CSE proprietary binary asset families --------------------------------
    # These carry a small u32 header then engine data (often float 1.0 = 00 00
    # 80 3f markers for transforms). We can't fully decode them, but we tag the
    # family so they can be analysed. See models.py.
    return Detected("bin", "binary", "CSE binary (model/anim/material?)")
