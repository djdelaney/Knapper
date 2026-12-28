using Knapper.Core.Generation;
using Knapper.Core.Options;
using Knapper.Core.Query;
using Knapper.Core.Vault;

namespace Knapper.Core.Tests.Query;

public sealed class VaultLintTests : IClassFixture<LintFixtureVault>
{
    private readonly LintFixtureVault _vault;

    public VaultLintTests(LintFixtureVault vault) => _vault = vault;

    private IReadOnlyList<LintFinding> Findings(string check, string? prefix = null) =>
        [.. _vault.Lint.Lint(new LintQuery { PathPrefix = prefix, Checks = [check] }).Items];

    [Fact]
    public void Unresolved_links_are_reported_and_valid_ones_are_not()
    {
        Findings(LintChecks.UnresolvedLink, "Notes").Select(f => f.Subject).ShouldBe(
        [
            // [[Field Station/Sensor Migration Plan]] resolves: its segments
            // are a suffix of Tech/Home Assistant/…. A suffix is matched on
            // whole segments only, so a link naming the WRONG parent, or
            // starting mid-way through a folder name, is still broken.
            "Wrong Parent/Sensor Migration Plan",
            "Station/Sensor Migration Plan",
            "Wing-Back",
        ]);
    }

    [Fact]
    public void Attachments_aliases_and_same_file_anchors_all_resolve()
    {
        // The measured pass treated nightly-backup.sh as a valid target:
        // resolution is against every vault file, not the .md subset.
        var subjects = Findings(LintChecks.UnresolvedLink, "Notes").Select(f => f.Subject).ToList();
        subjects.ShouldNotContain("nightly-backup.sh");
        subjects.ShouldNotContain("Skywatch");   // a frontmatter alias
        subjects.ShouldNotContain("#Hub");      // a heading in the linking file itself
    }

    [Fact]
    public void An_embed_of_an_absent_attachment_is_never_reported()
    {
        // Not merely §8's "an attachment is not a missing note": §11's size
        // ceiling is symmetric, so an over-limit attachment never reaches this
        // replica and would produce a confident false finding.
        Findings(LintChecks.UnresolvedLink, "Notes")
            .ShouldNotContain(f => f.Subject.Contains("missing-diagram", StringComparison.Ordinal));
    }

    [Fact]
    public void A_renamed_heading_breaks_its_inbound_anchors()
    {
        // The live case's shape: a heading gained a parenthetical
        // ("(historical — single old motor)") and five inbound links went
        // stale at once.
        Findings(LintChecks.BrokenAnchor, "Notes").Select(f => f.Subject).ShouldBe(
        [
            "Mail Stack#Backups",
            "Bench Grinder#Measured throughput — 2026-08-11",
            // A same-file [[#Heading]] resolves to its own note, so a missing
            // one is a broken ANCHOR — never an unresolved link.
            "#Nope",
        ]);
    }

    [Fact]
    public void An_unreadable_target_suppresses_anchor_findings_and_is_reported_instead()
    {
        var result = _vault.Lint.Lint(new LintQuery { PathPrefix = "Notes" });
        // The file EXISTS, so the link resolves...
        result.Items.ShouldNotContain(f => f.Subject.StartsWith("legacy#", StringComparison.Ordinal));
        // ...but its headings are unknown, and the silence is accounted for.
        result.UnexaminedFiles.ShouldBe(["legacy.md"]);
    }

    [Fact]
    public void A_basename_matching_two_notes_is_ambiguous_rather_than_resolved()
    {
        var finding = Findings(LintChecks.AmbiguousLink, "Notes").ShouldHaveSingleItem();
        finding.Subject.ShouldBe("Shelving");
        finding.Message.ShouldContain("Garage/Shelving.md");
        finding.Message.ShouldContain("Attic/Shelving.md");
    }

