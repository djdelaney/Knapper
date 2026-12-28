using Knapper.Core.Generation;
using Knapper.Core.Options;
using Knapper.Core.Query;
using Knapper.Core.Vault;

namespace Knapper.Core.Tests.Query;

/// <summary>
/// An agent renames or deletes a note on the strength of this answer, so the
/// defects that matter are omissions: a link missed because it was spelled
/// another way, or an empty list that should have been an error.
/// </summary>
public sealed class BacklinksTests : IDisposable
{
    private readonly TempDir _dir = new();
    private readonly VaultGenerationCounter _generation = new();
    private readonly VaultLintService _lint;
    private readonly BacklinksService _backlinks;

    public BacklinksTests()
    {
        _dir.File("Projects/Shed Plan.md",
            "---\naliases: [The Shed]\n---\n# Shed Plan\nUp: [[#Shed Plan]]. By name: [[Shed Plan#Budget]].\n");
        _dir.File("Notes/Spellings.md", string.Join('\n',
        [
            "[[Shed Plan]] and [[shed plan|the plan]]",          // 1: basename, then case-insensitive
            "[[Projects/Shed Plan#Budget]] and [[Shed Plan#^b1]]", // 2: path with heading, block
            "[[The Shed]] then ![[Shed Plan]]",                  // 3: alias, embed
            "`[[Shed Plan]]` in code, [[Other Plan]] elsewhere", // 4: neither counts
            "",
        ]));
        _dir.File("Attic/Shelving.md", "# Attic\n");
        _dir.File("Garage/Shelving.md", "# Garage\n");
        _dir.File("Garage/Near.md", "[[Shelving]]\n");
        _dir.File("Notes/Far.md", "[[Shelving]] ![[photo.png]]\n");
        _dir.File("Notes/photo.png", "not really\n");
        _dir.File("Archive/Old.md", "[[Shed Plan]]\n");

        var resolver = new VaultPathResolver(_dir.Path);
        var options = new VaultOptions { RootPath = resolver.Root };
        var archived = new ArchivedPrefixes(["Archive"]);
        var lister = new VaultFileLister(resolver, _generation, options, archived);
        var reader = new VaultReadService(resolver, options, _generation);
        _backlinks = new BacklinksService(resolver, lister, reader, _generation, options, archived);
        _lint = new VaultLintService(resolver, lister, reader, _generation, options, archived);
    }

    private BacklinksResult Find(string path, string? prefix = null, int? max = null, string? cursor = null) =>
        _backlinks.Find(new BacklinksQuery { Path = path, PathPrefix = prefix, MaxResults = max, Cursor = cursor });

    [Fact]
    public void Every_spelling_of_a_link_is_found_and_code_is_not()
    {
        var result = Find("Projects/Shed Plan.md");

        result.Items.Select(l => (l.Path, l.Line, l.Link, l.Fragment, l.IsEmbed)).ShouldBe(
        [
            ("Notes/Spellings.md", 1, "[[Shed Plan]]", null, false),
            ("Notes/Spellings.md", 1, "[[shed plan|the plan]]", null, false),
            ("Notes/Spellings.md", 2, "[[Projects/Shed Plan#Budget]]", "Budget", false),
            ("Notes/Spellings.md", 2, "[[Shed Plan#^b1]]", "^b1", false),
            ("Notes/Spellings.md", 3, "[[The Shed]]", null, false),
            ("Notes/Spellings.md", 3, "![[Shed Plan]]", null, true),
            // Itself by NAME: a rename breaks it. [[#Shed Plan]] is not here.
            ("Projects/Shed Plan.md", 5, "[[Shed Plan#Budget]]", "Budget", false),
        ]);
        result.Truncated.ShouldBeFalse();
        result.TotalMatches.ShouldBe(7);
    }

    [Fact]
    public void An_ambiguous_link_is_listed_and_marked_and_a_settled_one_belongs_to_one_file()
    {
        Find("Garage/Shelving.md").Items.Select(l => (l.Path, l.Ambiguous))
            .ShouldBe([("Garage/Near.md", false), ("Notes/Far.md", true)]);
        // Near.md sits beside the Garage note, so its link is not Attic's.
        Find("Attic/Shelving.md").Items.Select(l => (l.Path, l.Ambiguous))
            .ShouldBe([("Notes/Far.md", true)]);
    }

