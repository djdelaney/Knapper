# Usage

Running Knapper, configuring it, connecting clients, and the tool surface
agents see. Deployment to the production LXC is `ops/ct106-runbook.md`.

## Running locally (dev)

```sh
export Vault__RootPath=$HOME/dev-vault          # a SYNTHETIC vault — see below; never a real one
export Vault__LockDirectory=$HOME/.local/state/knapper/locks  # OUTSIDE the vault, and not in shared /tmp
export Vault__AuditLogPath=$HOME/.local/state/knapper/audit.jsonl
export Sync__Mode=open                          # EXPLICIT dev opt-out of the sync gate
dotnet run --project src/Knapper.Mcp            # http://127.0.0.1:3535
curl -s 127.0.0.1:3535/health | jq .status      # "ok"
```

For a vault to point it at, `tools/dev-vault.sh` generates a synthetic one —
invented notes shaped like a real vault (wikilinks, embeds, attachments,
frontmatter in every shape, unicode names, one of each lint finding, hidden
entries), plus an `env.sh` holding the exports above:

```sh
tools/dev-vault.sh /tmp/kdev                    # target must be new or empty
. /tmp/kdev/env.sh && dotnet run --project src/Knapper.Mcp
```

It refuses a non-empty target and any folder inside an existing Obsidian
vault. `--hazards` adds the cases Knapper refuses or degrades on by design —
a Sync conflict copy (so `/up` answers 503), a symlink out of the vault, a
FIFO named `*.md`, a file over the Sync size ceiling — and is off by default
so a plain dev vault reports healthy. Never build a dev vault from real
notes: this repository is public.

Prereqs: .NET 11 SDK, `ripgrep`, `git` on PATH. The sync gate DEFAULTS to
`heartbeat` (fail closed: without a heartbeat path the server refuses to
start) — `Sync__Mode=open` is the deliberate dev opt-out, and the server
logs a warning while it's active. The CLI reads the same settings:

```sh
dotnet run --project src/Knapper.Cli -- doctor
```

To try transfer grants against a dev server, local-only mode gives the
loopback caller a principal without Access (the server refuses it on any
configuration that is not "this machine only"):

```sh
export Transfer__LocalOnly=true
export Transfer__PublicOrigin=http://127.0.0.1:3535
export Download__Enabled=true Download__AllowedPrefixes__0=<a folder in the vault>
export Upload__Enabled=true                     # add Upload__AllowReplace=true to try replace
```

Developing from a Claude Code cloud session instead: see
[cloud-development.md](cloud-development.md) for the environment setup and
how to verify it.

## Configuration reference

Sources, in precedence order: environment variables (`Section__Key=…`) →
`appsettings.json` next to the binary. All settings:

### `Vault:*` — the vault and its budgets