    [Fact]
    public void Only_an_unescaped_pipe_inside_a_table_row_is_flagged()
    {
        var finding = Findings(LintChecks.TablePipe, "Notes").ShouldHaveSingleItem();
        finding.Subject.ShouldBe("[[Mail Stack|MS]]");
        finding.Line.ShouldBe(16);
    }

    [Fact]
    public void A_table_the_paragraph_above_it_absorbs_is_reported_and_nothing_else_is()
    {
        // The shapes measured in a real vault 2026-09-01, under invented
        // names: 'Shed Plan.md' renders its whole Budget table as literal pipes
        // because the paragraph above it has no blank line under it, and both
        // tables nested inside bullets in 'Projects/Workshop/Workshop Roadmap.md'
        // do the same — a bullet's text is an open paragraph like any other,
        // whatever the indent.
        //
        // The set is exact on purpose, because everything ELSE in
        // Tables/Absorbed.md is a shape that must stay silent: a header row
        // under an ATX heading (9 of the 12 non-blank-preceded tables in that
        // sweep, all rendering correctly), one with its blank line already
        // present, one inside an indented code block, where the pipes are
        // code, and one inside a ```md fence, which is an example.
        Findings(LintChecks.TableNeedsBlankLine, "Tables")
            .Select(f => (f.Path, f.Line, f.Subject))
            .ShouldBe(
            [
                ("Tables/Absorbed.md", 3, "| Yard | Minimum |"),
                ("Tables/Absorbed.md", 17, "| Tag | Nodes |"),
                ("Tables/Absorbed.md", 21, "| Tag | Nodes |"),
                ("Tables/Pipe.md", 2, "| note | why |"),
            ]);
    }

    [Fact]
    public void An_absorbed_block_is_not_a_table_row_so_table_pipe_stays_silent_inside_it()
    {
        // One defect, one finding. The pipe in [[Mail Stack|MS]] opens no
        // column while the block renders as prose; it becomes a table_pipe
        // finding once the blank line above turns the block into a table.
        Findings(LintChecks.TablePipe, "Tables").ShouldBeEmpty();
        // And the link is still a link: it resolves, absorbed or not.
        Findings(LintChecks.UnresolvedLink, "Tables").ShouldBeEmpty();
    }

    [Fact]
    public void Findings_about_one_file_are_ordered_by_position_whatever_produced_them()
    {
        // Links are emitted in document order and tables in their own, so
        // appending rather than merging would put a finding behind one the
        // page cursor had already passed — and the next page would skip it.
        var all = _vault.Lint.Lint(new LintQuery()).Items;
        foreach (var group in all.GroupBy(f => f.Path))
        {
            group.Select(f => (f.Line, f.Column))
                .ShouldBe(group.Select(f => (f.Line, f.Column)).OrderBy(p => p.Line).ThenBy(p => p.Column));
        }
    }

    [Fact]
    public void The_index_is_whole_vault_even_when_reporting_is_scoped()
    {
        // Notes/Hub.md links into Tech/ and scripts/; a scoped INDEX would
        // report every one of them as unresolved.
        Findings(LintChecks.UnresolvedLink, "Notes").ShouldNotContain(f =>
            f.Subject.Contains("Mailvec", StringComparison.Ordinal));
        // And a broken link outside the scope stays outside the report.
        Findings(LintChecks.UnresolvedLink, "Notes").ShouldNotContain(f => f.Subject == "No Such Note");
        Findings(LintChecks.UnresolvedLink).ShouldContain(f => f.Subject == "No Such Note");
    }

    [Fact]
    public void A_heading_containing_a_wikilink_is_unreachable_and_its_inbound_links_are_broken()
    {
        // Obsidian anchors the heading by its RAW text, brackets included
        // (measured 2026-08-30), and no link can address that anchor — it
        // would terminate at the inner ']]'. So both spellings below are
        // genuinely broken, and Helios has six such links onto one heading.
        Findings(LintChecks.BrokenAnchor, "Cases").Select(f => f.Subject).ShouldBe(
        [
            "Workshop#Remote access — VPN Remote Access",
            "Workshop#Remote access — VPN Remote Access",
            "Workshop#Pipe",
        ]);
    }

