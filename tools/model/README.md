# cu-model — Camelot Unchained model-format tooling (WIP)

Reverse-engineering CSE's proprietary 3D model/animation formats toward a
Blender importer. **Status: vertex decoder done; on-disk mesh location blocked.**
See `docs/cu-model-format.md` and `docs/cu-vertex-formats.md` for the full
write-up.

## `vertexformats.py` — vertex-format table (done)

Parses the **240** `VertexFormatTemplates::Format<…>` declarations out of
`windows_x64/camelotunchained.exe` (their RTTI names) into attribute lists with
component dtypes, byte sizes, and computed strides. This is the decoder a mesh
importer needs to interpret an interleaved vertex buffer.

```bash
python tools/model/vertexformats.py windows_x64/camelotunchained.exe
# -> 240 formats, strides, skinned-vs-static, example signatures
```

Use programmatically:
```python
from vertexformats import load_formats_from_exe, build_table
formats = load_formats_from_exe("windows_x64/camelotunchained.exe")
by_stride = build_table("windows_x64/camelotunchained.exe")  # stride -> [VertexFormat]
```

## What's blocked

The renderable interleaved vertex/index buffers are referenced through the
engine's **ResourceID** system, not by content hash, and have not surfaced via
static analysis of the extracted chunks (the `0x0100` single-stream Float3 files
turned out to be collision/bounds primitives). The next step is a **RenderDoc**
runtime capture of the now-booting client to anchor the on-disk format from a
known-good live buffer. Once a mesh chunk's header is decoded, `vertexformats.py`
plugs straight into a `cumesh.py` parser + Blender addon.
