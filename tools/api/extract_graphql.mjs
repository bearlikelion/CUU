// Extract GraphQL operations from Camelot Unchained UI bundles.
//
// Operations are compiled by graphql-tag into AST DocumentNodes and embedded as
// JSON, e.g.  exports.default = {"CharacterInfo":{"kind":"Document",...}, ...}.
// Each OperationDefinition's loc.source.body holds the ORIGINAL query text, so
// we recover exact SDL from that when present, and otherwise print() the AST.
//
// Usage: node extract_graphql.mjs [--in <dir>] [--out <dir>]

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { print, parse } from "graphql";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, "..", "..");

function arg(name, def) {
  const i = process.argv.indexOf(name);
  return i >= 0 ? process.argv[i + 1] : def;
}
const IN_DIR = path.resolve(arg("--in", path.join(ROOT, "extracted", "ui")));
const OUT_DIR = path.resolve(arg("--out", path.join(ROOT, "analysis", "api")));

// Pull every {"kind":"Document",...} JSON object out of a JS source string by
// brace-matching from each occurrence. Robust to minification.
function extractDocumentJsons(src) {
  const docs = [];
  const marker = '{"kind":"Document"';
  let idx = 0;
  while ((idx = src.indexOf(marker, idx)) !== -1) {
    let depth = 0, i = idx, inStr = false, esc = false;
    for (; i < src.length; i++) {
      const c = src[i];
      if (inStr) {
        if (esc) esc = false;
        else if (c === "\\") esc = true;
        else if (c === '"') inStr = false;
      } else {
        if (c === '"') inStr = true;
        else if (c === "{") depth++;
        else if (c === "}") {
          depth--;
          if (depth === 0) { i++; break; }
        }
      }
    }
    const slice = src.slice(idx, i);
    try {
      docs.push(JSON.parse(slice));
    } catch {
      /* truncated/invalid candidate; skip */
    }
    idx = i;
  }
  return docs;
}

function opInfo(doc) {
  const ops = (doc.definitions || []).filter((d) => d.kind === "OperationDefinition");
  const frags = (doc.definitions || []).filter((d) => d.kind === "FragmentDefinition");
  return { ops, frags };
}

function sdlFromDoc(doc) {
  // Prefer the original source body (exact fidelity) if the AST carries it.
  const bodies = new Set();
  for (const def of doc.definitions || []) {
    const body = def?.loc?.source?.body;
    if (body) bodies.add(body.trim());
  }
  if (bodies.size === 1) return [...bodies][0];
  // Fall back to printing the normalized AST.
  try {
    // strip loc to avoid print() choking on partial loc objects
    return print(JSON.parse(JSON.stringify(doc, (k, v) => (k === "loc" ? undefined : v))));
  } catch (e) {
    return null;
  }
}

function main() {
  const files = fs.readdirSync(IN_DIR).filter((f) => f.endsWith(".js"));
  const byName = new Map(); // opName -> sdl
  const fragments = new Map(); // fragName -> sdl
  const summary = []; // {name,type,file}

  for (const f of files) {
    const src = fs.readFileSync(path.join(IN_DIR, f), "utf8");
    if (!src.includes('"kind":"Document"')) continue;
    const docs = extractDocumentJsons(src);
    for (const doc of docs) {
      const { ops, frags } = opInfo(doc);
      const sdl = sdlFromDoc(doc);
      if (!sdl) continue;
      for (const op of ops) {
        const name = op.name?.value || "anonymous";
        if (!byName.has(name)) {
          byName.set(name, sdl);
          summary.push({ name, type: op.operation, file: f });
        }
      }
      for (const fr of frags) {
        const name = fr.name?.value;
        if (name && !fragments.has(name)) fragments.set(name, sdl);
      }
    }
  }

  fs.mkdirSync(path.join(OUT_DIR, "operations"), { recursive: true });
  for (const [name, sdl] of byName) {
    fs.writeFileSync(path.join(OUT_DIR, "operations", `${name}.graphql`), sdl + "\n");
  }

  // Combined file
  let combined = "# Camelot Unchained — GraphQL operations\n";
  combined += `# Extracted from ${files.length} UI bundles by tools/api/extract_graphql.mjs\n\n`;
  const order = { query: 0, mutation: 1, subscription: 2 };
  summary.sort((a, b) => (order[a.type] - order[b.type]) || a.name.localeCompare(b.name));
  for (const s of summary) {
    combined += `# ===== ${s.type.toUpperCase()} ${s.name}  (from ${s.file}) =====\n`;
    combined += byName.get(s.name).trim() + "\n\n";
  }
  fs.writeFileSync(path.join(OUT_DIR, "operations.graphql"), combined);

  // Validate every emitted op round-trips through parse()
  let parseOk = 0, parseBad = 0;
  for (const [, sdl] of byName) {
    try { parse(sdl); parseOk++; } catch { parseBad++; }
  }

  const counts = summary.reduce((m, s) => ((m[s.type] = (m[s.type] || 0) + 1), m), {});
  console.error(`operations: ${byName.size} (` +
    Object.entries(counts).map(([k, v]) => `${v} ${k}`).join(", ") + `)`);
  console.error(`fragments: ${fragments.size}`);
  console.error(`parse() round-trip: ${parseOk} ok, ${parseBad} failed`);
  console.error(`wrote ${path.join(OUT_DIR, "operations.graphql")} + operations/*.graphql`);
}

main();