    [Fact]
    public void An_escaped_pipe_ends_the_anchor_wherever_it_appears()
    {
        // Measured 2026-08-30: escaped, unescaped, and escaped-inside-a-table
        // all display the alias, so the fragment always ends at the pipe. A
        // heading that genuinely contains one is unreachable, and saying so
        // is correct — Helios has exactly one such link.
        Findings(LintChecks.BrokenAnchor, "Cases")
            .ShouldContain(f => f.Subject == "Workshop#Pipe");
    }

    [Fact]
    public void An_exact_case_match_settles_what_case_insensitive_lookup_made_ambiguous()
    {
        // [[CLAUDE]] matches CLAUDE.md and Tech/Claude.md; only one is exact.
        Findings(LintChecks.AmbiguousLink, "Cases").ShouldBeEmpty();
    }

    [Fact]
    public void The_nearest_note_settles_a_shared_basename()
    {
        // Garage/Nearest.md -> [[Shelving]] with Garage/Shelving.md beside
        // it: Obsidian resolves to the nearest, so this is not arbitrary...
        Findings(LintChecks.AmbiguousLink, "Garage").ShouldBeEmpty();
        // ...while the same link from a note in NEITHER folder still is.
        Findings(LintChecks.AmbiguousLink, "Notes").ShouldHaveSingleItem().Subject.ShouldBe("Shelving");
    }

    [Fact]
    public void A_path_relative_to_the_linking_notes_folder_resolves()
    {
        // Projects/Workshop/Relative Path.md -> [[Tools/Monthly Maintenance]].
        // Root-only matching calls this broken; Obsidian follows it.
        Findings(LintChecks.UnresolvedLink, "Projects/Workshop").ShouldBeEmpty();
    }

    [Fact]
    public void A_path_naming_the_targets_own_folder_from_inside_it_resolves()
    {
        // The Helios case, confirmed in Obsidian 2026-09-27: a note inside
        // Shed and Greenhouse/ links [[Shed and Greenhouse/Shelving]] to tell
        // it apart from Garage/Shelving. Neither root nor relative matches;
        // the segment suffix does, and it names the right note.
        Findings(LintChecks.UnresolvedLink, "Home/Shed and Greenhouse").ShouldBeEmpty();
        Findings(LintChecks.AmbiguousLink, "Home/Shed and Greenhouse").ShouldBeEmpty();
    }

    [Fact]
    public void Two_findings_at_one_position_survive_a_page_boundary_between_them()
    {
        // (path, line, column) is not unique for lint: one wikilink can be
        // both an unescaped pipe in a table row and an unresolved target. A
        // cursor keyed on position alone says "everything at that position is
        // done" after emitting the FIRST of them, so the second vanishes —
        // silently, on a final page still claiming truncated=false. The check
        // name is the tiebreaker that makes the order total.
        var whole = _vault.Lint.Lint(new LintQuery { PathPrefix = "Collision" }).Items;
        whole.Select(f => f.Check).ShouldBe([LintChecks.TablePipe, LintChecks.UnresolvedLink], ignoreOrder: true);
        whole.Select(f => (f.Line, f.Column)).Distinct().Count().ShouldBe(1);

        var paged = new List<LintFinding>();
        string? cursor = null;
        do
        {
            var page = _vault.Lint.Lint(new LintQuery
            {
                PathPrefix = "Collision", MaxResults = 1, Cursor = cursor,
            });
            paged.AddRange(page.Items);
            cursor = page.NextCursor;
        }
        while (cursor is not null);

        paged.ShouldBe(whole);
    }

