namespace Knapper.Core;

/// <summary>
/// The locked tool NAMES as clients see them. Lives in Core because two
/// assemblies need them and neither may own them: <c>Knapper.Mcp</c>'s
/// ToolSurface maps them to implementing types, and <c>knapper verify --url</c>
/// asserts a deployed server exposes exactly this set — which is the whole
/// value of that check, since a partially-registered surface (see
/// ToolSurface.Resolve's overload note) answers tools/list without complaint.
///
/// A test pins this list against ToolSurface.All, which a second test pins
/// against the <c>[McpServerTool(Name = …)]</c> attributes. Three places, one
/// contract, no drift: a rename is a version bump, not a refactor.
/// There is no unconditional-write tool here and never will be (brief §15).
/// </summary>
public static class ToolNames
{
    public static readonly IReadOnlyList<string> All =
    [
        "vault_files",
        "vault_search",
        "vault_search_frontmatter",
        "vault_lint",
        "vault_backlinks",
        "vault_read",
        "vault_batch_read",
        "vault_stat",
        "vault_edit",
        "vault_append",
        "vault_create",
        "vault_mkdir",
        "vault_move",
        "vault_delete",
        "vault_batch",
        "vault_download_prepare",
        "vault_upload_prepare",
        "vault_upload_commit",
        "vault_upload_status",
    ];

    /// <summary>
    /// The subset a read-only deployment (<c>Mcp:ReadOnly</c>) serves: the
    /// tools whose <c>[McpServerTool]</c> declares <c>ReadOnly = true</c>.
    /// The server DERIVES its set from those attributes; this list exists for
    /// the same reason <see cref="All"/> does — <c>knapper verify
    /// --expect-read-only</c> asserts a deployed surface from another
    /// assembly — and a test holds the two in lockstep.
    /// </summary>
    public static readonly IReadOnlyList<string> ReadOnly =
    [
        "vault_files",
        "vault_search",
        "vault_search_frontmatter",
        "vault_lint",
        "vault_backlinks",
        "vault_read",
        "vault_batch_read",
        "vault_stat",
        // NOT vault_download_prepare: it is declared a writer on purpose —
        // byte export is not safe on a restricted surface (transfer-grants §13).
        "vault_upload_prepare",
        "vault_upload_status",
    ];
}
