<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/icon/knapper-icon-dark.svg">
    <img src="assets/icon/knapper-icon-light.svg" alt="" height="40" align="top">
  </picture>
  Knapper
</h1>

*A [knapper](https://en.wikipedia.org/wiki/Knapping) shapes obsidian into
tools. This one shapes an Obsidian vault into tools for AI agents.*

Knapper is an always-on MCP server that acts as the single authoritative
read/write interface to an Obsidian vault for AI agents (Claude web/desktop/
mobile, Claude Code, and future automation). Humans keep editing through
normal Obsidian apps + Obsidian Sync; agents go only through this service —
which turns a distributed agent-concurrency problem into one server-side
transaction problem.

Design pillars (see `obsidian-mcp-implementation-brief.md` for the full
contract):

- **Conditional writes only.** Every mutation requires the file's current
  SHA-256 and runs under a cross-process advisory lock: fresh read → hash
  check → anchored edits → guard validation → atomic same-directory commit →
  reopen and byte-compare. No last-write-wins tool exists to expose.
- **A real query surface**, not a search box: constrained ripgrep semantics
  (structured args, never a shell), explicit completeness envelopes
  (`truncated` + cursor — "no match" means the scope was exhaustively
  searched), and a vault generation counter.
- **Fail closed.** Sync conflict files block mutations until a human
  reconciles; unhealthy sync blocks writes; there is no local-filesystem
  fallback for agents.
- **Byte-exact file transfer** without bytes through the model: an
  authenticated MCP call issues a single-use grant, plain `curl` from the
  agent's shell moves the file, and an upload lands only through the same
  conditional write — after the git committer's own secret scan. Both
  directions are off by default.
- **Ingress** via Cloudflare Tunnel + Cloudflare Access (origin-validated),
  never a LAN port: the default bind is loopback, and a non-loopback bind
  with Access off refuses startup. The one exception is the `/transfer` prefix, where the
  grant token is the credential and the origin owns every path.

## Layout

| Path | What |
|---|---|
| `src/Knapper.Core` | Safety primitives (path containment, SHA-256 preconditions, atomic commits, cross-process flock locks), the query layer (ripgrep search, file listing, reads/stat, frontmatter queries, generation counter), and the transaction layer (anchored edits, append, no-clobber create, move, soft delete, batch, byte-exact create and conditional replace — with conflict/sync gates, a write-ahead JSONL audit log, and a durable metrics snapshot for the external monitor), and transfer grants (download snapshots, upload staging, one shared memory budget) |
| `src/Knapper.Mcp` | ASP.NET Core MCP server: 19 locked tools over Streamable HTTP, Cloudflare Access origin validation (loopback exemption requires loopback peer AND Host, and covers health checks only, not the MCP endpoint), DNS-rebinding guard, `/health` (loopback, detailed) + `/up` (monitor, booleans only), and the `/transfer` prefix (grant-authenticated download GET and upload PUT) |
| `src/Knapper.Cli` | `knapper` admin binary: `git-init` / `commit` (vault-wide lock + staged secret scan + monitor freshness stamp) / `status` / `doctor` / `audit-tail` / `verify --url` (read-only checks against a DEPLOYED server, including the ingress contract through the tunnel) |
| `ops/` | systemd units (MCP, obsidian-headless sync, heartbeat + commit timers), the Proxmox-host monitor kit (`ops/monitor/`: silent-on-success alerting over `/up` + commit-stamp age + metrics deltas), self-verifying publish script, guided deploy harness (`ops/deploy.sh`, site values in an untracked config), CT 106 deployment runbook |
| `tools/Knapper.LockProbe` | child-process probe for genuine two-process lock tests |
| `tools/Knapper.MutationProbe` | child-process probe for two-process stale-edit / simultaneous-create races |
| `tools/dev-vault.sh` | generates a synthetic Obsidian-shaped vault (plus `env.sh`) for running a dev server by hand; `--hazards` adds the fail-closed cases |
| `tests/` | three tiers: `Knapper.Core.Tests` (semantics, including real multi-process lock and mutation races), `Knapper.Mcp.Tests` (the wire envelope in-process, including the Cloudflare Access topology), and `Knapper.AcceptanceTests` (the brief §13 black box: REAL server processes spawned over real HTTP — two-process transport races, fault injection, ripgrep-oracle equivalence) |

## Build

```sh
dotnet build Knapper.slnx
dotnet test Knapper.slnx                    # all three tiers, incl. black-box acceptance
dotnet test tests/Knapper.AcceptanceTests   # just the real-process acceptance tier
```

Requires .NET 11 SDK, plus `ripgrep` and `git` on PATH. Linux/macOS only —
the locking and atomic-commit semantics are POSIX by design.

## Status

Code-complete through the brief's §13 definition of done as far as a repo
can take it: five review rounds are closed (implementation → remediation →
pre-deployment → security → independent verification), every finding fixed,
refuted, or recorded as a deliberate non-fix; the black-box acceptance tier
(real server processes, real HTTP, two-process races, fault injection)
passes; and transcript mining of real local sessions validated the
client-fit half of the contract. The full per-finding review record lives
in git history (the review documents and their dated remediation banners
were committed before being retired — search the log for "review"). Open
decisions and deliberately-closed questions are consolidated in
[docs/extending.md](docs/extending.md). It runs in production on CT 106;
the acceptance sequence for a new deployment — the §8b behavioral smoke
test, tunnel fail-closed checks, alert-path exercises, backup acceptance,
and explicit sign-off — is
[ops/ct106-runbook.md](ops/ct106-runbook.md) §§8b–9. This paragraph
intentionally stays vague enough not to rot — trust those, not this.

## Docs

| Doc | What |
|---|---|
| [docs/architecture.md](docs/architecture.md) | Project structure, the query + transaction layers, locking model, gates, security model |
| [docs/usage.md](docs/usage.md) | Running/configuring, connecting clients, the 19-tool reference, error codes, monitoring |
| [docs/extending.md](docs/extending.md) | Adding tools/queries/mutations without breaking the contracts; test + build conventions |
| [docs/cloud-development.md](docs/cloud-development.md) | Developing from Claude Code cloud sessions: the environment setup script, how to verify a new environment, what stays local |
| [docs/call-economics.md](docs/call-economics.md) | Why vault work feels slow when the server answers in ~12ms, why call COUNT is the only lever an agent has, and the dated baseline to measure against (`ops/call-economics.sh`) |
| [ops/ct106-runbook.md](ops/ct106-runbook.md) | Production deployment on the Proxmox LXC |
| [CLAUDE.md](CLAUDE.md) (= [AGENTS.md](AGENTS.md)) | The silent invariants — what a change must not break even though nothing would fail loudly. Two byte-identical files, one per agent convention (not a symlink — some tooling refuses those); edit `CLAUDE.md` then `cp CLAUDE.md AGENTS.md`. CI aborts on drift |

## License

Licensed under the [Apache License, Version 2.0](LICENSE). Copyright 2026
Daniel Delaney; see [NOTICE](NOTICE). The licence grants no rights to the
Knapper name or logo (Apache-2.0 §6).
