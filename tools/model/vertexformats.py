"""Camelot Unchained vertex-format table, recovered from camelotunchained.exe.

The engine declares its vertex layouts as C++ template types
`VertexFormatTemplates::Format<A0, A1, ... A15>` whose RTTI names survive in the
executable. Each type parameter is a vertex attribute; "Ignore" and the mangled
back-reference slots (U32/U42/U52/U12) are unused channels.

This module parses those RTTI strings into attribute lists with byte sizes and a
computed stride, giving a `format-signature -> layout` table that the mesh
parser (cumesh.py) uses to decode interleaved vertex buffers.
"""

from __future__ import annotations

import re
import subprocess
from dataclasses import dataclass, field

# Attribute token -> (component dtype, component count, total byte size, role).
# Sizes are the on-wire sizes used in the interleaved vertex buffer.
ATTR = {
    "Float2":        ("f32", 2, 8,  "uv"),
    "Float3":        ("f32", 3, 12, "position"),
    "Float4":        ("f32", 4, 16, "generic4"),
    "Half2":         ("f16", 2, 4,  "uv"),
    "Half4":         ("f16", 4, 8,  "generic4"),
    "ShortN4":       ("snorm16", 4, 8, "tangent"),
    "SNormByte3":    ("snorm8", 3, 3, "normal"),
    "SNormByte4":    ("snorm8", 4, 4, "normal"),
    "UNormByte4":    ("unorm8", 4, 4, "color"),
    "BoneIndex1":    ("u8",  1, 1, "boneindex"),
    "BoneIndex2":    ("u8",  2, 2, "boneindex"),
    "BoneIndex4":    ("u8",  4, 4, "boneindex"),
    "BoneWeight2":   ("unorm8", 2, 2, "boneweight"),
    "BoneWeight4":   ("unorm8", 4, 4, "boneweight"),
    "TexIndex4":     ("u8",  4, 4, "texindex"),
    "TexIndexShort1":("u16", 1, 2, "texindex"),
    "TexWeight4":    ("unorm8", 4, 4, "texweight"),
    "ModelDataOffset":("u32", 1, 4, "modeldataoffset"),
}

# Tokens that occupy NO bytes (unused template slots / padding markers).
EMPTY_TOKENS = {"Ignore"}
# MSVC back-reference mangled slots (U12/U32/U42/U52...) are also empty slots.
_EMPTY_RE = re.compile(r"^U?\d+$")


@dataclass
class Attribute:
    name: str
    dtype: str
    count: int
    size: int
    role: str
    offset: int  # byte offset within the vertex


@dataclass
class VertexFormat:
    attributes: list[Attribute] = field(default_factory=list)
    stride: int = 0
    raw_tokens: list[str] = field(default_factory=list)

    @property
    def signature(self) -> str:
        return "+".join(f"{a.name}" for a in self.attributes)

    @property
    def has_skin(self) -> bool:
        roles = {a.role for a in self.attributes}
        return "boneindex" in roles and "boneweight" in roles


def _tokens_from_rtti(rtti: str) -> list[str]:
    """Extract the ordered attribute tokens from one Format<...> RTTI string."""
    # tokens look like @UFloat3@ , @UIgnore@ , @U52@ ...
    toks = re.findall(r"@U([A-Za-z0-9]+)@", rtti)
    return toks


def parse_format(rtti: str) -> VertexFormat:
    vf = VertexFormat()
    off = 0
    for tok in _tokens_from_rtti(rtti):
        vf.raw_tokens.append(tok)
        if tok in EMPTY_TOKENS or _EMPTY_RE.match(tok):
            continue
        spec = ATTR.get(tok)
        if spec is None:
            # unknown named attribute; record zero-size so we notice it
            continue
        dtype, count, size, role = spec
        vf.attributes.append(Attribute(tok, dtype, count, size, role, off))
        off += size
    vf.stride = off
    return vf


def load_formats_from_exe(exe_path: str) -> list[VertexFormat]:
    """Parse all VertexFormatTemplates::Format<...> declarations from the exe."""
    out = subprocess.run(
        ["strings", "-n", "5", exe_path], capture_output=True, text=True
    ).stdout
    formats: list[VertexFormat] = []
    seen: set[str] = set()
    for line in out.splitlines():
        if "Format@UFloat3@VertexFormatTemplates" not in line:
            continue
        if line in seen:
            continue
        seen.add(line)
        formats.append(parse_format(line))
    return formats


def build_table(exe_path: str) -> dict[int, list[VertexFormat]]:
    """Group recovered formats by stride for quick lookup during mesh decode."""
    table: dict[int, list[VertexFormat]] = {}
    for vf in load_formats_from_exe(exe_path):
        table.setdefault(vf.stride, []).append(vf)
    return table


if __name__ == "__main__":
    import sys
    from collections import Counter

    exe = sys.argv[1] if len(sys.argv) > 1 else "windows_x64/camelotunchained.exe"
    formats = load_formats_from_exe(exe)
    print(f"parsed {len(formats)} vertex formats")
    strides = Counter(vf.stride for vf in formats)
    print("strides (bytes -> count):")
    for s in sorted(strides):
        print(f"  {s:3d} -> {strides[s]}")
    skinned = sum(1 for vf in formats if vf.has_skin)
    print(f"skinned formats: {skinned}")
    print("\nexamples:")
    for vf in formats[:6]:
        print(f"  stride={vf.stride:3d}  {vf.signature}")