    [Fact]
    public void An_attachment_has_backlinks_too() =>
        Find("Notes/photo.png").Items.ShouldHaveSingleItem().IsEmbed.ShouldBeTrue();

    [Fact]
    public void An_archived_source_is_skipped_and_declared_until_it_is_named()
    {
        Find("Projects/Shed Plan.md").ExcludedPrefixes.ShouldBe(["Archive"]);

        var archived = Find("Projects/Shed Plan.md", prefix: "Archive");
        archived.Items.ShouldHaveSingleItem().Path.ShouldBe("Archive/Old.md");
        archived.ExcludedPrefixes.ShouldBeEmpty();
    }

    [Fact]
    public void An_archived_target_still_answers()
    {
        _dir.File("Notes/History.md", "[[Old]]\n");
        Find("Archive/Old.md").Items.ShouldHaveSingleItem().Path.ShouldBe("Notes/History.md");
    }

    [Theory]
    [InlineData("Projects/Shed Pln.md", VaultErrorCode.NotFound)]
    [InlineData("Projects/Shed Plan", VaultErrorCode.NotFound)]
    [InlineData("Projects", VaultErrorCode.InvalidArgument)]
    [InlineData(".trash/Shed Plan.md", VaultErrorCode.BannedPath)]
    public void A_path_that_names_no_file_is_an_error_never_an_empty_list(string path, VaultErrorCode code) =>
        Should.Throw<KnapperException>(() => Find(path)).Code.ShouldBe(code);

    [Fact]
    public void Paging_returns_every_link_once()
    {
        var all = Find("Projects/Shed Plan.md").Items;
        var paged = new List<Backlink>();
        string? cursor = null;
        do
        {
            // Two links share a line in this fixture, so a page of one puts a
            // boundary between them.
            var page = Find("Projects/Shed Plan.md", max: 1, cursor: cursor);
            paged.AddRange(page.Items);
            page.TotalMatches.ShouldBe(all.Count);
            cursor = page.NextCursor;
        } while (cursor is not null);
        paged.ShouldBe(all);
    }

    [Fact]
    public void A_cursor_belongs_to_its_target_and_scope()
    {
        var cursor = Find("Projects/Shed Plan.md", max: 1).NextCursor;
        Should.Throw<KnapperException>(() => Find("Garage/Shelving.md", cursor: cursor))
            .Code.ShouldBe(VaultErrorCode.InvalidCursor);
        Should.Throw<KnapperException>(() => Find("Projects/Shed Plan.md", prefix: "Notes", cursor: cursor))
            .Code.ShouldBe(VaultErrorCode.InvalidCursor);
    }

    [Fact]
    public void Unreadable_notes_that_could_hide_a_link_are_named()
    {
        File.WriteAllBytes(_dir.File("Notes/legacy.md"), [.. "caf"u8, 0xE9]);
        File.WriteAllBytes(_dir.File("Projects/broken.md"), [.. "caf"u8, 0xE9]);

        Find("Garage/Shelving.md").UnexaminedFiles.ShouldBe(["Notes/legacy.md", "Projects/broken.md"]);
        Find("Garage/Shelving.md", prefix: "Notes").UnexaminedFiles.ShouldBe(["Notes/legacy.md"]);
        // The target's own aliases are unknown, whatever the scope.
        Find("Projects/broken.md", prefix: "Garage").UnexaminedFiles.ShouldBe(["Projects/broken.md"]);
    }

    [Fact]
    public void A_link_lint_calls_unresolved_is_nobodys_backlink()
    {
        // One graph: the links lint resolves and the links listed here must
        // add up to every link in the vault, with none in both.
        var unresolved = _lint.Lint(new LintQuery { Checks = [LintChecks.UnresolvedLink] }).Items
            .Select(f => (f.Path, f.Line, f.Column)).ToList();
        unresolved.ShouldBe([("Notes/Spellings.md", 4, 26)]);

        var listed = new[] { "Projects/Shed Plan.md", "Attic/Shelving.md", "Garage/Shelving.md", "Notes/photo.png" }
            .SelectMany(p => Find(p).Items).Select(l => (l.Path, l.Line, l.Column)).ToHashSet();
        listed.Count.ShouldBe(10);
        listed.ShouldNotContain(unresolved[0]);
    }

    public void Dispose()
    {
        _generation.Dispose();
        _dir.Dispose();
    }
}
