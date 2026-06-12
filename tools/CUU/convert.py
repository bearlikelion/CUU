"""Optional converters for extracted spud assets.

Converters are best-effort and degrade gracefully: if a tool/library is missing
or a format is unsupported, the original extracted file is left untouched and a
warning is printed. Driven by extract.py --convert.

Supported:
  textures  DDS  -> PNG   (texture2ddecoder + Pillow; BC1-BC7, RGBA)
  audio     wem  -> wav   (vgmstream-cli)
            bnk  -> dumps embedded wem streams, each -> wav (vgmstream-cli)
  data      json -> pretty-printed in place (validate + reformat)
"""

from __future__ import annotations

import json
import os
import shutil
import struct
import subprocess
import sys

from identify import Detected

_VGMSTREAM = shutil.which("vgmstream-cli")

try:
    import texture2ddecoder  # type: ignore
    from PIL import Image  # type: ignore

    _HAVE_TEX = True
except Exception:  # pragma: no cover
    _HAVE_TEX = False


# ---------------------------------------------------------------------------
# DDS -> PNG
# ---------------------------------------------------------------------------

# Minimal FourCC -> texture2ddecoder function-name mapping. (BC2/DXT3 has no
# decoder in this library; it's rare, so we skip it gracefully.)
_FOURCC = {
    b"DXT1": "decode_bc1",
    b"DXT5": "decode_bc3",
    b"BC4U": "decode_bc4",
    b"ATI1": "decode_bc4",
    b"BC5U": "decode_bc5",
    b"ATI2": "decode_bc5",
}

# DXGI formats (DX10-extended DDS header) -> decoder name.
_DXGI = {
    71: "decode_bc1", 72: "decode_bc1",  # BC1_UNORM(_SRGB)
    77: "decode_bc3", 78: "decode_bc3",  # BC3
    80: "decode_bc4", 81: "decode_bc4",  # BC4
    83: "decode_bc5", 84: "decode_bc5",  # BC5
    95: "decode_bc6", 96: "decode_bc6",  # BC6H
    98: "decode_bc7", 99: "decode_bc7",  # BC7_UNORM(_SRGB)
}


def _dds_decode(data: bytes) -> "Image.Image | None":
    if not _HAVE_TEX or data[:4] != b"DDS ":
        return None
    height = struct.unpack_from("<I", data, 12)[0]
    width = struct.unpack_from("<I", data, 16)[0]
    fourcc = data[84:88]
    payload_off = 128
    fn = None
    if fourcc == b"DX10":
        dxgi = struct.unpack_from("<I", data, 128)[0]
        payload_off = 148
        fn = _DXGI.get(dxgi)
    else:
        fn = _FOURCC.get(fourcc)
    decoder = getattr(texture2ddecoder, fn, None) if fn else None
    if decoder is None:
        return None
    payload = data[payload_off:]
    try:
        bgra = decoder(payload, width, height)
    except Exception:
        return None
    img = Image.frombytes("RGBA", (width, height), bgra, "raw", "BGRA")
    return img


def _convert_dds(path: str) -> bool:
    with open(path, "rb") as f:
        data = f.read()
    img = _dds_decode(data)
    if img is None:
        return False
    img.save(os.path.splitext(path)[0] + ".png")
    return True


# ---------------------------------------------------------------------------
# Wwise audio -> wav (vgmstream handles both .wem and .bnk)
# ---------------------------------------------------------------------------


def _convert_audio(path: str) -> bool:
    if not _VGMSTREAM:
        return False
    out = os.path.splitext(path)[0] + ".wav"
    p = subprocess.run(
        [_VGMSTREAM, "-o", out, path],
        capture_output=True,
    )
    return p.returncode == 0 and os.path.exists(out)


# ---------------------------------------------------------------------------
# JSON pretty-print (validate + reformat in place)
# ---------------------------------------------------------------------------


def _convert_json(path: str) -> bool:
    try:
        with open(path, "rb") as f:
            obj = json.load(f)
    except Exception:
        return False
    with open(path, "w", encoding="utf-8") as f:
        json.dump(obj, f, indent=2, ensure_ascii=False)
    return True


# ---------------------------------------------------------------------------
# dispatch
# ---------------------------------------------------------------------------


def maybe_convert(path: str, det: Detected, data: bytes) -> None:
    """Convert an extracted file in place / alongside, based on detected type."""
    if det.ext == "dds":
        if not _convert_dds(path) and not _HAVE_TEX:
            print("  (skip dds->png: texture2ddecoder/Pillow not installed)",
                  file=sys.stderr)
    elif det.group == "audio" and det.ext in ("wem", "bnk", "riff"):
        if not _convert_audio(path) and not _VGMSTREAM:
            print("  (skip audio->wav: vgmstream-cli not found)", file=sys.stderr)
    elif det.ext == "json":
        _convert_json(path)


def capabilities() -> dict[str, bool]:
    return {
        "dds_to_png": _HAVE_TEX,
        "audio_to_wav": bool(_VGMSTREAM),
        "json_pretty": True,
    }


if __name__ == "__main__":
    print("converter capabilities:", capabilities())
    for arg in sys.argv[1:]:
        ext = os.path.splitext(arg)[1].lstrip(".")
        det = Detected(ext, "?", "")
        with open(arg, "rb") as f:
            data = f.read()
        maybe_convert(arg, det, data)
        print("converted", arg)