    [Fact]
    public void Findings_paginate_in_position_order_without_omission_or_repeat()
    {
        var all = _vault.Lint.Lint(new LintQuery()).Items.ToList();
        all.Count.ShouldBeGreaterThan(3);

        var paged = new List<LintFinding>();
        string? cursor = null;
        do
        {
            var page = _vault.Lint.Lint(new LintQuery { MaxResults = 2, Cursor = cursor });
            page.Items.Count.ShouldBeLessThanOrEqualTo(2);
            paged.AddRange(page.Items);
            cursor = page.NextCursor;
            // The whole graph is built before anything is emitted, so the
            // total is known on every page rather than only the first.
            page.TotalMatches.ShouldBe(all.Count);
        }
        while (cursor is not null);

        paged.ShouldBe(all);
    }

    [Fact]
    public void A_page_that_exactly_empties_the_findings_is_not_truncated()
    {
        // The over-claim this pins: deciding truncation against the TOTAL
        // rather than against what remains after the cursor hands out a
        // cursor for a page with nothing in it.
        var total = _vault.Lint.Lint(new LintQuery()).Items.Count;
        var exact = _vault.Lint.Lint(new LintQuery { MaxResults = total });
        exact.Items.Count.ShouldBe(total);
        exact.Truncated.ShouldBeFalse();
        exact.NextCursor.ShouldBeNull();
    }

    [Fact]
    public void A_cursor_from_a_different_query_is_refused()
    {
        var cursor = _vault.Lint.Lint(new LintQuery { MaxResults = 1 }).NextCursor.ShouldNotBeNull();
        Should.Throw<KnapperException>(() => _vault.Lint.Lint(new LintQuery
        {
            MaxResults = 1, Cursor = cursor, Checks = [LintChecks.TablePipe],
        })).Code.ShouldBe(VaultErrorCode.InvalidCursor);
    }

    [Fact]
    public void An_unknown_check_name_is_a_typed_refusal()
    {
        Should.Throw<KnapperException>(() =>
            _vault.Lint.Lint(new LintQuery { Checks = ["no_such_check"] }))
            .Code.ShouldBe(VaultErrorCode.InvalidArgument);
    }

    [Fact]
    public void A_clean_scope_reports_nothing_and_claims_exhaustiveness()
    {
        var result = _vault.Lint.Lint(new LintQuery { PathPrefix = "Garage" });
        result.Items.ShouldBeEmpty();
        result.Truncated.ShouldBeFalse();
        result.TotalMatches.ShouldBe(0);
        result.UnexaminedFiles.ShouldBe(["legacy.md"]); // whole-vault index, whole-vault honesty
    }

    // ---- named notes -----------------------------------------------------

    [Fact]
    public void Named_notes_report_exactly_what_a_whole_vault_run_says_about_them()
    {
        // Links out of the named notes still resolve against the whole vault.
        string[] names = ["Notes/Hub.md", "Collision/Both.md", "Garage/Nearest.md"];
        var expected = _vault.Lint.Lint(new LintQuery()).Items.Where(f => names.Contains(f.Path)).ToList();
        expected.Select(f => f.Path).Distinct().Count().ShouldBe(2, "Nearest.md is clean");

        // Unsorted, repeated and unnormalized on purpose.
        var result = _vault.Lint.Lint(new LintQuery { Paths = [.. names, "./Notes//Hub.md"] });
        result.Items.ShouldBe(expected);
        result.TotalMatches.ShouldBe(expected.Count);
        result.Truncated.ShouldBeFalse();
    }

