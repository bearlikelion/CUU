# Camelot Unchained Client Analysis

## I AM NO LONGER ACTIVELY WORKING ON THIS PROJECT

*So I am open sourcing it all instead!*

**Camelot Unchained runs terribly on Linux and Unchained Entertainment (UCE) has informed me they do not want to "spend time trying to support linux" nor do they want my help in fixing their poorly optimized render code.**

Clean-room notes and tooling for studying the locally installed Camelot Unchained
client, its shipped UI bundles, GraphQL usage, asset packaging, and early model
format clues.

The repository is organized for public source control: it is meant to contain
the analysis code, small report artifacts, and written findings. It does not
need to contain the raw game install, extracted asset dumps, generated
dependency folders, or full deobfuscated JavaScript output.

Camelot Unchained is owned by City State Entertainment. This project is an
independent research/tooling repository and is not affiliated with or endorsed
by CSE.

## What Is Here

| Path | Purpose |
| --- | --- |
| `docs/` | Human-readable findings: engine technology, `.spud` asset format, API map, model-format notes, vertex formats, and secrets audit. |
| `tools/CUU/` | Python `.spud` / `potato.cudb` extraction toolkit for locally owned client files. |
| `tools/jsdeob/` | Node-based webpack splitter/prettifier for shipped Coherent Gameface UI bundles. |
| `tools/api/` | GraphQL operation extractor and local secrets scanner. |
| `tools/model/` | WIP model/vertex-format analysis helpers. |
| `perf-capture/` | Linux/Proton performance diagnostic scripts and a curated bug-report write-up. |
| `analysis/api/` | Small generated GraphQL operation artifacts used by the API report. |

Large generated files are intentionally excluded from Git by `.gitignore`.
Regenerate them locally when needed.

## Findings Snapshot

- The UI is Coherent Gameface HTML/CSS/JS rendered through CSE's in-house
  Unchained Engine.
- The UI bundles are minified webpack output, but not heavily obfuscated.
- The client uses GraphQL, SignalR, and REST endpoints; bearer tokens are
  injected by the native client at runtime rather than embedded in the bundles.
- The local asset store is a content-addressed `.spud` pack set indexed by
  `potato.cudb`; chunk hashes are MD5s of decompressed bytes.
- A local secrets scan found no privileged secrets in the checked client files;
  the embedded Sentry DSNs are public ingest keys designed to ship in clients.
- Vertex layout RTTI gives a usable decoder table for 240 engine vertex formats,
  but the full renderable mesh importer is still blocked on mapping live
  ResourceIDs back to on-disk chunks.
- A separate Linux/Proton performance report documents shader compiler issues,
  Coherent UI cost, and GPU-bound stalls under DXVK/Proton.

Start with:

- [`docs/cu-findings-summary.md`](docs/cu-findings-summary.md)
- [`docs/unchained-engine-tech.md`](docs/unchained-engine-tech.md)
- [`docs/cu-api.md`](docs/cu-api.md)
- [`docs/cu-model-format.md`](docs/cu-model-format.md)

## Local Inputs

The tools expect files from a local Camelot Unchained install. These files are
not part of this repository:

```text
assets/spuds/
extracted/ui/
windows_x64/camelotunchained.exe
```

The `.gitignore` excludes those paths, plus generated extraction output, so the
public repository stays small and source-focused.

## Setup

Python tooling:

```bash
python -m venv tools/.venv
tools/.venv/bin/python -m pip install -r tools/CUU/requirements.txt
```

JavaScript tooling:

```bash
cd tools/jsdeob
npm install
```

## Common Workflows

Extract GraphQL operations from locally extracted UI bundles:

```bash
cd tools/jsdeob
npm run graphql
```

Deobfuscate and split UI bundles:

```bash
cd tools/jsdeob
npm run deob
```

The default output is `analysis/js/`. That full output is ignored by Git because
it is large generated code derived from the shipped client. The generated index
file can still be kept as a lightweight artifact.

Run the local secrets scanner against a client/extraction tree:

```bash
python tools/api/secrets_scan.py extracted/ui extracted/data extracted/shaders windows_x64
```

Inspect recovered vertex formats from the local executable:

```bash
python tools/model/vertexformats.py windows_x64/camelotunchained.exe
```

Run the `.spud` extractor:

```bash
python tools/CUU/extract.py --assets assets/spuds --out extracted --dry-run
python tools/CUU/extract.py --assets assets/spuds --out extracted --convert --analyze --verify --progress
```

Capture Linux/Proton performance diagnostics:

```bash
cd perf-capture
CAPTURE_SECS=120 ./capture.sh
CAPTURE_SECS=120 ./gpu-diag.sh
```

The scripts write raw captures outside the repo by default. If raw capture
folders are copied into this tree, `.gitignore` excludes them.

## Publication Notes

- Review the generated `analysis/` tree before publishing. This repo keeps the
  small GraphQL report artifacts trackable but ignores the full `analysis/js/`
  module dump by default.
- Do not commit `assets/`, `extracted/`, `windows_x64/`, `.spud` packs,
  executables, or generated media conversions.
- Do not commit `node_modules/`, virtualenvs, `__pycache__/`, logs, or local
  editor files.
- Do not commit raw performance captures; keep only curated summaries and
  reusable scripts.
- `tools/CUU` currently contains a nested `.git` directory in this checkout.
  Remove that nested repository metadata before adding the files to the root
  repo, otherwise Git may treat it as an embedded repository/submodule.

## Status

This is research tooling, not a finished SDK. Most scripts are intentionally
small and direct so findings can be reproduced against a local client build.
