using Knapper.Core.Vault;

namespace Knapper.Core.Query;

/// <summary>
/// The vault's link graph: every note's parsed shape plus the lookup that
/// says which file a <c>[[link]]</c> means. The ONE implementation behind
/// <c>vault_lint</c> and <c>vault_backlinks</c> — a second resolver would let
/// one tool call a link broken while the other lists it as a backlink.
/// <see cref="WikiLink"/> parses; this resolves.
///
/// Filename, path and alias lookup for link targets.
///
/// Matching is CASE-INSENSITIVE because that is Obsidian's link
/// semantics. This is not the case-folding CLAUDE.md forbids: that rule
/// governs lock identity, batch de-duplication and path comparison, where
/// folding aliases two real files into one. Here nothing is folded away —
/// two notes differing only by case both stay in the list and surface as
/// <c>ambiguous_link</c>, which is the honest answer on a case-sensitive
/// vault.
/// </summary>
internal sealed class LinkGraph
{
    private readonly Dictionary<string, List<string>> _byPath = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, List<string>> _byName = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, List<string>> _byAlias = new(StringComparer.OrdinalIgnoreCase);

    private readonly HashSet<string> _files = new(StringComparer.Ordinal);

    internal Dictionary<string, WikiLink.NoteShape> Shapes { get; } = new(StringComparer.Ordinal);
    internal List<string> Unexamined { get; } = [];
    internal int ScannedFiles { get; private set; }

    private LinkGraph() { }

    /// <summary>Whether the indexed tree holds exactly this path (ordinal; attachments included).</summary>
    internal bool Contains(string relative) => _files.Contains(relative);

    /// <summary>The files one link can mean, seen from the note it is written in.</summary>
    internal IReadOnlyList<string> TargetsOf(WikiLink.Ref link, string from) =>
        link.Target.Length == 0 ? [from] : Resolve(link.Target, from);

    private void AddFile(string relative)
    {
        _files.Add(relative);
        Add(_byPath, relative, relative);
        Add(_byPath, StripMarkdown(relative), relative);
        var slash = relative.LastIndexOf('/');
        var name = slash < 0 ? relative : relative[(slash + 1)..];
        Add(_byName, name, relative);
        Add(_byName, StripMarkdown(name), relative);
    }

    private void AddAlias(string alias, string relative) => Add(_byAlias, alias.Trim(), relative);

    private IReadOnlyList<string> Resolve(string target, string from)
    {
        var key = target.Trim();
        if (key.StartsWith("./", StringComparison.Ordinal))
            key = key[2..];
        if (key.Length == 0)
            return [];
        var folder = FolderOf(from);

        // A target containing '/' is a path: from the vault ROOT first,
        // then RELATIVE to the linking note's folder, then as a trailing
        // run of whole path SEGMENTS. The relative form is not a nicety —
        // Helios links to 'Tools/Workshop Monthly Maintenance' from
        // Projects/Workshop/. Nor is the suffix: 'Shed and Greenhouse/Shelving'
        // from inside Home/Shed and Greenhouse/ is
        // neither, and Obsidian follows it (confirmed in Obsidian,
        // 2026-09-27). The suffix is segment-bounded, so the parent a link
        // NAMES must be the file's real parent: 'Wrong/Shelving' and
        // 'eenhouse/Shelving' stay unresolved.
        if (key.Contains('/', StringComparison.Ordinal))
        {
            if (_byPath.TryGetValue(key, out var byPath))
                return Narrow(byPath, key, folder);
            var relative = folder.Length == 0 ? key : folder + '/' + key;
            if (_byPath.TryGetValue(relative, out var byRelative))
                return Narrow(byRelative, relative, folder);
            return _byName.TryGetValue(NameOf(key), out var sameName)
                ? Narrow([.. sameName.Where(c => EndsWithSegments(c, key))], key, folder)
                : [];
        }

        if (_byName.TryGetValue(key, out var byName))
            return Narrow(byName, key, folder);
        return _byAlias.TryGetValue(key, out var byAlias) ? Narrow(byAlias, key, folder) : [];
    }

    /// <summary>
    /// Obsidian's tie-breaks, in its order, applied before a link is
    /// called ambiguous. Both were measured as false positives on Helios:
    /// [[CLAUDE]] matches CLAUDE.md and Tech/Claude.md only because
    /// lookup is case-insensitive, and an exact-case match settles it;
    /// [[Shelving]] matches two notes, but the linking note sits in the
    /// folder of one of them and Obsidian resolves to the nearest.
    /// Reporting either is noise about a link that behaves exactly as
    /// written — and ambiguous_link is only worth having while it means
    /// "Obsidian's choice here is arbitrary".
    /// </summary>
    private static IReadOnlyList<string> Narrow(
        IReadOnlyList<string> candidates, string key, string folder)
    {
        if (candidates.Count < 2)
            return candidates;
        var exact = candidates
            .Where(c => string.Equals(StripMarkdown(c), key, StringComparison.Ordinal)
                || string.Equals(StripMarkdown(NameOf(c)), key, StringComparison.Ordinal))
            .ToList();
        if (exact.Count == 1)
            return exact;
        var pool = exact.Count > 1 ? exact : candidates;
        var nearest = pool.Where(c => FolderOf(c) == folder).ToList();
        return nearest.Count == 1 ? nearest : pool;
    }