    [Fact]
    public void Named_notes_paginate_without_omission_and_bind_the_cursor()
    {
        var query = new LintQuery { Paths = ["Notes/Hub.md", "Collision/Both.md"] };
        var whole = _vault.Lint.Lint(query).Items;
        var first = _vault.Lint.Lint(query with { MaxResults = 1 });
        var paged = first.Items.ToList();
        // The same notes in another order are the same query.
        var reordered = query with { Paths = ["Collision/Both.md", "Notes/Hub.md"], MaxResults = 1 };
        for (var cursor = first.NextCursor; cursor is not null;)
        {
            var page = _vault.Lint.Lint(reordered with { Cursor = cursor });
            paged.AddRange(page.Items);
            cursor = page.NextCursor;
        }
        paged.ShouldBe(whole);

        foreach (var other in (LintQuery[])[query with { Paths = ["Notes/Hub.md"] }, new LintQuery()])
        {
            Should.Throw<KnapperException>(() => _vault.Lint.Lint(other with { Cursor = first.NextCursor }))
                .Code.ShouldBe(VaultErrorCode.InvalidCursor);
        }
    }

    [Fact]
    public void Named_notes_come_out_in_utf8_order_so_paging_drops_none()
    {
        // UTF-16 order puts the emoji first, UTF-8 order last.
        using var dir = new TempDir();
        string[] names = ["\U0001F600.md", "\uFF01.md"];
        foreach (var name in names)
            dir.File(name, "[[Missing]]\n");
        using var generation = new VaultGenerationCounter();
        var resolver = new VaultPathResolver(dir.Path);
        var options = new VaultOptions { RootPath = resolver.Root };
        var lint = new VaultLintService(resolver,
            new VaultFileLister(resolver, generation, options, ArchivedPrefixes.None),
            new VaultReadService(resolver, options, generation), generation, options, ArchivedPrefixes.None);

        var first = lint.Lint(new LintQuery { Paths = names, MaxResults = 1 });
        first.Items.ShouldHaveSingleItem().Path.ShouldBe(names[1]);
        var second = lint.Lint(new LintQuery { Paths = names, MaxResults = 1, Cursor = first.NextCursor });
        second.Items.ShouldHaveSingleItem().Path.ShouldBe(names[0]);
        second.Truncated.ShouldBeFalse();
    }

    [Theory]
    [InlineData("Notes/Hbu.md", VaultErrorCode.NotFound)]
    [InlineData("notes/hub.md", VaultErrorCode.NotFound)]
    [InlineData("Notes", VaultErrorCode.InvalidArgument)]
    [InlineData("scripts/nightly-backup.sh", VaultErrorCode.InvalidArgument)]
    [InlineData("Notes/Hub", VaultErrorCode.InvalidArgument)]
    [InlineData("../outside.md", VaultErrorCode.InvalidPath)]
    [InlineData("", VaultErrorCode.InvalidPath)]
    public void A_path_that_names_no_note_is_refused_never_reported_clean(string path, VaultErrorCode code)
    {
        var e = Should.Throw<KnapperException>(() =>
            _vault.Lint.Lint(new LintQuery { Paths = ["Garage/Nearest.md", path] }));
        e.Code.ShouldBe(code);
    }

    [Fact]
    public void Paths_and_a_prefix_together_or_too_many_paths_are_refused()
    {
        Should.Throw<KnapperException>(() =>
            _vault.Lint.Lint(new LintQuery { Paths = ["Notes/Hub.md"], PathPrefix = "Garage" }))
            .Code.ShouldBe(VaultErrorCode.InvalidArgument);
        Should.Throw<KnapperException>(() =>
            _vault.Lint.Lint(new LintQuery { Paths = [.. Enumerable.Repeat("Notes/Hub.md", 51)] }))
            .Code.ShouldBe(VaultErrorCode.InvalidArgument);
    }

    [Fact]
    public void An_empty_path_list_means_the_argument_was_omitted() =>
        _vault.Lint.Lint(new LintQuery { Paths = [] }).Items.ShouldBe(_vault.Lint.Lint(new LintQuery()).Items);

    [Fact]
    public void A_named_note_that_cannot_be_read_is_listed_as_unexamined()
    {
        var result = _vault.Lint.Lint(new LintQuery { Paths = ["legacy.md"] });
        result.Items.ShouldBeEmpty();
        result.UnexaminedFiles.ShouldContain("legacy.md");
    }
}
