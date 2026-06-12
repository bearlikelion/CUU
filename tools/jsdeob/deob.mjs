// Unbundle + prettify Camelot Unchained webpack UI bundles.
//
// The bundles are minified-but-not-obfuscated webpack output of the shape:
//   (window["webpackJsonp"] = window["webpackJsonp"]||[]).push([[chunkId],{
//       558: function(module, exports, __webpack_require__){ ... },
//       559: function(...) { ... },
//   }]);
// (Older bundles use the plain `(function(modules){...})({0:...,1:...})` form.)
//
// We parse with Babel, locate the module map object, and write each module's
// function body to its own prettified file. This recovers readable per-module
// source without needing webcrack's native isolated-vm dependency (which fails
// to build on Node 26).
//
// Usage: node deob.mjs [--in <dir>] [--out <dir>] [--only <md5prefix>]

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { parse } from "@babel/parser";
import _traverse from "@babel/traverse";
import _generate from "@babel/generator";
import prettier from "prettier";

const traverse = _traverse.default ?? _traverse;
const generate = _generate.default ?? _generate;

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, "..", "..");

function arg(name, def) {
  const i = process.argv.indexOf(name);
  return i >= 0 ? process.argv[i + 1] : def;
}

const IN_DIR = path.resolve(arg("--in", path.join(ROOT, "extracted", "ui")));
const OUT_DIR = path.resolve(arg("--out", path.join(ROOT, "analysis", "js")));
const ONLY = arg("--only", null);

// Friendly names seeded from recon (sourceMappingURL hints + bundle content).
const NAME_HINTS = [
  [/gqlDocuments|OperationDefinition/, "gqlDocuments"],
  [/inventoryFilterButton|paperDoll|warband|battlegroup/i, "hud"],
  [/loginToken|ACCESS_TOKEN_PREFIX|accessToken/, "auth"],
  [/perfhud/i, "perfhud"],
  [/SignalR|signalr/, "transport"],
];

function friendlyName(src, md5) {
  // Prefer an explicit sourceMappingURL basename if present.
  const m = src.match(/sourceMappingURL=([^\s"']+?)\.js\.map/);
  if (m) return m[1].replace(/[~/]/g, "-");
  for (const [re, name] of NAME_HINTS) if (re.test(src.slice(0, 200000))) return name;
  return md5.slice(0, 8);
}

const isModuleFn = (n) =>
  (n?.type === "FunctionExpression" || n?.type === "ArrowFunctionExpression") &&
  n.params.length >= 1 && n.params.length <= 3;

// Find webpack module maps in either webpack form and return a flat list of
// {id, fn} entries:
//   - Object form: { 558: function(module,exports,require){...}, ... }
//   - Sparse-array form: push([[chunk],[ , , function(...){...}, ... ]])  where
//     a module's id is its array index (holes are unused ids).
function findModules(ast) {
  const out = [];
  traverse(ast, {
    ObjectExpression(p) {
      const props = p.node.properties;
      if (props.length < 2) return;
      const entries = [];
      for (const pr of props) {
        if (pr.type !== "ObjectProperty") return;
        const keyOk =
          pr.key.type === "NumericLiteral" ||
          (pr.key.type === "StringLiteral" && /^\d+$/.test(pr.key.value));
        if (!keyOk || !isModuleFn(pr.value)) return;
        entries.push({ id: String(pr.key.value), fn: pr.value });
      }
      out.push(...entries);
      p.skip();
    },
    ArrayExpression(p) {
      const els = p.node.elements;
      // Module arrays are mostly holes/functions; require >=2 functions and
      // that every non-hole element is a module function.
      let fns = 0;
      for (const el of els) {
        if (el === null) continue; // hole
        if (!isModuleFn(el)) return;
        fns++;
      }
      if (fns < 2) return;
      els.forEach((el, i) => { if (el) out.push({ id: String(i), fn: el }); });
      p.skip();
    },
  });
  return out;
}

async function prettifyOrRaw(code) {
  try {
    return await prettier.format(code, {
      parser: "babel",
      printWidth: 100,
      semi: true,
    });
  } catch {
    return code; // keep unformatted rather than lose the module
  }
}

async function processBundle(file) {
  const md5 = path.basename(file, ".js");
  const src = fs.readFileSync(file, "utf8");
  const name = friendlyName(src, md5);
  const outDir = path.join(OUT_DIR, name === md5.slice(0, 8) ? md5 : `${name}_${md5.slice(0, 6)}`);

  let ast;
  try {
    ast = parse(src, {
      sourceType: "unambiguous",
      errorRecovery: true,
      plugins: ["jsx"],
    });
  } catch (e) {
    return { md5, name, modules: 0, error: `parse failed: ${e.message}` };
  }

  const modules = findModules(ast);
  fs.mkdirSync(outDir, { recursive: true });

  if (modules.length === 0) {
    // Not a recognizable module map: just prettify the whole bundle.
    const pretty = await prettifyOrRaw(src);
    fs.writeFileSync(path.join(outDir, "bundle.js"), pretty);
    return { md5, name, modules: 0, note: "whole-bundle prettified (no module map)" };
  }

  let count = 0;
  for (const { id, fn } of modules) {
    // Emit the function body so each module reads as a standalone file.
    let code = generate(fn.body, { comments: true }).code;
    code = code.replace(/^\s*\{/, "").replace(/\}\s*$/, ""); // strip block braces
    const params = fn.params.map((x) => x.name ?? "_").join(", ");
    const header = `// webpack module ${id}  (params: ${params})\n`;
    const pretty = await prettifyOrRaw(code);
    fs.writeFileSync(path.join(outDir, `module_${id}.js`), header + pretty);
    count++;
  }
  return { md5, name, modules: count, outDir: path.relative(ROOT, outDir) };
}

async function main() {
  const files = fs
    .readdirSync(IN_DIR)
    .filter((f) => f.endsWith(".js"))
    .filter((f) => !ONLY || f.startsWith(ONLY))
    .map((f) => path.join(IN_DIR, f));

  fs.mkdirSync(OUT_DIR, { recursive: true });
  const results = [];
  for (const f of files) {
    const sizeMB = (fs.statSync(f).size / 1e6).toFixed(2);
    process.stderr.write(`deob ${path.basename(f)} (${sizeMB} MB)... `);
    const r = await processBundle(f);
    results.push({ ...r, sizeMB });
    process.stderr.write(`${r.modules} modules${r.error ? " ERROR " + r.error : ""}\n`);
  }

  // INDEX.md
  results.sort((a, b) => parseFloat(b.sizeMB) - parseFloat(a.sizeMB));
  let md = "# Deobfuscated UI JavaScript — index\n\n";
  md += "Unbundled with `tools/jsdeob/deob.mjs` (Babel split of webpack module maps + prettier).\n\n";
  md += "| Bundle (md5) | Friendly name | Size MB | Modules | Output |\n";
  md += "|---|---|---|---|---|\n";
  for (const r of results) {
    md += `| ${r.md5} | ${r.name} | ${r.sizeMB} | ${r.modules} | ${r.outDir ?? r.note ?? r.error ?? ""} |\n`;
  }
  fs.writeFileSync(path.join(OUT_DIR, "INDEX.md"), md);
  process.stderr.write(`\nwrote ${path.join(OUT_DIR, "INDEX.md")}\n`);
}

main();