    /// <summary>
    /// <paramref name="relative"/> (with or without its .md) ends in the
    /// whole segments of <paramref name="key"/> — case-insensitive, like
    /// every other lookup here.
    /// </summary>
    private static bool EndsWithSegments(string relative, string key) =>
        relative.EndsWith('/' + key, StringComparison.OrdinalIgnoreCase)
        || StripMarkdown(relative).EndsWith('/' + key, StringComparison.OrdinalIgnoreCase);

    private static string FolderOf(string relative)
    {
        var slash = relative.LastIndexOf('/');
        return slash < 0 ? "" : relative[..slash];
    }

    private static string NameOf(string relative)
    {
        var slash = relative.LastIndexOf('/');
        return slash < 0 ? relative : relative[(slash + 1)..];
    }

    private static string StripMarkdown(string path) =>
        path.EndsWith(".md", StringComparison.OrdinalIgnoreCase) ? path[..^3] : path;

    private static void Add(Dictionary<string, List<string>> map, string key, string relative)
    {
        if (key.Length == 0)
            return;
        if (!map.TryGetValue(key, out var list))
            map[key] = list = [];
        if (!list.Contains(relative, StringComparer.Ordinal))
            list.Add(relative);
    }

    /// <summary>
    /// A tree the graph is built from: every visible file (sorted, UTF-8 order), and the
    /// text of one of them — null when it cannot be examined (unreadable, over
    /// the read cap, not UTF-8). The working tree and a committed tree are the
    /// two implementations, and the ONE index builder below serves both, so
    /// the baseline and the live run can never disagree about what a link
    /// means.
    /// </summary>
    internal sealed record Tree(IReadOnlyList<string> Files, Func<string, string?> ReadText);

    /// <summary>The live vault, as the query surface sees it.</summary>
    internal static Tree WorkingTree(
        VaultPathResolver resolver, VaultFileLister lister, VaultReadService reader, CancellationToken ct) => new(
        [.. lister.CollectFilesSorted(null, static _ => true, ct).Select(f => f.Relative)],
        relative =>
        {
            try
            {
                var bytes = reader.ReadBytesChecked(resolver.Resolve(relative));
                return VaultReadService.DecodeStrict(bytes, relative).Content;
            }
            catch (Exception e) when (e is KnapperException or IOException or UnauthorizedAccessException)
            {
                // Still a valid link TARGET (the file exists); only its
                // headings and its own links are unknown. A raw I/O failure
                // on ONE note is this note's problem too — it used to escape
                // and fail the whole-vault lint, where batch read reports the
                // same failure per item.
                return null;
            }
        });

    /// <summary>
    /// Index a whole tree, or fail. <paramref name="what"/> names it in the
    /// timeout error; <paramref name="budgetMs"/> is the budget the deadline
    /// was derived from, for the same message.
    /// </summary>
    internal static LinkGraph Build(Tree tree, string what, long deadline, int budgetMs, CancellationToken ct)
    {
        var index = new LinkGraph();
        foreach (var relative in tree.Files)
            index.AddFile(relative);

        var scanned = 0;
        foreach (var relative in tree.Files)
        {
            ct.ThrowIfCancellationRequested();
            if (!IsMarkdown(relative))
                continue;
            if (Environment.TickCount64 >= deadline)
            {
                // NOT a truncated page. A half-built index does not report
                // fewer findings, it reports WRONG ones: every link into a
                // note that was not reached yet looks unresolved, and every
                // link FROM one is missing from its target's backlinks. The
                // index is complete or the query fails.
                throw new KnapperException(VaultErrorCode.QueryTimeout,
                    $"building {what} exceeded {budgetMs} ms; a partial index would " +
                    "resolve links into unindexed notes wrongly, so nothing is returned");
            }
            scanned++;
            if (tree.ReadText(relative) is not { } content)
            {
                index.Unexamined.Add(relative);
                continue;
            }
            index.Shapes[relative] = WikiLink.Parse(content);
            foreach (var alias in AliasesOf(content))
                index.AddAlias(alias, relative);
        }

        index.ScannedFiles = scanned;
        return index;
    }

    /// <summary>Frontmatter <c>aliases</c> (or <c>alias</c>), scalar or list. Broken YAML simply has none.</summary>
    private static IEnumerable<string> AliasesOf(string content)
    {
        var (shape, block) = FrontmatterSearchService.ExtractFrontmatterBlock(content);
        if (shape != FrontmatterSearchService.FrontmatterShape.Present || block is null)
            return [];
        Dictionary<string, object?>? map;
        try
        {
            map = FrontmatterYaml.Deserialize(block);
        }
        catch (YamlDotNet.Core.YamlException)
        {
            return [];
        }
        if (map is null)
            return [];
        object? value = null;
        foreach (var key in (string[])["aliases", "alias"])
        {
            if (map.TryGetValue(key, out value) && value is not null)
                break;
        }
        return value switch
        {
            null => [],
            string s => [s],
            System.Collections.IEnumerable list => list.Cast<object?>()
                .Where(v => v is not null and not System.Collections.IDictionary)
                .Select(v => v!.ToString() ?? "")
                .Where(s => s.Length > 0),
            _ => [value.ToString() ?? ""],
        };
    }

    internal static bool IsMarkdown(string relative) =>
        relative.EndsWith(".md", StringComparison.OrdinalIgnoreCase);
}
