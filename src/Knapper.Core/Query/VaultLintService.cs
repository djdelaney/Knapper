using Knapper.Core.Generation;
using Knapper.Core.Git;
using Knapper.Core.Options;
using Knapper.Core.Vault;

namespace Knapper.Core.Query;

/// <summary>
/// Read-only consistency checks over the vault's link graph
/// (docs/proposals/vault-lint.md). Slice one: the four checks that share one
/// parser, which is every finding the 2026-08-30 measurement of Helios turned
/// up — 27 unresolved links, 18 stale heading fragments, 22 table rows broken
/// by an unescaped pipe, 1 ambiguous link. The per-file structural checks the
/// proposal also tiers as "structural" (fence balance, frontmatter, empty
/// file) found nothing on that vault and are deliberately absent.
///
/// <c>table_needs_blank_line</c> (added 2026-09-01) is the first structural
/// check, and it earned its place the same way: measured, not reasoned about.
/// A table whose header row has no blank line above it is absorbed into the
/// paragraph above and renders as literal pipes — the whole Budget table of
/// 'Projects/Garden Shed/Shed Plan.md', which is what put this
/// check here. A whole-vault sweep on that date found 12 tables preceded by a
/// non-blank line, and all 12 were then looked at in Obsidian: 9 sit under a
/// heading and render correctly, and 3 do not render at all — that one, plus
/// two nested inside bullets in 'Projects/Workshop/Workshop Roadmap.md', which is
/// what widened the rule from "a paragraph absorbs a table" to "so does a
/// bullet, at any indent". It stays in the link
/// service, and in the link parser, because it is a verdict about the SAME
/// table scan table_pipe reads — split across two parsers, one would report a
/// phantom column inside a block the other knows is not a table.
///
/// Findings are OBSERVATIONS (§7) — nothing in this service can write, and a
/// cluster of related findings usually means a decision about intent rather
/// than an edit.
///
/// <para><b>The baseline (§5).</b> When the operator has accepted one
/// (<c>knapper lint --accept</c>), a run reports only findings ABSENT from
/// it: <c>findings(working tree) − findings(baseline commit)</c>. Both sides
/// are COMPUTED by the same engine — the baseline is re-linted from its git
/// tree, never stored as a findings list — so a check added or corrected in
/// a later release judges the backlog and the working tree alike, instead of
/// reporting its whole first run as new. Two rules keep it honest, and both
/// fail silently if broken. A finding's identity is <c>(check, path,
/// subject)</c>, NEVER its line: a paragraph inserted above a finding moves
/// it, and a line-keyed diff would call every finding below the edit new. And
/// nothing here ever advances the baseline: a run that absorbed its own
/// findings would report each one exactly once and forgive it forever after —
/// a monitor that forgives everything the first time it is not acted on.</para>
/// </summary>
public sealed class VaultLintService(
    VaultPathResolver resolver,
    VaultFileLister lister,
    VaultReadService reader,
    VaultGenerationCounter generation,
    VaultOptions options,
    ArchivedPrefixes archived,
    LintBaselineStore? baselines = null)
{
    private readonly LintBaselineStore _baselines = baselines ?? LintBaselineStore.None;

    /// <summary>
    /// The last baseline computed, keyed by its commit. A commit is immutable,
    /// so this can never go stale — only be replaced when the operator accepts
    /// a different one. Only a COMPLETE computation is stored: a failed or
    /// timed-out one leaves nothing behind to be mistaken for an answer.
    /// </summary>
    private volatile BaselineSnapshot? _baselineCache;

    /// <summary>
    /// Single-flight for the baseline computation: concurrent cold callers
    /// wait for ONE whole-tree lint instead of each spawning its own
    /// `cat-file --batch` over the vault. A waiter still honors its own
    /// cancellation token.
    /// </summary>
    private readonly SemaphoreSlim _baselineGate = new(1, 1);

    /// <summary>
    /// Reads committed trees for the baseline. Internal so tests can point it
    /// at a stand-in git. Bounded by the QUERY budget, not the committer's:
    /// these calls answer a tool request, and a git that hangs here must cost
    /// the caller one typed error, not two minutes.
    /// </summary>
    internal GitTreeReader Git { get; } = new(resolver.Root) { TimeoutMs = options.QueryTimeoutMs };

    public LintResult Lint(LintQuery query, CancellationToken ct = default)
    {
        var checks = ResolveChecks(query.Checks);
        var named = ResolvePaths(query);
        var generationStart = generation.Current;

        // Read before the fingerprint, because the baseline is part of what
        // the query MEANS: a cursor from before an accept pages through a
        // different finding set, and resuming it would omit or repeat
        // records. all=true never reads it, so a broken baseline cannot stop
        // the one call its error message recommends.
        var baseline = query.All ? null : _baselines.Read();
        var fingerprint = QueryCursor.Fingerprint(
            "lint", query.PathPrefix, named, string.Join(',', checks.Order(StringComparer.Ordinal)),
            query.All ? "all" : baseline?.Commit ?? "no-baseline");
        var cursor = query.Cursor is null
            ? null
            : ((string, int, int, string)?)QueryCursor.DecodeKeyed(query.Cursor, fingerprint);
        var pageSize = Math.Clamp(query.MaxResults ?? options.MaxResultsPerPage, 1, options.MaxResultsPerPage);
        var deadline = Environment.TickCount64 + options.QueryTimeoutMs;

        // The scoped walk runs first because it is what validates PathPrefix
        // (VaultFileLister owns that check; a second spelling of it here is
        // how two path gates drift apart).
        // Archived notes drop out of REPORTING only. The index below stays
        // whole-vault, exactly as it does for PathPrefix and for the same
        // reason: a link inside the scope can point anywhere, and an archived
        // note is a perfectly valid link TARGET. Excluding them from the index
        // too would turn every link into the archive into a false
        // unresolved_link — the check reporting damage that is not there.
        //
        // Named notes are the scope exactly: naming one in an archive reaches
        // it, and nothing was skipped, so no exclusion is declared.
        var excluded = named is null ? archived.ExcludedFor(query.PathPrefix) : ArchivedPrefixes.None;
        var scoped = named ?? [.. lister.CollectFilesSorted(
            query.PathPrefix, rel => LinkGraph.IsMarkdown(rel) && !excluded.Covers(rel), ct)
            .Select(f => f.Relative)];
        var index = LinkGraph.Build(
            LinkGraph.WorkingTree(resolver, lister, reader, ct), "the link index", deadline, options.QueryTimeoutMs, ct);
        // Refused, never skipped: "no findings" about a misspelled path would
        // read as a clean note.
        var missing = named?.Where(p => !index.Contains(p)).ToList();
        if (missing is { Count: > 0 })
        {
            throw new KnapperException(VaultErrorCode.NotFound,
                $"no such note: {string.Join(", ", missing)} — nothing was linted");
        }
        var findings = FindingsOver(index, scoped, checks, ct);

        var suppressed = 0;
        if (baseline is not null)
        {
            var accepted = BaselineFor(baseline.Commit, ct).Counts;
            var total = findings.Count;
            findings = NewSince(findings, accepted);
            suppressed = total - findings.Count;
        }

        // Truncation is decided against what REMAINS after the cursor, not
        // against the total: a final page that exactly fills the page size
        // would otherwise claim truncated=true and hand out a cursor for an
        // empty page — an over-claim in the one field the completeness
        // contract makes a strong promise about.
        var remaining = cursor is null
            ? findings
            : [.. findings.Where(f =>
                QueryCursor.ComparePosition((f.Path, f.Line, f.Column, f.Check), cursor.Value) > 0)];
        var truncated = remaining.Count > pageSize;
        var page = truncated ? remaining[..pageSize] : remaining;
        var generationEnd = generation.Current;
        return new LintResult(
            page,
            truncated,
            truncated
                ? QueryCursor.Encode(fingerprint, page[^1].Path, page[^1].Line, page[^1].Column, page[^1].Check)
                : null,
            index.ScannedFiles,
            page.Count,
            // The whole graph is built before any finding is emitted, so the
            // total is known even mid-pagination (as in VaultFileLister).
            findings.Count,
            generationStart,
            generationEnd,
            generationEnd != generationStart,
            index.Unexamined,
            excluded.Prefixes,
            baseline?.Commit,
            baseline?.AcceptedAt,
            suppressed);
    }

    /// <summary>
    /// Record HEAD as the accepted baseline — the operator's act, never a
    /// run's. The whole tree is linted BEFORE anything is written, so a
    /// baseline that could not be computed is never recorded, and what is
    /// being accepted is stated back.
    /// </summary>
    public LintAcceptance Accept(DateTimeOffset acceptedAt, CancellationToken ct = default)
    {
        if (!_baselines.Configured)
        {
            throw new KnapperException(VaultErrorCode.InvalidArgument,
                "Lint:BaselinePath is not configured — set it (outside the vault) before accepting a baseline");
        }
        LintBaseline? previous;
        try
        {
            previous = _baselines.Read();
        }
        catch (KnapperException)
        {
            previous = null; // an unusable record is exactly what an accept repairs
        }
        var head = Git.ResolveHead();
        var snapshot = BaselineFor(head, ct);
        _baselines.Write(new LintBaseline(head, acceptedAt));

        // The baseline sees git's file set; the live lint sees the lister's,
        // which .gitignore does not filter. Whatever the commit lacks can
        // never be accepted, so say which files those are.
        var committed = Git.ListFiles(head).Select(e => e.Path).ToHashSet(StringComparer.Ordinal);
        var notInCommit = lister.CollectFilesSorted(null, static _ => true, ct)
            .Select(f => f.Relative)
            .Where(relative => !committed.Contains(relative))
            .ToList();
        return new LintAcceptance(
            head, previous?.Commit, snapshot.Total, snapshot.ByCheck, snapshot.Unexamined, notInCommit);
    }

    /// <summary>
    /// Compute the accepted baseline's snapshot ahead of the first call that
    /// needs it, so a restarted server does not charge the whole-tree lint to
    /// an agent's request (up to twice the query budget). No record: nothing
    /// to do. A failure caches nothing, so the next call simply retries.
    /// </summary>
    public void WarmBaseline(CancellationToken ct = default)
    {
        if (_baselines.Read() is { } baseline)
            BaselineFor(baseline.Commit, ct);
    }

    /// <summary>
    /// Keep every finding whose key occurs MORE often now than at the
    /// baseline. Counted, not a set: a second identical broken link added to
    /// a note that already had one is a new finding, and a set would hide it
    /// behind the first. When a key's count has grown, ALL its occurrences
    /// are reported — which of several identical ones is the new one is not
    /// knowable from content, and naming only some would be a guess.
    /// </summary>
    private static List<LintFinding> NewSince(List<LintFinding> findings, IReadOnlyDictionary<FindingKey, int> accepted)
    {
        var now = CountKeys(findings);
        return [.. findings.Where(f =>
        {
            var key = FindingKey.Of(f);
            return now[key] > accepted.GetValueOrDefault(key);
        })];
    }

    /// <summary>How often each finding identity occurs — the ONE count both sides of the diff use.</summary>
    private static Dictionary<FindingKey, int> CountKeys(IEnumerable<LintFinding> findings)
    {
        var counts = new Dictionary<FindingKey, int>();
        foreach (var f in findings)
        {
            var key = FindingKey.Of(f);
            counts[key] = counts.GetValueOrDefault(key) + 1;
        }
        return counts;
    }

    private BaselineSnapshot BaselineFor(string commit, CancellationToken ct)
    {
        if (_baselineCache is { } cached && cached.Commit == commit)
            return cached;

        _baselineGate.Wait(ct);
        try
        {
            // Whoever held the gate may have just computed this very commit.
            if (_baselineCache is { } computed && computed.Commit == commit)
                return computed;
            var snapshot = ComputeBaseline(commit, ct);
            _baselineCache = snapshot;
            return snapshot;
        }
        finally
        {
            _baselineGate.Release();
        }
    }

    private BaselineSnapshot ComputeBaseline(string commit, CancellationToken ct)
    {
        if (!Git.RepoExists)
        {
            throw new KnapperException(VaultErrorCode.IoError,
                $"the lint baseline names commit {commit}, but the vault is not a git repository. Re-accept a " +
                "baseline with `knapper lint --accept`, or pass all=true to see every finding without it");
        }
        if (!Git.CommitExists(commit))
        {
            throw new KnapperException(VaultErrorCode.IoError,
                $"the lint baseline names commit {commit}, which is not in the vault repository. Re-accept a " +
                "baseline with `knapper lint --accept`, or pass all=true to see every finding without it");
        }

        // Its OWN budget, not the remainder of the caller's: the first call
        // after an accept pays for linting the baseline tree once, and a
        // shared budget that timed out every time would never populate the
        // cache that makes every later call cheap.
        var deadline = Environment.TickCount64 + options.QueryTimeoutMs;
        var entries = Git.ListFiles(commit);
        entries.Sort(static (a, b) => QueryCursor.ComparePathUtf8(a.Path, b.Path));
        using var blobs = Git.OpenBlobs(deadline);
        var index = LinkGraph.Build(
            CommittedTree(entries, blobs), "the baseline's link index", deadline, options.QueryTimeoutMs, ct);
        // Every note, every check: the snapshot is shared by all later
        // queries whatever their scope or check list, and a key carries its
        // own path and check, so a narrower query simply looks up fewer.
        var findings = FindingsOver(
            index, entries.Select(e => e.Path).Where(LinkGraph.IsMarkdown), [.. LintChecks.All], ct);

        return new BaselineSnapshot(
            commit,
            CountKeys(findings),
            findings.Count,
            findings.GroupBy(f => f.Check, StringComparer.Ordinal)
                .ToDictionary(g => g.Key, g => g.Count(), StringComparer.Ordinal),
            index.Unexamined);
    }

    /// <summary>
    /// Every finding in <paramref name="reported"/> (sorted, UTF-8 order),
    /// against a whole-tree <paramref name="index"/>.
    /// </summary>
    private static List<LintFinding> FindingsOver(
        LinkGraph index, IEnumerable<string> reported, HashSet<string> checks, CancellationToken ct)
    {
        var findings = new List<LintFinding>();
        var perFile = new List<LintFinding>();
        foreach (var relative in reported)
        {
            ct.ThrowIfCancellationRequested();
            if (!index.Shapes.TryGetValue(relative, out var shape))
                continue; // unreadable: already reported in UnexaminedFiles
            perFile.Clear();
            foreach (var link in shape.Links)
                Check(index, relative, link, checks, perFile);
            if (checks.Contains(LintChecks.TableNeedsBlankLine))
            {
                foreach (var table in shape.AbsorbedTables)
                {
                    perFile.Add(new LintFinding(
                        LintChecks.TableNeedsBlankLine, relative, table.Header, table.Line, table.Column,
                        "no blank line above this table, so Obsidian absorbs it into the paragraph above and " +
                        "renders every row as literal text; insert a blank line before the header row"));
                }
            }
            // Links come out in document order and tables in their own, so
            // the two have to be merged rather than appended: the page cursor
            // is a POSITION, and a finding sitting behind an earlier one it
            // was emitted after would be skipped on the next page.
            //
            // The check name is part of the sort for a sharper reason: one
            // wikilink can be BOTH an unescaped pipe in a table row and an
            // unresolved target, so a position is not unique here and the
            // cursor carries the name to break the tie. Sort and cursor read
            // the same key, in the same order, or the tie-break omits instead
            // of fixing.
            findings.AddRange(perFile
                .OrderBy(f => f.Line)
                .ThenBy(f => f.Column)
                .ThenBy(f => f.Check, StringComparer.Ordinal));
        }
        return findings;
    }

    private static void Check(
        LinkGraph index, string from, WikiLink.Ref link, HashSet<string> checks, List<LintFinding> findings)
    {
        // A table cell breaks whether or not the link resolves, and whether
        // or not it is an embed — the pipe is read by the TABLE parser before
        // anything looks at the link.
        if (link.InTableRow && link.HasUnescapedPipe && checks.Contains(LintChecks.TablePipe))
        {
            findings.Add(new LintFinding(
                LintChecks.TablePipe, from, link.Raw, link.Line, link.Column,
                "an unescaped '|' inside this wikilink opens a phantom table column; write it as '\\|'"));
        }

        // Embeds are excluded from resolution, and not only for §8's reason
        // that an attachment is not a missing note: §11's size ceiling is
        // symmetric, so an attachment over the Sync limit never reaches this
        // replica at all. Reporting those as unresolved would turn a known
        // blind spot into a stream of confident false findings.
        if (link.IsEmbed)
            return;

        var subject = link.Fragment is null
            ? link.Target
            : $"{link.Target}#{(link.FragmentIsBlockId ? "^" : "")}{link.Fragment}";

        var targets = index.TargetsOf(link, from);
        if (targets.Count == 0)
        {
            if (checks.Contains(LintChecks.UnresolvedLink))
            {
                findings.Add(new LintFinding(
                    LintChecks.UnresolvedLink, from, subject, link.Line, link.Column,
                    $"no vault file matches '{link.Target}'"));
            }
            return;
        }
        if (targets.Count > 1)
        {
            if (checks.Contains(LintChecks.AmbiguousLink))
            {
                findings.Add(new LintFinding(
                    LintChecks.AmbiguousLink, from, subject, link.Line, link.Column,
                    $"'{link.Target}' matches {targets.Count} files ({string.Join(", ", targets)}) — " +
                    "Obsidian silently picks one; use a full path"));
            }
            return; // which file the anchor belongs to is exactly what is undecided
        }

        if (link.Fragment is null || !checks.Contains(LintChecks.BrokenAnchor))
            return;
        var target = targets[0];
        // The file exists but its text could not be read, so its headings are
        // UNKNOWN. Reporting a broken anchor here would be a guess, and the
        // file is named in UnexaminedFiles so the silence is accounted for.
        if (!index.Shapes.TryGetValue(target, out var targetShape))
            return;

        var found = link.FragmentIsBlockId
            ? targetShape.BlockIds.Contains(link.Fragment, StringComparer.Ordinal)
            : targetShape.Headings.Contains(WikiLink.NormalizeHeading(link.Fragment), StringComparer.Ordinal);
        if (!found)
        {
            findings.Add(new LintFinding(
                LintChecks.BrokenAnchor, from, subject, link.Line, link.Column,
                link.FragmentIsBlockId
                    ? $"'{target}' has no block id '^{link.Fragment}'"
                    : $"'{target}' has no heading '{link.Fragment}'"));
        }
    }

    private LinkGraph.Tree CommittedTree(List<GitTreeReader.Entry> entries, GitTreeReader.BlobReader blobs)
    {
        var byPath = entries.ToDictionary(e => e.Path, StringComparer.Ordinal);
        return new(
            [.. entries.Select(e => e.Path)],
            relative =>
            {
                var entry = byPath[relative];
                // The working tree's refusals, mirrored: a name the resolver
                // would reject, or a note over the read cap, is unexamined
                // there, so it must be unexamined here too — otherwise its
                // findings exist on one side of the diff only. The resolver's
                // OWN string rules, not a copy of some of them.
                if (!VaultPathResolver.IsAddressable(relative))
                    return null;
                if (entry.Size > options.MaxReadBytes)
                    return null;
                // A git failure is NOT this note's problem: it throws, and the
                // baseline is not computed at all rather than computed wrong.
                var bytes = blobs.Read(entry.Blob);
                try
                {
                    return VaultReadService.DecodeStrict(bytes, relative).Content;
                }
                catch (KnapperException e) when (e.Code == VaultErrorCode.NotUtf8)
                {
                    return null;
                }
            });
    }

    /// <summary>A finding's identity for the baseline diff: never its line or column.</summary>
    private readonly record struct FindingKey(string Check, string Path, string Subject)
    {
        internal static FindingKey Of(LintFinding f) => new(f.Check, f.Path, f.Subject);
    }

    private sealed record BaselineSnapshot(
        string Commit,
        IReadOnlyDictionary<FindingKey, int> Counts,
        int Total,
        IReadOnlyDictionary<string, int> ByCheck,
        IReadOnlyList<string> Unexamined);

    /// <summary>
    /// The named notes, normalized, de-duplicated and in THE path order —
    /// findings come out in this order and the cursor is compared against it.
    /// Null when the query names none.
    /// </summary>
    private List<string>? ResolvePaths(LintQuery query)
    {
        if (query.Paths is not { Count: > 0 } paths)
            return null;
        if (!string.IsNullOrEmpty(query.PathPrefix))
        {
            throw new KnapperException(VaultErrorCode.InvalidArgument,
                "pass paths or pathPrefix, not both — paths already names exactly what is reported on");
        }
        if (paths.Count > options.MaxBatchItems)
        {
            throw new KnapperException(VaultErrorCode.InvalidArgument,
                $"{paths.Count} paths; the cap is {options.MaxBatchItems} — split the request, or use pathPrefix");
        }
        var resolved = paths.Select(resolver.Resolve).ToList();
        foreach (var vp in resolved)
        {
            if (Directory.Exists(vp.Absolute))
            {
                throw new KnapperException(VaultErrorCode.InvalidArgument,
                    $"path is a directory: {vp.Relative} — pass it as pathPrefix");
            }
            if (!LinkGraph.IsMarkdown(vp.Relative))
            {
                throw new KnapperException(VaultErrorCode.InvalidArgument,
                    $"not a note: {vp.Relative} — lint checks .md files, extension included");
            }
        }
        return [.. resolved.Select(vp => vp.Relative)
            .Distinct(StringComparer.Ordinal)
            .Order(Comparer<string>.Create(QueryCursor.ComparePathUtf8))];
    }

    private static HashSet<string> ResolveChecks(IReadOnlyList<string>? requested)
    {
        if (requested is null || requested.Count == 0)
            return [.. LintChecks.All];
        var unknown = requested.Where(c => !LintChecks.All.Contains(c, StringComparer.Ordinal)).ToList();
        if (unknown.Count > 0)
        {
            throw new KnapperException(VaultErrorCode.InvalidArgument,
                $"unknown check(s): {string.Join(", ", unknown)}. Known: {string.Join(", ", LintChecks.All)}");
        }
        return [.. requested];
    }
}
