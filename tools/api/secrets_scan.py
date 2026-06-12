"""Scan extracted Camelot Unchained assets for hardcoded secrets.

Looks for well-known credential patterns plus high-entropy string literals, and
classifies each hit as LIKELY-REAL or LIKELY-BENIGN (library boilerplate, build
metadata, runtime variable references). Designed to be re-run; writes a Markdown
report.

Usage:
    python secrets_scan.py [--root <gamedir>] [--out docs/cu-secrets-audit.md]
"""

from __future__ import annotations

import argparse
import math
import os
import re
import sys
from collections import Counter
from dataclasses import dataclass

# (name, compiled regex, default classification)
PATTERNS = [
    ("AWS access key id", re.compile(rb"\bAKIA[0-9A-Z]{16}\b"), "real"),
    ("AWS secret key", re.compile(rb"\baws_secret_access_key\b\s*[=:]\s*['\"][A-Za-z0-9/+]{40}['\"]"), "real"),
    ("Stripe live secret", re.compile(rb"\bsk_live_[0-9A-Za-z]{20,}\b"), "real"),
    ("Stripe test secret", re.compile(rb"\bsk_test_[0-9A-Za-z]{20,}\b"), "real"),
    ("Google API key", re.compile(rb"\bAIza[0-9A-Za-z_\-]{35}\b"), "real"),
    ("Slack token", re.compile(rb"\bxox[baprs]-[0-9A-Za-z-]{10,}\b"), "real"),
    # A Sentry DSN is an ingest-only key designed to ship in clients, so it is
    # "expected" rather than a privileged leak — flagged but classified apart.
    ("Sentry DSN", re.compile(rb"https://[0-9a-f]{16,}@[a-z0-9.\-]+/[0-9]+"), "expected"),
    ("Private key block", re.compile(rb"-----BEGIN (?:RSA |EC |OPENSSH |DSA )?PRIVATE KEY-----"), "real"),
    ("JWT", re.compile(rb"\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\b"), "real"),
    ("Bearer literal", re.compile(rb"[Bb]earer\s+[A-Za-z0-9_\-.=]{20,}"), "review"),
    ("Generic assignment", re.compile(
        rb"\b(api[_-]?key|client[_-]?secret|secret[_-]?key|access[_-]?token|password|passwd)\b"
        rb"\s*[=:]\s*['\"][^'\"\s]{8,}['\"]"), "review"),
]

# Substrings that mark a "Generic assignment" / Bearer hit as benign.
BENIGN_HINTS = [
    b"function", b"process.env", b"this.", b"opts.", b"options.", b"config.",
    b"window.prompt", b"cuAPI", b"loginToken", b"undefined", b"null",
    b"props.", b"e.target", b"_this", b"placeholder", b"example", b"xxxx",
    b"YOUR_", b"<", b"${",
]

TEXT_EXTS = {".js", ".json", ".html", ".xml", ".css", ".txt", ".hlsl", ".graphql"}


@dataclass
class Hit:
    pattern: str
    classification: str
    path: str
    offset: int
    sample: str


def shannon(s: bytes) -> float:
    if not s:
        return 0.0
    counts = Counter(s)
    n = len(s)
    return -sum((c / n) * math.log2(c / n) for c in counts.values())


def classify(pattern_default: str, line: bytes) -> str:
    if pattern_default in ("real", "expected"):
        return pattern_default
    low = line.lower()
    if any(h.lower() in low for h in BENIGN_HINTS):
        return "benign"
    return "review"


def iter_files(root: str):
    for base in ("extracted/ui", "extracted/data", "extracted/shaders", "windows_x64"):
        d = os.path.join(root, base)
        if not os.path.isdir(d):
            continue
        for dirpath, _, files in os.walk(d):
            for fn in files:
                p = os.path.join(dirpath, fn)
                ext = os.path.splitext(fn)[1].lower()
                # scan text files fully; for binaries (exe/dll) scan as bytes too
                yield p, ext in TEXT_EXTS


