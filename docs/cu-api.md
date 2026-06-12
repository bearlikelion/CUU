# Camelot Unchained — client API map

Reconstructed from the deobfuscated UI bundles (`analysis/js/`, produced by
`tools/jsdeob/deob.mjs`) and the extracted GraphQL operations
(`analysis/api/`, produced by `tools/api/extract_graphql.mjs`). Read-only
analysis of locally-owned client files; no servers were contacted.

## Hosts

| Host | Role |
|------|------|
| `api.camelotunchained.com` | Primary web API: **GraphQL** endpoint + **SignalR** hub (`/signalr`) |
| `hatcheryapi.camelotunchained.com` | Account / login / character web API (shard: **Hatchery**) |
| `hatchery.camelotunchained.com`, `hatcheryd.camelotunchained.com` | Hatchery game/login shards |
| `fledgling.camelotunchained.com` | Fledgling shard |
| `api.citystateentertainment.com` | CSE corporate API (legacy) |
| `camelot-unchained.s3.amazonaws.com`, `s3.amazonaws.com/camelot-unchained/` | Static asset CDN (icons, character-creation art) |
| `camelotunchained.com/v3/` | Marketing/website links surfaced in UI |

The active host is **not hardcoded** in the UI bundles — the client reads it
from engine-injected config (`game`/`client` objects, `webAPIHost`/`apiHost`,
`GraphQLServiceImpl.socketUrl`). The shard is selected by the launcher
(`cmdline.json` → `shardAPIUrl`, e.g. `https://hawkingapi.camelotunchained.com`).

## Protocols

- **GraphQL over HTTP(S)** — queries/mutations POSTed to the web API.
- **GraphQL subscriptions over WebSocket** — `GraphQLServiceImpl` exposes a
  `socketUrl`; subscription documents are delivered over the socket.
- **SignalR** (legacy ASP.NET / jQuery SignalR) — realtime hub at
  `api.camelotunchained.com/signalr` (negotiate → WebSocket upgrade). Used for
  push notifications the GraphQL layer doesn't cover.
- **REST** — Hatchery account/login endpoints (token exchange).

## Authentication

Bearer-token, attached uniformly to web requests:

```js
// from analysis/js (auth/transport modules)
ACCESS_TOKEN_PREFIX = "Bearer";
headers.Authorization = `Bearer ${game.accessToken}`;
// equivalently: client_1.default.ACCESS_TOKEN_PREFIX + " " + client_1.default.accessToken
```

- `accessToken` / `loginToken` are **injected at runtime** by the native client
  (the `cuAPI` / `game` bridge object exposed to the Coherent Gameface webview),
  not embedded in the bundles.
- Some legacy paths build `Authorization: "Basic " + btoa(user + ":" + pass)`
  for direct login against the Hatchery API.

## GraphQL operations (extracted)

5 query operations are compiled into the bundles as `graphql-tag` Document ASTs
(in `1d72eb33….js`, the `gqlDocuments` bundle) and recovered to SDL in
`analysis/api/operations/`:

| Operation | Type | Domain |
|-----------|------|--------|
| `CharacterInfo` | query | character / progression (`myCharacter`, skillParts, characterStats) |
| `InventoryBase` | query | inventory |
| `ItemAdded` | query | inventory events |
| `PaperDollContainer` | query | equipment / paper-doll |
| `TradeWindow` | query | trading |

Plus **24 fragments** (e.g. `MyCharacter on CUCharacter` → `id, name, faction,
race, gender, archetype`). Full SDL: `analysis/api/operations.graphql`.

> Note: only these 5 **precompiled** operations exist in the shipped bundles.
> Mutations and subscriptions are issued at runtime via gql template strings /
> SignalR rather than precompiled Documents, so they don't appear as recoverable
> `Document` ASTs. (Earlier recon over-counted subscriptions by matching library
> prose like "subscription object" / "mutation observer".)

## Error reporting

The client ships **Sentry** for crash/error telemetry — a public Sentry DSN is
embedded (see `docs/cu-secrets-audit.md`). A DSN is an ingest-only key intended
to ship in clients; it is not a privileged secret.
