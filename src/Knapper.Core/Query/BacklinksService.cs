using Knapper.Core.Generation;
using Knapper.Core.Options;
using Knapper.Core.Vault;

namespace Knapper.Core.Query;

/// <summary>
/// Which notes link to a file, read from the same <see cref="LinkGraph"/>
/// lint uses. A text search cannot answer this: a link may name its target by
/// basename, by partial or relative path, or by a frontmatter alias, and the
/// same <c>[[Shelving]]</c> means different files in different folders.
///
/// The graph is rebuilt per call, as lint does. A cached one would have to be
/// proven current against edits Sync delivers, and a stale backlink list is
/// what an agent would rename or delete a note on the strength of.
/// </summary>
public sealed class BacklinksService(
    VaultPathResolver resolver,
    VaultFileLister lister,
    VaultReadService reader,
    VaultGenerationCounter generation,
    VaultOptions options,
    ArchivedPrefixes archived)
{
    public BacklinksResult Find(BacklinksQuery query, CancellationToken ct = default)
    {
        var generationStart = generation.Current;
        var target = resolver.Resolve(query.Path);
        var fingerprint = QueryCursor.Fingerprint("backlinks", target.Relative, query.PathPrefix);
        var cursor = query.Cursor is null
            ? null
            : ((string, int, int)?)QueryCursor.Decode(query.Cursor, fingerprint);
        var pageSize = Math.Clamp(query.MaxResults ?? options.MaxResultsPerPage, 1, options.MaxResultsPerPage);
        var deadline = Environment.TickCount64 + options.QueryTimeoutMs;

        // The scope narrows which notes are reported as SOURCES. The graph
        // stays whole-vault: what a link means depends on every other file
        // that could have its name.
        var excluded = archived.ExcludedFor(query.PathPrefix);
        var sources = lister.CollectFilesSorted(
            query.PathPrefix, rel => LinkGraph.IsMarkdown(rel) && !excluded.Covers(rel), ct)
            .Select(f => f.Relative)
            .ToList();
        var graph = LinkGraph.Build(
            LinkGraph.WorkingTree(resolver, lister, reader, ct), "the link graph", deadline, options.QueryTimeoutMs, ct);

        if (!graph.Contains(target.Relative))
        {
            // Never an empty list: "nothing links here" about a path that is
            // misspelled, or already renamed, reads as permission to delete.
            if (Directory.Exists(target.Absolute))
                throw new KnapperException(VaultErrorCode.InvalidArgument, $"path is a directory: {target.Relative}");
            throw new KnapperException(VaultErrorCode.NotFound,
                $"no such file: {target.Relative}. Links to a missing note are vault_lint's unresolved_link");
        }

        var links = new List<Backlink>();
        foreach (var source in sources)
        {
            ct.ThrowIfCancellationRequested();
            if (!graph.Shapes.TryGetValue(source, out var shape))
                continue; // unreadable: reported in UnexaminedFiles
            foreach (var link in shape.Links)
            {
                // [[#Heading]] names no file, so it is not a link TO this
                // note, and it survives a rename. A note linking to itself by
                // name does not survive one, and is reported.
                if (link.Target.Length == 0)
                    continue;
                var targets = graph.TargetsOf(link, source);
                if (!targets.Contains(target.Relative, StringComparer.Ordinal))
                    continue;
                links.Add(new Backlink(
                    source, link.Line, link.Column, link.Raw,
                    link.Fragment is null ? null : (link.FragmentIsBlockId ? "^" : "") + link.Fragment,
                    link.IsEmbed,
                    targets.Count > 1));
            }
        }

        // Sources come sorted and links in document order, so this list is
        // already in (path, line, column) order, which is unique per link.
        var remaining = cursor is null
            ? links
            : [.. links.Where(l => QueryCursor.ComparePosition((l.Path, l.Line, l.Column), cursor.Value) > 0)];
        var truncated = remaining.Count > pageSize;
        var page = truncated ? remaining[..pageSize] : remaining;

        // Only the unreadable notes that could be hiding a link in THIS
        // scope, plus the target itself: its aliases are unknown, so a link
        // naming it by alias cannot be recognised.
        var inScope = sources.ToHashSet(StringComparer.Ordinal);
        var unexamined = graph.Unexamined
            .Where(f => inScope.Contains(f) || f == target.Relative)
            .ToList();

        var generationEnd = generation.Current;
        return new BacklinksResult(
            page,
            truncated,
            truncated ? QueryCursor.Encode(fingerprint, page[^1].Path, page[^1].Line, page[^1].Column) : null,
            graph.ScannedFiles,
            page.Count,
            links.Count,
            generationStart,
            generationEnd,
            generationEnd != generationStart,
            unexamined,
            excluded.Prefixes);
    }
}