| Key | Default | Meaning |
|---|---|---|
| `RootPath` | — (required) | Absolute vault path. Startup fails without it. |
| `LockDirectory` | — (required) | flock lock files. MUST be outside the vault (enforced at startup). |
| `AuditLogPath` | — (required by Mcp) | Append-only JSONL, one line per **mutation** attempt (including rejected ones). Reads are never audited — no vault object changed, so there is nothing for the entry to be about; for read activity use `Mcp:LogToolCalls` below, which writes somewhere else entirely. Created mode 0600. MUST be outside the vault (enforced). |
| `CommitStampPath` | "" (off) | Fsync-touched by every successful `knapper commit` run, including "nothing to commit" — the external monitor's git-freshness signal. Outside the vault (enforced). |
| `MetricsPath` | "" (memory-only) | Bounded cumulative counters (tool outcomes, timeouts, stale rejections, truncation, generation-changed, audit-append failures, convention warnings) snapshotted as one JSON line for the external monitor. Outside the vault (enforced). **Eventually consistent, and per-process** — see below. |
| `RipgrepPath` | `rg` | The search engine binary. **Must be ripgrep 16+** — rg 14 reports `"searches": 0` for a query with no matches, emptying the `scanned_files` evidence behind every "no match"; rg 15 lets a glob character class match `/`, so `vault_search` and `vault_files` would disagree about what a glob means. `knapper doctor` fails on anything older and names the absolute path it resolved (or, on a miss, the `PATH` it searched — the service's `PATH` is systemd's, not the operator's shell's); Debian's apt package is still 14.x. |
| `QueryTimeoutMs` | 10000 | Wall-clock budget per query. |
| `MaxResultsPerPage` | 200 | Hard page-size ceiling (per-query `maxResults` is clamped to it). |
| `MaxOutputBytes` | 1000000 | Match-text byte budget per search page. |
| `MaxReadBytes` | 4000000 | Whole-file read cap; beyond it reads fail `TooLarge` explicitly. |
| `MaxBatchItems` | 50 | Cap for batch read, batch mutation and `vault_lint`'s `paths`. |
| `LockTimeoutMs` | 10000 | How long a mutation waits for its locks. |
| `HealthScanBudgetMs` | 5000 | Wall clock for EACH vault walk on the health path — the conflict scan (every `/health` and `/up`) and the oversized scan — and doctor's oversized scan. A walk over budget reports "could not tell" (`scanError: timeout:…`) and degrades health until the vault shrinks or this rises. 500–7000; the cap exists because one `/up` can run both walks plus the 5 s ripgrep probe inside the monitor's 20 s `CURL_TIMEOUT`. Startup refuses a value outside it; doctor prints what it parsed. |
| `ArchivedPrefixes` | *(empty)* | Vault subtrees holding superseded copies, vault-relative and rooted (`Archive`, `Notes/Old`). Two effects, deliberately different. **Queries** skip them unless the caller names one as its scope, and every response declares which it skipped in `excludedPrefixes` — so `truncated: false` keeps meaning "exhaustive over a scope you can see". **Mutations** refuse `[PathArchived]` for anything that would CHANGE what is already there (edit, append, delete, a move's source), while `vault_create`, `vault_mkdir` and a move's DESTINATION stay legal — filing a superseded copy is the workflow this protects, so banning it would ban archiving. Matching is ordinal and boundary-aware: `Archive` does not claim `Archived Recipes/`, and does not claim `archive/`. Validated at boot; a malformed entry refuses startup. Set it with `Vault__ArchivedPrefixes__0=Archive`. |

### `Mcp:*` — the HTTP surface

| Key | Default | Meaning |
|---|---|---|
| `BindAddress` | `127.0.0.1` | IP literal (never "localhost"). Loopback in production too — cloudflared is the only ingress. A non-loopback address with `Access:Enabled` false **refuses startup**: the Host allowlist stops browsers, not machines, so another host sending `Host: localhost` would otherwise read and mutate the whole vault. |
| `Port` | 3535 | |
| `AllowedHosts` | `[]` | Extra Host-header names for HostGuard (the public hostname). Loopback names always allowed. A public name with `Access:Enabled` false **refuses startup** — see `Access:AllowPublicHostsWithoutAccess`. |
| `DisabledTools` | `[]` | Tools removed from list AND call. Unknown names fail startup. |
| `ReadOnly` | false | Read-only deployment: removes (from list AND call) every tool whose `[McpServerTool]` does not declare `ReadOnly = true` — today the seven mutation tools. DERIVED from the attributes, so a write tool added later is covered automatically, and a tool that forgets the flag counts as a writer. Combines with `DisabledTools`. Verify such a deployment with `knapper verify --expect-read-only`: it then asserts exactly the read-only surface (`ToolNames.ReadOnly`) and that the write tools are UNCALLABLE, not just unlisted. Without the flag, verify fails it on MISSING tools — deliberately never inferred, or a partially registered server would pass as read-only. |
| `DataProtectionKeysPath` | — | Where ASP.NET Core Data Protection keeps its key ring. Unset on a host with no writable user profile (systemd `ProtectHome`), the framework falls back to an in-memory ring and logs three warnings (EventIds 50, 59, 35) on EVERY start. Set, those stop; EventId 35 ("no XML encryptor") still appears once each time a key is CREATED — the first start, then at the framework's ~90-day rotation. Absolute and outside the vault (startup refuses otherwise); created owner-only. ⚠️ The keys are stored unencrypted because nothing here uses Data Protection for anything that matters; the change that gives it a real consumer (cookies, antiforgery, `IDataProtector`) owes an at-rest decision in the same commit. |
| `RestrictHealthToLoopback` | true | `/health` (detailed) 404s for non-loopback callers. |
| `VaultName` | — | The vault's display name in the server instructions (`… Obsidian vault ("Name").`). Unset, they name no vault — the build ships nobody's. ≤ 64 chars, no control characters or `"`; startup refuses otherwise. |
| `LogToolCalls` | true | One Information log line per tool call, reads included — to **stdout**, i.e. the service journal (`journalctl -u knapper`), never to `Vault:AuditLogPath`. The two settings sit next to each other in the unit file and write to different places: audit log = mutations only, on disk; this = every call, in the journal. |
| `Access:Enabled` | false | Cloudflare Access assertion validation at the origin. |
| `Access:AllowPublicHostsWithoutAccess` | false | Boot with a public `AllowedHosts` entry while `Access:Enabled` is false. Refused by default because the pair serves the whole vault, unauthenticated, to anything reaching the hostname. For test rigs with their own fake edge in front; never production. |
| `Access:TeamDomain` | — | `https://TEAM.cloudflareaccess.com` (with scheme; compared to `iss`). |
| `Access:Audience` | — | The Access app's AUD tag. Required when enabled. |
| `Access:MonitoringAudience` | — | Second AUD accepted on `/up` only. Must differ from `Access:Audience` — equal values would give the monitoring credential the whole vault surface, so startup **refuses**. Empty is the **single-app setup**: `/up` falls back to accepting the owner audience, so the monitor authenticates with the vault's own token and the credential in its config file on another machine carries every note. Supported, but a downgrade, not a neutral default — and note the asymmetry: an equal AUD refuses startup outright, while an empty one boots clean with `doctor` all-ok, `/health` and `/up` green, and `knapper verify` *skipping* the check that would catch it (no `CF_MONITOR_*` pair to test with). A startup **warning** is the only signal, so two apps is the default (runbook §6.2 creates both before the unit is edited). |
| `Access:AllowLoopback` | true | Same-box health checks (`/health`, `/up`) need no assertion; the MCP endpoint is NOT covered unless `Access:AllowLoopbackMcp` is set. "Same-box" requires a loopback TCP peer AND a loopback Host header — tunneled requests proxied by cloudflared arrive from 127.0.0.1 but keep their public hostname, so they are always validated. |
| `Access:AllowLoopbackMcp` | false | Extend the loopback exemption to the MCP endpoint, for an agent running on the same box. Off by default, so with Access on every vault call needs an assertion. **Only with cloudflared as the sole proxy on the box:** any other reverse proxy that rewrites Host to a loopback name (nginx's default `proxy_pass` does) makes every caller it forwards look same-box, and they would reach the whole vault unauthenticated. The server warns at startup when this is on and `knapper doctor` states it. Ignored when `Access:AllowLoopback` is false. |

### `Sync:*` — the mutation gate

| Key | Default | Meaning |
|---|---|---|
| `Mode` | `heartbeat` | `heartbeat` (production default — refuses startup without `HeartbeatPath`, so a forgotten env line fails closed) or `open` (dev-only explicit opt-out, logged warning). |
| `HeartbeatPath` | — | File the sync probe touches; mutations require it fresh. |
| `MaxAgeSeconds` | 300 | Staleness threshold. Missing file = blocked (fail closed). |
| `MaxFileBytes` | 5242880 | Largest file Obsidian Sync will carry; a write producing more is refused `TooLargeToSync`. A property of your **Sync plan**, not of Knapper — set it to match. The default is the standard plan's "max 5.00 MB" MEASURED: 5 MiB inclusive (2026-09-26: 5,242,880 bytes synced, 5,242,881 was refused at upload). Re-measure after a plan change or an `obsidian-headless` upgrade before trusting it. Errors are asymmetric: too low refuses writes loudly, too high strands them **silently**. Applies in every `Mode` — a guard with a mode-shaped hole is a bypass. |

### `Conventions:*` — the vault's note-writing conventions

What the write tools' descriptions tell agents, and which rules each write is
checked against. **All off by default: the build ships nobody's conventions**,
and an unconfigured server's write tools state none. Configuration, never
vault content — a rule read from a note could be switched off by the agents it
constrains (the same reason `ArchivedPrefixes` is config). Each flag drives
both the sentence in the descriptions and the matching warning, so the two
cannot disagree. Validated at boot, and startup refuses a combination that
pushes any description past the client's 2048-character delivery cap.
`knapper doctor` prints what it parsed.

| Key | Default | Meaning |
|---|---|---|
| `WikilinksOnly` | false | "Internal links are [[wikilinks]], never markdown links." Warns `markdown_internal_link` when a write ADDS a markdown link or embed whose target is not a URL (outside code; links already in the note are not re-reported). |
| `NoNewFrontmatter` | false | "Do not add frontmatter to a note that lacks it." Warns `frontmatter_added` when an edit/append gives an existing note its first frontmatter block. New notes are not checked — which note types carry frontmatter is a per-vault rule a flag cannot express. |
| `NoNewTags` | false | "Do not add tags to a note that does not use them." Warns `tags_added` when an edit/append gives an existing tagless note its first tag (inline `#tag` or frontmatter `tags`). New notes are not checked. Broken YAML reads as "could not tell", never "had none". |
| `Style` | — | Free-text style guidance appended to the writing clause. Stated, never checked. ≤ 400 chars, one line. |
| `NewNoteFolder` | — | Vault-relative default folder for new notes, stated on `vault_create`/`vault_mkdir`/`vault_move`. "Unless a more specific folder clearly fits" is a judgement, so only the case it never covers is checked: a note created or moved to the vault ROOT warns `note_at_vault_root`. |

Warnings are **advisory**: the write has already committed and verified, and
the receipt's `warnings` (per item for `vault_batch`) says what to fix with a
follow-up edit. Every warning returned is also counted in `metrics.json`
(`ConventionWarnings`) — a trend showing whether agents keep breaking the
conventions, deliberately not an alert threshold: it is a steering problem,
never an outage. To see WHO: the write's audit entry carries the rule codes in
`Warnings` (codes only — never the messages, which quote note content), next
to its `Client`:
`jq -c 'select(.Warnings) | {At, Client, Op, Path, Warnings}' audit.jsonl`. The check never fails a write — anything it cannot judge
(non-Markdown, non-UTF-8, unparseable YAML) yields no warning.

### `Transfer:*`, `Download:*`, `Upload:*` — transfer grants

Byte-exact file transfer between an agent's disk and the vault
([proposals/transfer-grants.md](proposals/transfer-grants.md)). An
authenticated MCP call issues a single-use, short-lived **grant**; the agent
moves the bytes with plain `curl` from its shell. Both directions are built and
both are off by default. An upload's PUT only STAGES bytes; nothing lands in the
vault until `vault_upload_commit`, which goes through the ordinary conditional
write.
Startup and `knapper doctor` share one validator and refuse an incoherent
configuration.

| Key | Default | Meaning |
|---|---|---|
| `Transfer:PublicOrigin` | empty | Exact origin grant URLs are built from (`https://host[:port]`, nothing else); never derived from request headers. Required when a direction is on; its host must be in `Mcp:AllowedHosts` (or loopback). Grant URLs append the fixed `/transfer/...` path. |
| `Transfer:LocalOnly` | `false` | Same-machine deployments without Access: mints a fixed local principal for a loopback caller and allows a loopback `http://` origin. Refused unless `Mcp:Access:Enabled` is false, `Mcp:BindAddress` is loopback, `Mcp:AllowedHosts` names only loopback hosts, and `Mcp:Access:AllowPublicHostsWithoutAccess` is false. |
| `Transfer:MaxBufferedBytes` | `33554432` | Shared in-memory byte budget for grant snapshots. Must hold one `Sync:MaxFileBytes` file. A full budget refuses per item (`DownloadCapacityExceeded`); nothing is evicted. |
| `Transfer:MaxTrackedGrants` | `128` | Active plus retained terminal grant records. |
| `Download:Enabled` | `false` | `vault_download_prepare` and `GET /transfer/downloads/*` together. Refused on an `Mcp:ReadOnly` deployment or with `vault_download_prepare` in `Mcp:DisabledTools` — hiding the tool must never leave the route usable. |
| `Download:AllowedPrefixes` | `[]` | Vault-relative prefixes downloads may serve. **Empty serves nothing.** Ordinal and boundary-aware, like `Vault:ArchivedPrefixes`. |
| `Download:GrantLifetimeSeconds` | `300` | Issued-to-served lifetime (10–3600). |
| `Download:MaxActiveGrants` / `MaxActiveGrantsPerPrincipal` | `16` / `16` | Unserved grants, process-wide and per principal. |
| `Upload:Enabled` | `false` | The three upload tools and `PUT /transfer/uploads/*` together. Refused on an `Mcp:ReadOnly` deployment (which hides `vault_upload_commit`) or with any upload tool in `Mcp:DisabledTools`. |
| `Upload:AllowReplace` | `false` | Permit `mode: "replace"`: whole-file replacement, always conditional on a fresh `expectSha256`. Off by default per brief §7; `create` is always available. |
| `Upload:GrantLifetimeSeconds` | `600` | Issued-to-commit-start lifetime (30–3600). |
| `Upload:ReceiveTimeoutSeconds` | `60` | Absolute deadline for one PUT's body (5–lifetime); the `send` recipe's `--max-time` matches it. |
| `Upload:MaxActiveGrants` / `MaxActiveGrantsPerPrincipal` | `16` / `16` | Grants not yet terminal, process-wide and per principal. |
| `Upload:MaxConcurrentReceives` | `4` | Simultaneous admitted PUTs; one over the limit gets `429` and claims nothing. |
| `Upload:ReceiptRetentionSeconds` | `900` | How long a terminal outcome stays answerable by commit and status. |

**The principal.** A grant is bound to the verified Access identity —
`(issuer, sub)` for a user, `(issuer, common_name)` for a service token —
never email, `clientInfo` or a header. Access's loopback exemption supplies
NO principal, so an Access deployment's same-box caller cannot prepare; only
`Transfer:LocalOnly` mints the local one.

**The edge.** Everything under `/transfer` must reach the origin without an
Access login, so production needs ONE path-scoped Bypass application at
`/transfer` on the vault hostname. The origin owns the whole prefix: one
handler serves the two grant routes and answers 404 for every other path
there (including an encoded-slash escape such as `/transfer/..%2Fmcp`, which
the edge does not resolve). The MCP endpoint keeps its own Access policy and
origin assertion check either way. Enable the direction on the origin first
and add the Bypass second — `knapper verify` names which state it found.

**Audit.** Every download prepare is audited before the grant is returned
(`Op: download_prepare`, with `GrantId`, `Principal`, `AfterSha256` and
`ByteLength`; refusals for a resolved path carry the error code as
`Outcome`). A grant whose audit line cannot be written is withdrawn. Each
GET with a valid token adds a best-effort `Op: download_transfer` line with
the same `GrantId` and `Principal`: `Outcome` is `sent` (every byte handed to
the transport — only the client's hash check proves arrival), `aborted` (the
client went away mid-body), `DownloadAlreadyClaimed` or `DownloadExpired`.
Invalid-token probes are never audited. Uploads leave the same chain:
`upload_prepare` (`Detail` is the mode), `upload_transfer` (`ready` or the
refusal code), then the mutation's own `create`/`replace` lines — all carrying
the `GrantId` — or an `upload_commit` line for a `SecretDetected` refusal. No
content and no token ever reaches the audit trail.

### `Lint:*` — `vault_lint`'s baseline

| Key | Default | Meaning |
|---|---|---|
| `BaselinePath` | *(empty)* | Absolute path of the accepted lint baseline record, OUTSIDE the vault (e.g. `/var/lib/knapper/lint-baseline.json`). Set it for BOTH the server and the CLI. Empty = no baseline: `vault_lint` reports every finding and says so (`baselineCommit: null`). |

A baseline is a vault commit whose findings are the accepted backlog;
`vault_lint` then reports only findings ABSENT from it, re-linting that commit's
tree with the same engine (so a check added later judges both sides alike).
A finding's identity is `(check, path, subject)`, never its line, so moving
text does not re-report it; a moved or RENAMED note does re-report its
findings (the path is part of the identity). Counted, not a set: a second
identical broken link in a note that already had one is new. The baseline
holds only what git COMMITTED, while the live lint ignores `.gitignore`
(honoring it would let anything that can write `.gitignore` hide notes from
lint) — so a gitignored file's findings, and links it makes ambiguous, report
as new after every accept. `knapper lint --accept` lists such files.

- **`knapper lint --accept`** is the only thing that moves it: it runs
  `knapper commit`, lints HEAD, records it, and prints what it accepted. No
  run ever advances it — a monitor that absorbed its own findings would
  report each exactly once and forgive it after.
- The server reads the record on every call, so an accept takes effect
  without a restart.
- A record that exists but cannot be used (unparseable, or naming a commit
  the repository lacks) fails `vault_lint` loudly rather than reporting the
  backlog or nothing; `all=true` still answers, `knapper status` shows the
  record and `knapper doctor` checks it. Outside the vault is enforced at
  boot: the baseline decides what is silenced, so nothing lint reports on
  may be able to write it.

## Connecting clients

- **Claude Code (local dev)**: `claude mcp add --transport http knapper http://127.0.0.1:3535/`
- **Production** (per `ops/ct106-runbook.md`): all clients connect to
  `https://mcp.example.com/` through the Cloudflare tunnel; Access
  Managed OAuth handles claude.ai/Desktop/iOS, a service token handles
  Claude Code. The server's `initialize` response carries the routing
  instruction and trust model, so connected agents get the ground rules
  without per-surface prompt plumbing.
- **After a release that changes the tool surface**, connected clients keep
  their cached tool list until two caches clear: refresh the connector in
  claude.ai's connector settings, then fully quit and reopen Claude Code — a
  new session alone is not enough (observed 2026-11-08, runbook §6.6).
- **Transfer grants** need a shell with network reach to the server and
  `curl` 7.76+ plus `sha256sum` (or `shasum -a 256`). Chat-only clients
  cannot use them; a sandboxed shell may need its network policy opened.

## The tool surface

Nineteen tools, all responses structured content. List/search responses
wear the completeness envelope (`items`, `truncated`, `nextCursor`,
`scannedFiles`, `totalMatches`, `generationStart/End`,
`changedDuringQuery`); `truncated: false` means the scope was exhaustively
searched, and `totalMatches` is null rather than guessed.

Those fields are at the TOP level of every query response — one result
parser handles `vault_files`, `vault_search` and `vault_search_frontmatter`
alike. (Before 0.5.0 the frontmatter surface nested its envelope under an
`envelope` key; a client written against 0.4.0 or earlier needs that one
special case removed.) A surface with an extra field of its own adds it
beside the envelope, never around it — `unparseableFiles` is the worked
example.

Every tool publishes an `outputSchema` describing its result, and every
response conforms to the one it published — a property with a schema is
always present (null when it has no value); only properties the schema
marks optional are omitted. Both halves are pinned by tests, and
`knapper verify --url` re-checks the schema half against the deployed
manifest.

### Read / query

| Tool | Essentials |
|---|---|
| `vault_read` | `path`, optional `startLine`/`endLine` (1-based inclusive; end clamps, echoed back). Returns content + **whole-file** `sha256` — the mutation precondition — plus the generation span (freshness signal only). |
| `vault_batch_read` | `items: [{path, startLine?, endLine?}]`. Envelope with a batch-wide generation span; per-item results (each with its own span); one bad file never hides the rest. |
| `vault_stat` | Existence/type/size/mtime/encoding/lines/sha (streamed past the read cap — large attachments still hash) without the body; generation span included. |
| `vault_files` | `pathPrefix`, `glob`, `extensions`, `kind`, `mtimeAfter/Before`, `minSize/maxSize`, `includeSha`, paging. |
| `vault_search` | `pattern` (+`literal`), `caseMode` smart/sensitive/insensitive, `wholeWord`, `multiline`, `pathPrefixes` (max 64), `includeGlobs`/`excludeGlobs` (raw rg semantics, case-sensitive), `extensions` (sugar, case-INsensitive on both surfaces), `contextBefore/After`, `mode` matches/files/counts, paging. Every mode returns the same item shape — `path` always, plus `line`/`column`/`text` (+`contextBefore`/`contextAfter`) in matches mode and `count` in counts mode; fields a mode does not fill are omitted. |
| `vault_search_frontmatter` | `field`, `op` exists/equals/contains, `value`, `pathPrefix`. Response lists `unparseableFiles` — check it before trusting "no match". |
| `vault_lint` | `pathPrefix` or `paths` (named notes, max `Vault:MaxBatchItems`), `checks` (`unresolved_link`, `ambiguous_link`, `broken_anchor`, `table_pipe`, `table_needs_blank_line`), paging. Read-only link-graph checks, plus one structural one: a table with no blank line above its header row is absorbed into the paragraph — or the bullet — above it and renders as literal pipes (a table under a heading is fine and is not reported, nor is one inside a code fence or an indented code block). `pathPrefix` or `paths` scopes what is REPORTED (passing both is refused); the index is always whole-vault, since a link inside the scope can point anywhere. A path in `paths` that is missing is `[NotFound]`, and a directory or non-`.md` file `[InvalidArgument]`, never a clean result; an unreadable note is not linted and is named in `unexaminedFiles`. An empty list means the whole vault. Naming an archived note reports on it. Embeds are not checked. Response lists `unexaminedFiles` — unreadable notes are valid link targets but their headings are unknown, so anchor findings against them are suppressed. Findings are observations, not a work list. With a `Lint:BaselinePath` baseline accepted, only findings absent from it are returned — `baselineCommit` names it, `suppressedByBaseline` counts the backlog, `all: true` includes it; `baselineCommit: null` means nothing was suppressed. |
| `vault_backlinks` | `path` (a note or an attachment, extension included), `pathPrefix` (which notes are reported as sources), paging. Every `[[wikilink]]` and `![[embed]]` that points at the file, resolved by the same link graph as `vault_lint`, so links by alias, partial path or relative path are found and same-named notes elsewhere are not. Items carry `path`/`line`/`column`, `link` (exact text, usable as a `vault_edit` anchor), `fragment`, `isEmbed`, and `ambiguous` (the link matches several files and nothing settles which). Markdown-style links (`[text](note.md)`) are NOT covered. `[[#Heading]]` links within the file are left out; links to itself by name are listed. A missing path is `[NotFound]`, never an empty list. `totalMatches` is known on every page. Check `unexaminedFiles` before trusting "nothing links here". |

### Transfer grants

| Tool | Essentials |
|---|---|
| `vault_download_prepare` | `items: [{path, expectSha256?}]` (1–16). Per-item grants `{downloadId, downloadUrl, downloadToken, expiresAt, path, sha256, byteLength, fetch}` or a typed error. `fetch` is fixed shell text (no token in it) to run with `TOKEN URL SHA LEN DEST` set: it pipes the token to `curl` on stdin, writes a private temp file, and moves it into place only after `sha256sum -c` passes. A grant serves ONCE (`GET`, full body, `Range` ignored); failure means prepare again. Declared a WRITER although it writes no vault byte, so harnesses ask a human and `Mcp:ReadOnly` hides it. |
| `vault_upload_prepare` | `items: [{path, sourceSha256, byteLength, mode: create\|replace, expectSha256?}]` (1–16; duplicate destinations refused). Per-item grants `{uploadId, uploadUrl, uploadToken, expiresAt, path, sourceSha256, byteLength, mode, expectSha256, send}`. Destination state, parent, archive and size are checked here ADVISORILY and again at commit. `send` is fixed shell text (no token) to run with `TOKEN URL SRC` set; it PUTs the file with curl, which only stages it. Use `vault_edit` instead whenever you hold the file's current bytes. |
| `vault_upload_commit` | `uploadIds` (1–16). Each ready upload lands as an independent mutation, in path order, through `CreateBytes` or the conditional `ReplaceBytes` — after the same secret scan the git committer runs (`[SecretDetected]`, masked). The receipt's `newSha256` equals the source hash. Not ready: `[UploadNotReady]`, nothing consumed. A repeat returns the cached outcome without writing. |
| `vault_upload_status` | `uploadIds`. State (`issued`, `receiving`, `ready`, `committing`, `succeeded`, `failed`, `expired`, or `unknown`) and the terminal outcome. Never starts a write; the answer to an uncertain transfer. |

### Mutations (all conditional; no unconditional write exists)

| Tool | Essentials |
|---|---|
| `vault_edit` | `path`, `expectSha256`, `edits: [{old, new, count=1}]` (exact-count anchors, applied sequentially), `guards` (must exist before AND survive after). |
| `vault_append` | `path`, `expectSha256`, `text`. Same lock+hash discipline. |
| `vault_create` | `path`, `text`. Atomic no-clobber; parent must exist. |
| `vault_mkdir` | One directory level; parent must exist. Deliberate act. |
| `vault_move` | `sourcePath`, `destinationPath`, `expectSourceSha256`. Destination must be absent. |
| `vault_delete` | `path`, `expectSha256`. SOFT — to `.trash/`, structure preserved, collisions timestamped. |
| `vault_batch` | `items: [{kind: edit\|append\|create, …}]`. Everything validated under the locks before the first write; apply phase reports applied/failed/notAttempted per item (not cross-file atomic). |

**The agent write loop**: `vault_read` (fresh) → build edit against that
exact content → `vault_edit` with the returned `sha256`. On
`[PreconditionFailed]`, the file changed under you: re-read and rebuild —
never retry the old base. Every edit/append/create/move receipt, and each
`vault_batch` item, carries `warnings` — the configured conventions
(`Conventions:*`) the write broke; empty when none. The write has landed
either way; fix a warning with a follow-up edit.

## Error codes

Tool errors are structured MCP errors whose message leads with the code:
`[PreconditionFailed] precondition failed: Notes/x.md does not match the hash you sent…`

| Code | Meaning / agent action |
|---|---|
| `InvalidPath`, `PathOutsideVault`, `SymlinkRejected`, `BannedPath` | Bad path argument. Fix the path; ALL dot-entries (`.git`, `.obsidian`, `.trash`, `.env`, any hidden segment at any depth) are unaddressable — hidden means invisible on both surfaces. From `vault_delete` or `vault_move` these two can also mean the DESTINATION's directory chain is symlinked or resolves outside the vault (a human's doing — no tool can create one): nothing was moved or removed, and it needs a person, not a retry. |
| `NotFound` | Missing file, or missing parent for create/move. From a query, a path prefix that is missing or names a FILE — prefixes scope to directories; the message says how to target one file. |
| `AlreadyExists` | No-clobber create/move found the target present. |
| `PreconditionFailed` | Stale or mis-copied `expect_sha256`. Re-read, rebuild, retry with the new hash. The message echoes the hash you SENT, never the current one — the new hash comes from the re-read. |
| `AnchorMismatch` | An edit's `old` matched ≠ `count` times. File untouched. Re-read and re-anchor. |
| `GuardViolation` | Guard absent before, or wouldn't survive after. File untouched. |
| `NotUtf8` | Binary/non-UTF-8 file; text operations refuse it (`vault_stat` still works). |
| `VerifyFailed` | Post-write reopen/byte-compare failed — surface to the user; do not retry blindly. From `vault_move`/`vault_delete` it can also mean the destination did not survive the operation AND the source pathname was taken by another writer; the message names the hidden file holding the original content, which a human must place. |
| `LockTimeout` | Couldn't get the lock in time (long snapshot or contention). Retry later. |
| `MutationBlocked` | Conflict file or unhealthy sync. Report to the user; never work around it. |
| `PathArchived` | The path is in a `Vault:ArchivedPrefixes` subtree and the operation would change something already there. **TERMINAL — do not retry.** Creating and moving files INTO an archived prefix is allowed; editing, appending to, deleting, or moving one OUT is a human action, in Obsidian. |
| `InvalidArgument`, `InvalidCursor` | Malformed request; cursors only work with the query that made them. |
| `QueryTimeout` | Budget elapsed with zero progress — narrow the scope. |
| `TooLarge` | File exceeds the read cap; never silently truncated. |
| `TooLargeToSync` | The write would produce a file Obsidian Sync refuses to carry (`Sync__MaxFileBytes`). **TERMINAL — do not retry**, unlike `MutationBlocked`: nothing about the vault's state will change. Split the note. Measured post-transform, so a small insert into a note near the ceiling hits it. |
| `IoError` | Filesystem/OS failure (or rg/git missing). |
| `Internal` | Unexpected server error (a bug, not your request). Details are in the server log, never on the wire. |
| `QueryCancelled` | The request was cancelled at the transport before completion. |
| `DownloadDisabled`, `UploadDisabled` | The transfer direction is off on this deployment. **TERMINAL.** |
| `UploadNotPermitted`, `UploadReplacementDisabled` | No verified principal; or `replace` while `Upload:AllowReplace` is off — use `vault_edit`. **TERMINAL.** |
| `UploadNotFound`, `UploadNotReady`, `UploadExpired` | Unknown or another principal's ID (indistinguishable); bytes not arrived yet (nothing consumed — send, then commit); lifetime over (prepare again). |
| `UploadCapacityExceeded` | The transfer budget, a slot, or the receiver pool is full; nothing was claimed. Retry, or send in a later round. |
| `UploadInvalidToken`, `UploadAlreadyClaimed` | HTTP only (401 / 409). A 401 never burns a grant; a 409 means the one PUT already happened — call `vault_upload_status`. |
| `UploadSizeMismatch`, `UploadHashMismatch` | HTTP only (413/400, 400): the file changed since you hashed it. The grant is spent: re-hash and prepare again. |
| `UploadTransferTimeout`, `UploadTransferFailed` | The body missed the receive deadline, or the connection dropped. The grant is spent. |
| `SecretDetected` | The file as this write (`vault_create`, `vault_edit`, `vault_append`, `vault_batch`, `vault_upload_commit`) would leave it holds a credential-shaped string the git committer would refuse — one such file stops every vault commit. Nothing was written; one bad batch item fails the whole batch. **TERMINAL** for that content (and for an upload's grant); the message carries the line and the MASKED finding. Leave the secret out and record where it lives instead. The WHOLE file is judged, so a note that already held a match accepts only a write that leaves none; for that, or a false positive, tell the user. |
| `DownloadNotPermitted` | Outside `Download:AllowedPrefixes`, or no verified principal to bind a grant to. **TERMINAL** — the allowlist is operator configuration. |
| `DownloadCapacityExceeded` | The transfer byte budget or a grant slot is full right now; nothing was issued. Retry later or in a smaller round. |
| `DownloadInvalidToken`, `DownloadExpired`, `DownloadAlreadyClaimed` | HTTP only (`GET /transfer/downloads/{id}` → 401 / 410 / 409, body `{code, message}`). Prepare again. A 401 never burns a valid grant. |

## Health & monitoring

- `GET /health` — detailed (vault root, generation, conflict file names,
  sync age, rg version, audit path). Loopback-only by default.
- `GET /up` — booleans only, for the external monitor. Same status codes as
  `/health` (200 ok / 503 degraded). Degrades on: vault unreachable, sync
  unhealthy, ripgrep missing, audit unwritable, conflict files present, or a
  vault walk that could not COMPLETE (unreadable directory, or the scan's
  wall-clock budget expiring).
- **A stale sync heartbeat alone takes `/up` to 503.** `/up`'s `sync.ok` *is*
  the sync gate's own answer, so the instant mutations start being refused
  `[MutationBlocked]` for a heartbeat older than `Sync:MaxAgeSeconds`, `/up`
  degrades — there is no window in which writes are blocked and the monitor is
  silent. That is the property worth having, and it means every fail-closed
  outage past the budget pages whoever owns `MAILTO`. A blip shorter than the
  budget produces no alert at all (the heartbeat never goes stale), and a
  sustained one mails once, then at most once per `RENOTIFY_SECONDS`, then once
  on recovery. Note the converse does not hold: `sync.ok` true does not mean
  every write will succeed — see `sync.mutationsAllowed` below.
- **Oversized files are the one warning that rides inside a 200.** Nothing is
  blocked by a file Sync will not carry, so the monitor reads
  `.oversized.ok` from the body rather than the status code. A scan that could
  not complete is the other case and *does* degrade — the two are distinct on
  the wire: files found is `200` + `oversized.ok: false`; could-not-tell is
  `503`, and `/health` names which walk failed (`oversized.scanned`,
  `vault.conflictScanComplete`) and why (`oversized.scanError`,
  `vault.conflictScanError`, prefixed `io:` or `timeout:` — a timeout means
  the vault outgrew `OversizedFiles.DefaultBudget` and will not fix itself).
  Both also log a warning. `knapper doctor` prints the reason too. Every `/up`
  boolean means "probed, and fine"; an unknown is never a true.
- The monitor keys check 1 on the status code and check **1b** on
  `.oversized.ok`, guarded on `HTTP 200` — so stranded files alert as
  "vault contains file(s) Sync will NOT carry", a failed scan alerts as check
  1, and neither is silent. Alert *frequency* is the cadence layer's job, not
  the status code's: one mail per failure-set change, a reminder at most once
  per `RENOTIFY_SECONDS`, one on recovery.
- `sync.mutationsAllowed` on `/health` is the **sync gate only**. It is true
  while a note with an unresolved conflict sibling is still refused
  `[MutationBlocked]` — that gate is per-file and reports under
  `vault.conflictFiles`. Read both before concluding writes are unblocked.
- `vault.generation` is **per-process** and restarts at zero with the service.
  It answers "did the vault move during this query"; comparing it across a
  restart is meaningless.
- **`metrics.json` lags, and its counters are per-process.** Routine counter
  updates are written at most once per 10 s (`KnapperMetrics.FlushInterval`);
  only an audit-append failure flushes synchronously, because that is the one
  signal that must survive an immediate crash. So a read taken straight after a
  burst of activity reports a number that is *stale, not wrong-shaped* — during
  a 97-writer race here it said 2 stale rejections against 96 real ones, with
  `flushedAt` frozen, and corrected itself on the next tool call. Anything
  asserting on these counters (a test harness, a CI check) must either wait out
  the interval or make one more call and re-read; the monitor is unaffected
  because it computes rates as deltas on its own cadence. And the counters
  reset with the process, so a before/after diff is only meaningful **within
  one `startedAt`** — check that field before subtracting, exactly as
  `knapper-monitor.sh` does, or a routine upgrade in the middle silently turns
  the baseline into the previous process's final flush.
- `knapper status` / `knapper doctor` — one-screen summary / checks with
  exit codes for scripting. `status` exits non-zero on conflict files AND on
  a conflict walk that could not complete, which it prints as
  `conflicts: UNKNOWN — …` rather than `none`: the walk is bounded like
  every other, and "could not tell" is not "clean".
- `knapper version` — the build identity of that binary, alone on stdout:
  `0.2.0+g1f5ff1c`, or `0.2.0+g1f5ff1c.dirty` when built from a tree with
  uncommitted changes. The same string `/health`, `/up` and
  `initialize.serverInfo.version` report, so comparing the deployed service
  against the CLI on the box is a real check. Releases are cut with
  `ops/release.sh` (see `docs/extending.md`).
- `knapper verify --url <url>` — checks a DEPLOYED server from the outside,
  as a real MCP client over the same transport agents use. **Read-only, and
  it must stay that way**: it is pointed at the production vault, where a
  stray write syncs to the user's devices. Checks `tools/list` against the
  locked 19 names (a partially-registered surface answers without
  complaint), the routing instruction, scan evidence on a no-match search
  (the live ripgrep-15 check), the completeness envelope, whole-file SHAs,
  and a typed `[NotFound]` from the mutation surface. The tool line reports
  the count it saw (`ok tools/list is EXACTLY the locked surface (19 tools)`)
  — the set comparison is the stronger check, but a deployment checklist that
  asks for a number should not have to go get it from a second call. Through a tunnel it
  also checks the ingress contract: unauthenticated callers refused,
  `/health` unreachable from outside, `/up` disclosing booleans only, and the
  monitoring token refused at the vault surface. On every URL it also probes
  the `/transfer` prefix with no credential (an unknown download grant, an
  empty upload PUT, and an encoded-slash escape) and passes only on a NAMED
  answer: the origin's 401 `DownloadInvalidToken`/`UploadInvalidToken` (that
  direction on), its 404 `DownloadDisabled`/`UploadDisabled` (off), its 404
  `NotFound` for the escape, or — tunnelled — an Access refusal at the edge
  (no Bypass yet — recognized only as a redirect to Access's login path or a
  401 carrying the RFC 9728 pointer; any other 3xx or a flat 401/403 FAILS).
  Against a loopback URL
  those ingress checks print `skip` — the same-box exemption is the thing
  they would be testing; `--expect-access` says an Access edge fronts this
  URL regardless of its shape, and turns the skips back into checks that
  must pass. Exit 0 = all passed.

  **The ingress checks name the status they saw**, because a refusal has two
  legitimate shapes and reading "refused" alone hides which. An Access
  application carrying an identity policy sends an unauthenticated caller to
  log in — `302` to `YOURTEAM.cloudflareaccess.com/cdn-cgi/access/login/…`,
  which then answers `200 text/html`. A Service-Auth-only application (the
  `/up` app) has nobody to log in and refuses flat with `403`. Both are
  refusals decided at the edge, with the origin never consulted. `verify`
  never follows redirects: a followed 302 arrives as the login page's `200`
  and reads exactly like the vault surface answering. Likewise `/health`
  reports `404 from the origin` (the request passed Access and the
  loopback-only filter turned it away — the stronger result) or a refusal at
  the edge (the origin was never asked); both are correct, and the runbook's
  older flat "404 from outside" was only ever the credentialed case.

  It also always checks that `/up` and the MCP endpoint report the SAME
  build — one URL reaching two processes (a stale unit still bound to the
  port) is otherwise invisible, and every other green check would be
  describing whichever one answered.

  Credentials come from the environment, and putting them there must not
  itself write them to disk: `VAR=… knapper verify …` is the command line as
  far as shell history is concerned. Use a mode-600 env file of `export`
  lines, sourced in a subshell so the tokens do not outlive the command:

  ```sh
  ( . /root/.knapper-verify.env
    knapper verify --url https://mcp.example.com/ )
  ```

  A run through an edge (a non-loopback URL, or `--expect-access`) without
  the owner token is refused before any request, and so is half of either
  credential pair: a line missing its `export` leaves the value in the shell
  and out of `verify`, and the bare probes that followed used to fail exactly
  as if Access had refused a valid token.

  Every run prints the CLI's OWN build in its header
  (`verifying … · knapper CLI 0.5.1+gabc0dbf`) and a tally above the verdict
  (`15 ok, 0 failed, 1 skipped`), and warns outright when the CLI is an older
  release than the service. All three exist because everything else `verify`
  prints describes the far end: a stale CLI runs whatever check list *it*
  shipped with, and reports "all checks passed" over a shorter one without
  anything looking wrong — including when `--expect-version` was passed and
  matched, since a check that is absent cannot fail.

  `--expect-version X.Y.Z` adds the post-upgrade check: **is the service
  running the build that was just installed?** A restart onto the old binary
  passes every other check here, because the old build satisfies the same
  contract. A bare `X.Y.Z` matches any build of that release except a
  `.dirty` one; pass the full `X.Y.Z+g<ref>` to demand one exact build.
  `--expect-this-version` uses the version of the `knapper` binary being run,
  so invoking the CLI out of the freshly-unpacked tarball needs nothing typed
  by hand (runbook §10.3) — and only there: from any other copy it is
  asserting that copy is current, so a mismatch is reported with both sides
  named, and an older CLI is called out as the likely fault instead of
  sending you to restart a healthy service.
- The audit log (`Vault:AuditLogPath`) is JSONL, one entry per mutation
  attempt including rejections: timestamp, client, request id, op, path,
  outcome, before/after SHA. `knapper audit-tail 50` shows the recent end.

### Logs

The server writes **no log file**. It logs structured JSON to stdout and
systemd routes that to journald, which owns rotation, size caps and
retention (`SystemMaxUse` etc., configured in runbook §3b). Under
`ProtectSystem=strict` the service could not write `/var/log` even if it
wanted to. The audit log above is a separate, deliberate artifact — it is
the mutation record, not the diagnostic trail.

This matters for support: several tool errors deliberately withhold detail
from the client (`[Internal] unexpected server error — see server logs`,
`filesystem failure — … details in the server log`), so the journal is the
other half of those messages.

Because the records are JSON, the fields each call already logs are
queryable rather than greppable — placeholders land under `State`:

```sh
journalctl -u knapper -o cat | jq -r 'select(.LogLevel=="Error") | .Message'
journalctl -u knapper -o cat | jq -r 'select(.State.Tool=="edit_note") | .State.Outcome'
journalctl -u knapper --since -1h -p warning     # warnings and worse
journalctl -t knapper --boot=-1                  # the boot before this one
```

A tool call logs `Tool`, `Outcome`, `ElapsedMs`, `ResponseChars`, `Client` and
`ClientApp`. `ResponseChars` is the length of the text block the client
received, never its content, and is null for a failed call. The ASP.NET
trace identifier rides in a log scope and also appears in the audit entry,
which is what lets one request be followed across both.
