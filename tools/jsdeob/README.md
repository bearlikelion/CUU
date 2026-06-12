# cu-jsdeob — UI JavaScript deobfuscation + GraphQL extraction

Tooling to make Camelot Unchained's extracted UI JavaScript readable and to
recover its GraphQL API.

The bundles (`extracted/ui/*.js`) are **minified but not obfuscated** webpack
output — identifiers and structure are intact. `sourceMappingURL` points at
external `.map` files that were **not shipped**, so we reconstruct readable
source by unbundling, not by sourcemaps.

## Setup

```bash
cd tools/jsdeob
npm install        # @babel/* + prettier + graphql (all pure-JS)
```

> We deliberately do **not** use `webcrack`: it depends on the native
> `isolated-vm`, which fails to build on Node 26. Our Babel-based splitter is
> enough because the bundles aren't string-obfuscated.

## Deobfuscate (unbundle + prettify)

```bash
node deob.mjs                 # all of extracted/ui/*.js -> analysis/js/
node deob.mjs --only a87a     # one bundle by md5 prefix
node deob.mjs --in <dir> --out <dir>
```

For each bundle it locates the webpack module map (both the object form
`{558: fn, …}` and the sparse-array form `push([[chunk],[ ,,fn,… ]])`), writes
each module to `analysis/js/<name>_<md5>/module_<id>.js` (prettified), and
updates `analysis/js/INDEX.md`. Bundles with no module map (libraries, the
`gqlDocuments` object bundle) are prettified whole to `bundle.js`.

Result on this build: **~4,600 readable modules** across the bundles (the two
HUD bundles alone split into 772 + 600 React modules).

## Extract GraphQL operations

```bash
node ../api/extract_graphql.mjs      # -> analysis/api/operations/*.graphql
```

Pulls every embedded `{"kind":"Document",…}` AST, recovers exact SDL from the
operations' original `loc.source.body`, validates each with `parse()`, and writes
per-operation files plus a combined `operations.graphql`. (5 queries + 24
fragments on this build.)

## Notes

- `tools/api/` reuses this package's `node_modules` via a symlink, so install
  here first.
- All steps are offline and read-only against the game files.