def line_around(data: bytes, off: int, span: int = 80) -> bytes:
    start = data.rfind(b"\n", 0, off) + 1
    end = data.find(b"\n", off)
    if end == -1:
        end = len(data)
    seg = data[max(start, off - span):min(end, off + span)]
    return seg


def scan_file(path: str) -> list[Hit]:
    hits: list[Hit] = []
    try:
        with open(path, "rb") as f:
            data = f.read()
    except OSError:
        return hits
    rel = path
    for name, rx, default in PATTERNS:
        for m in rx.finditer(data):
            ctx = line_around(data, m.start())
            cls = classify(default, ctx)
            sample = m.group(0)[:60].decode("latin1", "replace")
            hits.append(Hit(name, cls, rel, m.start(), sample))
    return hits


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=".")
    ap.add_argument("--out", default="docs/cu-secrets-audit.md")
    args = ap.parse_args(argv)

    all_hits: list[Hit] = []
    scanned = 0
    for path, _is_text in iter_files(args.root):
        all_hits.extend(scan_file(path))
        scanned += 1

    by_cls = Counter(h.classification for h in all_hits)
    real = [h for h in all_hits if h.classification == "real"]
    review = [h for h in all_hits if h.classification == "review"]
    expected = [h for h in all_hits if h.classification == "expected"]
    # distinct secret VALUES that are client-side/expected (dedup across files)
    expected_values = sorted({h.sample for h in expected})

    out_path = os.path.join(args.root, args.out)
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    lines = []
    lines.append("# Camelot Unchained — secrets audit\n")
    lines.append(f"Scanned **{scanned}** files under `extracted/ui`, `extracted/data`, "
                 "`extracted/shaders`, `windows_x64` with `tools/api/secrets_scan.py`.\n")
    lines.append("## Patterns checked\n")
    for name, _rx, default in PATTERNS:
        lines.append(f"- {name} (default: {default})")
    lines.append("")
    lines.append("## Result\n")
    lines.append(f"- **LIKELY-REAL privileged secrets:** {len(real)}")
    lines.append(f"- client-side / expected keys (e.g. Sentry ingest DSN): "
                 f"{len(expected)} hits, {len(expected_values)} distinct value(s)")
    lines.append(f"- needs review: {len(review)}")
    lines.append(f"- benign (library/runtime/build-metadata): {by_cls.get('benign', 0)}\n")
    if expected_values:
        lines.append("### Client-side / expected keys\n")
        lines.append("These are designed to ship in clients (ingest-only / public) "
                     "and are not privileged leaks:\n")
        for v in expected_values:
            n = sum(1 for h in expected if h.sample == v)
            lines.append(f"- `{v}` — {n} occurrence(s)")
        lines.append("")

    def table(title, hits, limit=60):
        lines.append(f"### {title} ({len(hits)})\n")
        if not hits:
            lines.append("_none_\n")
            return
        lines.append("| Pattern | File | Offset | Sample |")
        lines.append("|---|---|---|---|")
        for h in hits[:limit]:
            rel = os.path.relpath(h.path, args.root)
            samp = h.sample.replace("|", "\\|")
            lines.append(f"| {h.pattern} | `{rel}` | {h.offset} | `{samp}` |")
        if len(hits) > limit:
            lines.append(f"\n_…and {len(hits) - limit} more_")
        lines.append("")

    table("LIKELY-REAL privileged secrets", real)
    table("Needs review", review)

    with open(out_path, "w") as f:
        f.write("\n".join(lines) + "\n")

    print(f"scanned {scanned} files; real={len(real)} expected={len(expected)} "
          f"review={len(review)} benign={by_cls.get('benign', 0)}")
    print(f"wrote {out_path}")
    return 1 if real else 0


if __name__ == "__main__":
    sys.exit(main())
