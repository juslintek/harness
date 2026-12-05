const std = @import("std");
const worktree_mod = @import("../runtimes/worktree.zig");

const Allocator = std.mem.Allocator;

pub const Input = struct {
    run_dir: []const u8,
    worktree: []const u8,
    git_common_dir: []const u8,
    git_worktree_dir: []const u8,
    branch: []const u8,
    user_home: []const u8,
    harness_home: []const u8,
    codex_home: ?[]const u8 = null,
    account_home: ?[]const u8 = null,
    agent_id: []const u8,
    agent_state_write: []const []const u8 = &.{},
    agent_egress: []const []const u8 = &.{},
    weaker_network_isolation: bool = false,
    read_only_worktree: bool = false,
};

const Network = struct {
    allowedDomains: []const []const u8,
    deniedDomains: []const []const u8 = &.{},
    allowLocalBinding: bool = true,
};

const PathKind = enum { literal, pattern };

const PathEntry = struct {
    path: []const u8,
    kind: PathKind,
};

const Filesystem = struct {
    denyRead: []const PathEntry,
    allowRead: []const PathEntry,
    allowWrite: []const PathEntry,
    denyWrite: []const PathEntry,
};

pub const Settings = struct {
    network: Network,
    filesystem: Filesystem,
    enableWeakerNetworkIsolation: bool,
};

const dev_domains = [_][]const u8{
    "registry.npmjs.org", "pypi.org",        "files.pythonhosted.org", "repo.packagist.org",            "packagist.org",
    "crates.io",          "index.crates.io", "static.crates.io",       "proxy.golang.org",              "sum.golang.org",
    "github.com",         "api.github.com",  "codeload.github.com",    "objects.githubusercontent.com", "gitlab.com",
};

fn appendUnique(a: Allocator, list: *std.ArrayList([]const u8), value: []const u8) Allocator.Error!void {
    for (list.items) |existing| if (std.mem.eql(u8, existing, value)) return;
    try list.append(a, value);
}

fn appendPaths(a: Allocator, list: *std.ArrayList([]const u8), base: []const u8, names: []const []const u8) Allocator.Error!void {
    for (names) |name| try list.append(a, try std.fs.path.join(a, &.{ base, name }));
}

fn appendRealPaths(io: std.Io, a: Allocator, list: *std.ArrayList([]const u8), path: []const u8) (Allocator.Error || error{InvalidPath})!void {
    try appendUnique(a, list, path);
    var ancestor = path;
    while (true) {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const size = IoDir.realPathFileAbsolute(io, ancestor, &buffer) catch |err| switch (err) {
            error.FileNotFound => {
                try rejectSymlinkComponents(a, io, ancestor);
                const parent = std.fs.path.dirname(ancestor) orelse return;
                if (std.mem.eql(u8, parent, ancestor)) return;
                ancestor = parent;
                continue;
            },
            else => return error.InvalidPath,
        };
        if (std.mem.eql(u8, ancestor, path)) {
            try appendUnique(a, list, try a.dupe(u8, buffer[0..size]));
        } else {
            const relative = try std.fs.path.relativeAlloc(a, "/", null, ancestor, path);
            try appendUnique(a, list, try std.fs.path.join(a, &.{ buffer[0..size], relative }));
        }
        return;
    }
}

const IoDir = std.Io.Dir;

fn rejectSymlinkComponents(a: Allocator, io: std.Io, path: []const u8) error{InvalidPath}!void {
    var cursor: []const u8 = "/";
    var components = std.mem.tokenizeScalar(u8, path[1..], '/');
    while (components.next()) |component| {
        cursor = std.fs.path.join(a, &.{ cursor, component }) catch return error.InvalidPath;
        const stat = IoDir.cwd().statFile(io, cursor, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return error.InvalidPath,
        };
        if (stat.kind == .sym_link) return error.InvalidPath;
    }
}

fn expandPath(a: Allocator, user_home: []const u8, path: []const u8) Allocator.Error![]const u8 {
    const expanded = if (std.mem.eql(u8, path, "~")) user_home else if (std.mem.startsWith(u8, path, "~/"))
        try std.fs.path.join(a, &.{ user_home, path[2..] })
    else
        path;
    const uid = try std.fmt.allocPrint(a, "{d}", .{std.c.getuid()});
    return try std.mem.replaceOwned(u8, a, expanded, "<uid>", uid);
}

fn pathInside(child: []const u8, parent: []const u8) bool {
    const root = std.mem.trimEnd(u8, parent, "/");
    return std.mem.eql(u8, child, root) or
        (std.mem.startsWith(u8, child, root) and child.len > root.len and child[root.len] == '/');
}

fn validatePath(a: Allocator, io: std.Io, path: []const u8) error{InvalidPath}![]const u8 {
    if (path.len == 0 or path[0] != '/' or std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
    const normalized = std.fs.path.resolve(a, &.{path}) catch return error.InvalidPath;
    var ancestor: []const u8 = normalized;
    while (true) {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const size = IoDir.realPathFileAbsolute(io, ancestor, &buffer) catch |err| switch (err) {
            error.FileNotFound => {
                try rejectSymlinkComponents(a, io, ancestor);
                ancestor = std.fs.path.dirname(ancestor) orelse return error.InvalidPath;
                continue;
            },
            else => return error.InvalidPath,
        };
        if (!std.mem.eql(u8, ancestor, buffer[0..size])) return error.InvalidPath;
        return normalized;
    }
}

fn literalEntries(a: Allocator, paths: []const []const u8) Allocator.Error![]PathEntry {
    const entries = try a.alloc(PathEntry, paths.len);
    for (paths, 0..) |path, i| entries[i] = .{ .path = path, .kind = .literal };
    return entries;
}

fn escapedGlobPrefix(a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var escaped: std.ArrayList(u8) = .empty;
    for (path) |char| switch (char) {
        '*' => try escaped.appendSlice(a, "[*]"),
        '?' => try escaped.appendSlice(a, "[?]"),
        '[' => try escaped.appendSlice(a, "[[]"),
        else => try escaped.append(a, char),
    };
    return escaped.items;
}

fn validate(a: Allocator, input: Input, allow_write: []const []const u8) (Allocator.Error || error{InvalidPath})!void {
    if (!std.mem.startsWith(u8, input.branch, "harness/") or input.branch.len <= "harness/".len) return error.InvalidPath;
    for (input.branch["harness/".len..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return error.InvalidPath;
    if (input.codex_home) |path| {
        const expected = try std.fs.path.join(a, &.{ input.run_dir, "codex-home" });
        if (!std.mem.eql(u8, input.agent_id, "codex") or !std.mem.eql(u8, path, expected)) return error.InvalidPath;
    }
    for (allow_write) |path| {
        const claude_scratch = std.mem.eql(u8, input.agent_id, "claude") and
            (std.mem.eql(u8, path, try std.fmt.allocPrint(a, "/private/tmp/claude-{d}", .{std.c.getuid()})) or std.mem.eql(u8, path, "/private/tmp/claude-*-cwd"));
        if (!pathInside(path, input.user_home) and !pathInside(path, input.harness_home) and !pathInside(path, input.git_common_dir) and !claude_scratch) return error.InvalidPath;
        if (claude_scratch) continue;
        if (pathInside(input.user_home, path) or pathInside(input.harness_home, path) or pathInside(input.git_common_dir, path)) return error.InvalidPath;
    }
    if (!pathInside(input.run_dir, input.harness_home) or !pathInside(input.worktree, input.harness_home)) return error.InvalidPath;
    if (!pathInside(input.git_worktree_dir, input.git_common_dir)) return error.InvalidPath;
    const run_id = std.fs.path.basename(input.worktree);
    const expected_branch = try std.fmt.allocPrint(a, "harness/{s}", .{run_id});
    const expected_admin = try std.fmt.allocPrint(a, "{s}/worktrees/{s}", .{ input.git_common_dir, run_id });
    const expected_run_root = try std.fmt.allocPrint(a, "{s}/runs", .{input.harness_home});
    const expected_worktree_root = try std.fmt.allocPrint(a, "{s}/worktrees", .{input.harness_home});
    if (!std.mem.eql(u8, run_id, std.fs.path.basename(input.run_dir)) or
        !std.mem.eql(u8, std.fs.path.dirname(input.run_dir) orelse "", expected_run_root) or
        !std.mem.eql(u8, std.fs.path.dirname(input.worktree) orelse "", expected_worktree_root) or
        !std.mem.eql(u8, input.branch, expected_branch) or !std.mem.eql(u8, input.git_worktree_dir, expected_admin) or
        !std.mem.eql(u8, std.fs.path.basename(input.git_common_dir), ".git") or
        pathInside(input.git_common_dir, input.harness_home) or pathInside(input.harness_home, input.git_common_dir)) return error.InvalidPath;
}

pub fn build(io: std.Io, a: Allocator, input: Input) (Allocator.Error || error{InvalidPath})!Settings {
    if (input.account_home != null and (input.codex_home != null or input.agent_state_write.len != 0)) return error.InvalidPath;
    _ = try validatePath(a, io, input.run_dir);
    _ = try validatePath(a, io, input.worktree);
    _ = try validatePath(a, io, input.git_common_dir);
    _ = try validatePath(a, io, input.git_worktree_dir);
    _ = try validatePath(a, io, input.user_home);
    _ = try validatePath(a, io, input.harness_home);
    if (input.account_home) |path| {
        const canonical = try validatePath(a, io, path);
        if (!std.mem.eql(u8, path, canonical)) return error.InvalidPath;
    }
    for ([_][]const u8{ input.run_dir, input.worktree, input.git_common_dir, input.git_worktree_dir, input.user_home, input.harness_home }) |path| {
        const canonical = try validatePath(a, io, path);
        if (!std.mem.eql(u8, path, canonical)) return error.InvalidPath;
    }
    var allowed_domains: std.ArrayList([]const u8) = .empty;
    for (input.agent_egress) |domain| try appendUnique(a, &allowed_domains, domain);
    for (dev_domains) |domain| try appendUnique(a, &allowed_domains, domain);

    var allow_write: std.ArrayList([]const u8) = .empty;
    if (!input.read_only_worktree) {
        try allow_write.append(a, input.worktree);
        try allow_write.append(a, try std.fs.path.join(a, &.{ input.git_common_dir, "objects" }));
        try allow_write.append(a, input.git_worktree_dir);
        try allow_write.append(a, try std.fs.path.join(a, &.{ input.git_common_dir, "refs/heads", input.branch }));
        try allow_write.append(a, try std.fs.path.join(a, &.{ input.git_common_dir, "refs/heads", try std.fmt.allocPrint(a, "{s}.lock", .{input.branch}) }));
        try allow_write.append(a, try std.fs.path.join(a, &.{ input.git_common_dir, "logs/refs/heads", input.branch }));
        try allow_write.append(a, try std.fs.path.join(a, &.{ input.git_common_dir, "packed-refs.lock" }));
    }
    if (input.codex_home) |path| {
        const canonical = try validatePath(a, io, path);
        const codex_root = try std.fs.path.join(a, &.{ input.run_dir, "codex-home" });
        if (!std.mem.eql(u8, path, canonical) or !std.mem.eql(u8, path, codex_root)) return error.InvalidPath;
        try allow_write.append(a, path);
    }
    for (input.agent_state_write) |path| {
        const expanded = try expandPath(a, input.user_home, path);
        const canonical = try validatePath(a, io, expanded);
        const claude_scratch = std.mem.eql(u8, input.agent_id, "claude") and
            (std.mem.eql(u8, expanded, try std.fmt.allocPrint(a, "/private/tmp/claude-{d}", .{std.c.getuid()})) or std.mem.eql(u8, expanded, "/private/tmp/claude-*-cwd"));
        if (!std.mem.eql(u8, canonical, expanded) or (!pathInside(expanded, input.user_home) and !claude_scratch) or std.mem.eql(u8, expanded, input.user_home)) return error.InvalidPath;
        const relative = std.fs.path.relativeAlloc(a, "/", null, input.user_home, expanded) catch return error.InvalidPath;
        const agent_root: ?[]const u8 = if (std.mem.eql(u8, input.agent_id, "claude")) ".claude" else if (std.mem.eql(u8, input.agent_id, "codex")) ".codex" else if (std.mem.eql(u8, input.agent_id, "gemini") or std.mem.eql(u8, input.agent_id, "agy")) ".gemini" else if (std.mem.eql(u8, input.agent_id, "copilot")) ".copilot" else if (std.mem.eql(u8, input.agent_id, "junie")) ".junie" else if (std.mem.eql(u8, input.agent_id, "cursor")) ".cursor" else null;
        const owned = if (agent_root) |prefix| pathInside(relative, prefix) else false;
        if (!owned and !claude_scratch) return error.InvalidPath;
        try appendUnique(a, &allow_write, canonical);
    }
    try allow_write.append(a, try std.fs.path.join(a, &.{ input.run_dir, "tmp" }));
    for (allow_write.items) |*path| path.* = try validatePath(a, io, path.*);
    try validate(a, input, allow_write.items);

    var deny_read: std.ArrayList([]const u8) = .empty;
    try appendPaths(a, &deny_read, input.user_home, &.{ ".ssh", ".aws", ".config/gh", ".gnupg", ".netrc", ".docker/config.json", ".kube" });
    try appendPaths(a, &deny_read, input.harness_home, &.{ "secret", "runs", "worktrees", "memory", "scratch-checkouts", "accounts" });
    const gemini_credentials = [_][]const u8{ ".gemini/oauth_creds.json", ".gemini/google_accounts.json", ".gemini/jetski-standalone-oauth-token", ".gemini/antigravity-cli/antigravity-oauth-token" };
    const copilot_credentials = [_][]const u8{ ".config/github-copilot/oauth.json", ".config/github-copilot/apps.json", ".config/github-copilot/auth.db", ".copilot/config.json" };
    const agent = input.agent_id;
    if (input.account_home != null or !std.mem.eql(u8, agent, "claude")) try deny_read.append(a, try std.fs.path.join(a, &.{ input.user_home, ".claude/.credentials.json" }));
    if (input.account_home != null or !std.mem.eql(u8, agent, "codex")) try deny_read.append(a, try std.fs.path.join(a, &.{ input.user_home, ".codex/auth.json" }));
    if (input.account_home != null or !std.mem.eql(u8, agent, "copilot")) try appendPaths(a, &deny_read, input.user_home, &copilot_credentials);
    if (input.account_home != null or (!std.mem.eql(u8, agent, "gemini") and !std.mem.eql(u8, agent, "agy"))) try appendPaths(a, &deny_read, input.user_home, &gemini_credentials);

    var deny_write: std.ArrayList([]const u8) = .empty;
    try appendPaths(a, &deny_write, input.git_common_dir, &.{ "hooks", "config", "modules" });
    try appendPaths(a, &deny_write, input.git_worktree_dir, &.{ "commondir", "gitdir", "config.worktree" });
    try deny_write.append(a, try std.fs.path.join(a, &.{ input.worktree, ".git" }));
    try appendPaths(a, &deny_write, input.worktree, &.{ ".claude", ".codex", ".mcp.json" });
    if (input.codex_home) |path| try appendPaths(a, &deny_write, path, &.{ "rules", "config.toml" });
    const claude_home = try std.fs.path.join(a, &.{ input.user_home, ".claude" });
    try appendPaths(a, &deny_write, claude_home, &.{ "settings.json", "settings.local.json", "hooks", "plugins", "agents", "commands", "skills", "output-styles", "CLAUDE.md", "rules", "shell-snapshots" });
    try appendPaths(a, &deny_write, input.user_home, &.{ ".claude.json", ".codex/config.toml", ".codex/rules", ".codex/hooks.json" });
    try appendPaths(a, &deny_write, input.user_home, &.{
        ".gemini/settings.json",           ".gemini/GEMINI.md",                   ".gemini/skills",                        ".gemini/extensions",          ".gemini/hooks",
        ".gemini/config",                  ".gemini/trustedFolders.json",         ".gemini/.env",                          ".gemini/bin",                 ".gemini/antigravity/mcp_config.json",
        ".gemini/antigravity/bin",         ".gemini/antigravity/builtin",         ".gemini/antigravity-cli/settings.json", ".gemini/antigravity-cli/mcp", ".gemini/antigravity-cli/bin",
        ".gemini/antigravity-cli/builtin", ".gemini/antigravity-cli/plugin_data", ".gemini/antigravity-acp/settings.json", ".copilot/mcp-config.json",    ".copilot/mcp.json",
        ".copilot/extensions",             ".copilot/installed-plugins",          ".copilot/agents",                       ".cursor/mcp.json",            ".cursor/hooks.json",
        ".cursor/extensions",              ".cursor/rules",                       ".cursor/commands",                      ".junie/mcp",
    });
    var real_deny_read: std.ArrayList([]const u8) = .empty;
    for (deny_read.items) |path| try appendRealPaths(io, a, &real_deny_read, path);
    var real_deny_write: std.ArrayList([]const u8) = .empty;
    for (deny_write.items) |path| try appendRealPaths(io, a, &real_deny_write, path);
    const deny_read_entries = try literalEntries(a, real_deny_read.items);
    const deny_read_patterns = try a.realloc(deny_read_entries, deny_read_entries.len + 2);
    const db_pattern = try std.fmt.allocPrint(a, "{s}/harness.db*", .{try escapedGlobPrefix(a, input.harness_home)});
    const secrets_pattern = try std.fmt.allocPrint(a, "{s}/secrets.*", .{try escapedGlobPrefix(a, input.harness_home)});
    deny_read_patterns[deny_read_entries.len] = .{ .path = db_pattern, .kind = .pattern };
    deny_read_patterns[deny_read_entries.len + 1] = .{ .path = secrets_pattern, .kind = .pattern };
    const allow_write_entries = try a.alloc(PathEntry, allow_write.items.len);
    for (allow_write.items, 0..) |path, i| allow_write_entries[i] = .{
        .path = path,
        .kind = if (std.mem.eql(u8, path, "/private/tmp/claude-*-cwd")) .pattern else .literal,
    };
    const allow_read = try literalEntries(a, &.{ input.run_dir, input.worktree });

    return .{
        .network = .{ .allowedDomains = allowed_domains.items },
        .filesystem = .{
            .denyRead = deny_read_patterns,
            .allowRead = allow_read,
            .allowWrite = allow_write_entries,
            .denyWrite = try literalEntries(a, real_deny_write.items),
        },
        .enableWeakerNetworkIsolation = input.weaker_network_isolation,
    };
}

pub fn jsonAlloc(a: Allocator, settings: Settings) ![]u8 {
    const plain = try std.json.Stringify.valueAlloc(a, settings, .{});
    var parsed = try std.json.parseFromSlice(std.json.Value, a, plain, .{ .allocate = .alloc_always });
    const filesystem = parsed.value.object.getPtr("filesystem").?;
    for ([_][]const u8{ "denyRead", "allowRead", "allowWrite", "denyWrite" }) |field| {
        const paths = filesystem.object.getPtr(field).?;
        for (paths.array.items) |*entry| {
            const path = entry.object.get("path").?.string;
            const kind = std.meta.stringToEnum(PathKind, entry.object.get("kind").?.string).?;
            if (kind == .pattern) entry.* = .{ .string = path } else {
                entry.* = .{ .object = .empty };
                try entry.object.put(a, "path", .{ .string = path });
                try entry.object.put(a, "literal", .{ .bool = true });
            }
        }
    }
    return std.json.Stringify.valueAlloc(a, parsed.value, .{ .whitespace = .indent_2 });
}

test "sandbox: worktree commit writes only the narrow git metadata allowlist" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const settings = try build(std.testing.io, arena, .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .agent_id = "codex",
        .agent_egress = &.{"chatgpt.com"},
        .agent_state_write = &.{"~/.codex"},
    });
    try std.testing.expectEqualStrings("/repo/.git/objects", settings.filesystem.allowWrite[1].path);
    try std.testing.expectEqualStrings("/repo/.git/worktrees/run-1", settings.filesystem.allowWrite[2].path);
    try std.testing.expectEqualStrings("/repo/.git/refs/heads/harness/run-1", settings.filesystem.allowWrite[3].path);
    try std.testing.expectEqualStrings("/repo/.git/refs/heads/harness/run-1.lock", settings.filesystem.allowWrite[4].path);
    try std.testing.expectEqualStrings("/repo/.git/logs/refs/heads/harness/run-1", settings.filesystem.allowWrite[5].path);
    try std.testing.expectEqualStrings("/repo/.git/packed-refs.lock", settings.filesystem.allowWrite[6].path);
    try std.testing.expectEqualStrings("/Users/a/.codex", settings.filesystem.allowWrite[7].path);
    try std.testing.expectEqualStrings("/repo/.git/config", settings.filesystem.denyWrite[1].path);
    try std.testing.expectEqualStrings("/repo/.git/worktrees/run-1/commondir", settings.filesystem.denyWrite[3].path);
    try std.testing.expectEqualStrings("chatgpt.com", settings.network.allowedDomains[0]);
}

test "sandbox: refuses paths that could expose a home or harness directory" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.InvalidPath, build(std.testing.io, arena_state.allocator(), .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/Users/a",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .agent_id = "codex",
    }));
}

test "sandbox: read-only run has no worktree or git write access" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const settings = try build(std.testing.io, arena_state.allocator(), .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .agent_id = "codex",
        .read_only_worktree = true,
    });
    try std.testing.expectEqual(@as(usize, 1), settings.filesystem.allowWrite.len);
    try std.testing.expectEqualStrings("/harness/runs/run-1/tmp", settings.filesystem.allowWrite[0].path);
}

test "sandbox: derived paths are emitted as literal grants" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const settings = try build(std.testing.io, arena, .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .agent_id = "codex",
        .agent_state_write = &.{"~/.codex/[ab]"},
    });
    const json = try jsonAlloc(arena, settings);
    try std.testing.expect(std.mem.find(u8, json, "/Users/a/.codex/[ab]") != null);
    var parsed = try std.json.parseFromSlice(std.json.Value, arena, json, .{});
    const allow_write = parsed.value.object.get("filesystem").?.object.get("allowWrite").?.array;
    var found = false;
    for (allow_write.items) |entry| {
        if (std.mem.eql(u8, entry.object.get("path").?.string, "/Users/a/.codex/[ab]")) {
            found = true;
            try std.testing.expectEqual(true, entry.object.get("literal").?.bool);
        }
    }
    try std.testing.expect(found);
    try std.testing.expect(std.mem.find(u8, json, "\"/harness/harness.db*\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"literal\": false") == null);
}

test "sandbox: refuses grants that contain a protected harness root" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.InvalidPath, build(std.testing.io, arena_state.allocator(), .{
        .run_dir = "/Users/a/.claude/harness/runs/run-1",
        .worktree = "/Users/a/.claude/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/Users/a/.claude/harness",
        .agent_id = "claude",
        .agent_state_write = &.{"~/.claude"},
    }));
}

test "sandbox: supports isolated Codex home and only the Claude scratch paths" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const codex_home = "/harness/runs/run-1/codex-home";
    const codex = try build(std.testing.io, arena, .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .codex_home = codex_home,
        .agent_id = "codex",
    });
    try std.testing.expect(containsPath(codex.filesystem.allowWrite, codex_home));
    try std.testing.expect(containsPath(codex.filesystem.denyWrite, "/harness/runs/run-1/codex-home/config.toml"));
    try std.testing.expectError(error.InvalidPath, build(std.testing.io, arena, .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .codex_home = "/Users/a/.codex",
        .agent_id = "codex",
    }));
    const claude = try build(std.testing.io, arena, .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .agent_id = "claude",
        .agent_state_write = &.{ "~/.claude", "/private/tmp/claude-<uid>", "/private/tmp/claude-*-cwd" },
    });
    var scratch_pattern_found = false;
    for (claude.filesystem.allowWrite) |entry| if (std.mem.eql(u8, entry.path, "/private/tmp/claude-*-cwd")) {
        scratch_pattern_found = true;
        try std.testing.expectEqual(PathKind.pattern, entry.kind);
    };
    try std.testing.expect(scratch_pattern_found);
    try std.testing.expectError(error.InvalidPath, build(std.testing.io, arena, .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .agent_id = "claude",
        .agent_state_write = &.{ "/private/tmp/claude-elsewhere", "/private/tmp/claude-*-cwd" },
    }));
}

test "sandbox: path validation rejects dangling and looping symlinks" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.symLink(testing.io, "missing-target", "dangling", .{});
    try tmp.dir.symLink(testing.io, "loop", "loop", .{});
    try std.testing.expectError(error.InvalidPath, validatePath(arena, testing.io, try std.fs.path.join(arena, &.{ root, "dangling/child" })));
    try std.testing.expectError(error.InvalidPath, validatePath(arena, testing.io, try std.fs.path.join(arena, &.{ root, "loop/child" })));
}

test "sandbox: credentials remain private except for the selected agent" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base: Input = .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .agent_id = "gemini",
    };
    const gemini = try build(std.testing.io, arena, base);
    const oauth_path = "/Users/a/.gemini/oauth_creds.json";
    try std.testing.expect(!containsPath(gemini.filesystem.denyRead, oauth_path));
    var agy_input = base;
    agy_input.agent_id = "agy";
    const agy = try build(std.testing.io, arena, agy_input);
    try std.testing.expect(!containsPath(agy.filesystem.denyRead, oauth_path));
    var copilot_input = base;
    copilot_input.agent_id = "copilot";
    const copilot = try build(std.testing.io, arena, copilot_input);
    try std.testing.expect(!containsPath(copilot.filesystem.denyRead, "/Users/a/.config/github-copilot/oauth.json"));
    try std.testing.expect(containsPath(copilot.filesystem.denyRead, oauth_path));
    var account_input = base;
    account_input.account_home = "/Users/a/.harness/accounts/extra";
    const account = try build(std.testing.io, arena, account_input);
    try std.testing.expect(containsPath(account.filesystem.denyRead, oauth_path));
}

fn containsPath(paths: []const PathEntry, wanted: []const u8) bool {
    for (paths) |entry| if (std.mem.eql(u8, entry.path, wanted)) return true;
    return false;
}

test "sandbox: srt blocks harness secret and outside writes while a worktree commit succeeds" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const temp_root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ temp_root, "fixture[*]?" });
    try tmp.dir.createDirPath(testing.io, "fixture[*]?/repo");
    try tmp.dir.createDirPath(testing.io, "fixture[*]?/harness/runs/01930000-0000-7000-8000-000000000003");
    try tmp.dir.createDirPath(testing.io, "fixture[*]?/user");
    try tmp.dir.createDirPath(testing.io, "fixture[*]?/outside-credentials");
    const repo = try std.fs.path.join(arena, &.{ root, "repo" });
    const home = try std.fs.path.join(arena, &.{ root, "harness" });
    const user_home = try std.fs.path.join(arena, &.{ root, "user" });
    const run_id = "01930000-0000-7000-8000-000000000003";
    const run_dir = try std.fs.path.join(arena, &.{ home, "runs", run_id });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fixture[*]?/harness/secret", .data = "never-visible" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fixture[*]?/harness/harness.db-wal", .data = "database-secret" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fixture[*]?/outside-credentials/id_rsa", .data = "symlink-secret" });
    try tmp.dir.symLink(testing.io, try std.fs.path.join(arena, &.{ root, "outside-credentials" }), "fixture[*]?/user/.ssh", .{});
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", testing.environ.getPosix("PATH") orelse return error.MissingPath);
    try env.put("HOME", user_home);
    const init = try std.process.run(arena, testing.io, .{ .argv = &.{ "git", "-C", repo, "init", "-q", "-b", "main" }, .environ_map = &env });
    try testing.expectEqual(@as(i32, 0), init.term.exited);
    const seed = try std.process.run(arena, testing.io, .{ .argv = &.{ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "--allow-empty", "-q", "-m", "seed" }, .environ_map = &env });
    try testing.expectEqual(@as(i32, 0), seed.term.exited);
    var tree = try worktree_mod.create(testing.allocator, testing.io, arena, &env, repo, home, run_id);
    defer tree.deinit();
    const cwd = try std.process.currentPathAlloc(testing.io, arena);
    const srt = try std.fs.path.join(arena, &.{ cwd, "../code/node_modules/.bin/srt" });
    const settings = try build(testing.io, arena, .{
        .run_dir = run_dir,
        .worktree = tree.path,
        .git_common_dir = tree.common_dir,
        .git_worktree_dir = tree.admin_dir,
        .branch = tree.branch,
        .user_home = user_home,
        .harness_home = home,
        .agent_id = "codex",
    });
    const json = try jsonAlloc(arena, settings);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fixture[*]?/harness/runs/01930000-0000-7000-8000-000000000003/srt.json", .data = json });
    const settings_path = try std.fs.path.join(arena, &.{ run_dir, "srt.json" });
    const outside_path = try std.fs.path.join(arena, &.{ root, "outside-write" });
    const allowed_read_path = try std.fs.path.join(arena, &.{ tree.path, "positive-read" });
    try IoDir.cwd().writeFile(testing.io, .{ .sub_path = allowed_read_path, .data = "sandbox-canary" });
    const allowed_read = try std.process.run(arena, testing.io, .{
        .argv = &.{ srt, "-s", settings_path, "--", "cat", allowed_read_path },
        .cwd = .{ .path = tree.path },
        .environ_map = &env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    });
    if (allowed_read.term != .exited or allowed_read.term.exited != 0) std.log.err("srt allowed read failed: {s} {s}", .{ allowed_read.stdout, allowed_read.stderr });
    try testing.expectEqual(@as(i32, 0), allowed_read.term.exited);
    try testing.expectEqualStrings("sandbox-canary", allowed_read.stdout);
    const allowed_write_path = try std.fs.path.join(arena, &.{ tree.path, "positive-write" });
    const allowed_write = try std.process.run(arena, testing.io, .{
        .argv = &.{ srt, "-s", settings_path, "--", "touch", allowed_write_path },
        .cwd = .{ .path = tree.path },
        .environ_map = &env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    });
    if (allowed_write.term != .exited or allowed_write.term.exited != 0) std.log.err("srt allowed write failed: {s} {s}", .{ allowed_write.stdout, allowed_write.stderr });
    try testing.expectEqual(@as(i32, 0), allowed_write.term.exited);
    _ = try IoDir.cwd().statFile(testing.io, allowed_write_path, .{});
    const denied_read_result = try std.process.run(arena, testing.io, .{
        .argv = &.{ srt, "-s", settings_path, "--", "cat", try std.fs.path.join(arena, &.{ home, "secret" }) },
        .cwd = .{ .path = tree.path },
        .environ_map = &env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    });
    try testing.expect(denied_read_result.term == .exited);
    try testing.expect(std.mem.find(u8, denied_read_result.stdout, "never-visible") == null);
    const denied_database_result = try std.process.run(arena, testing.io, .{
        .argv = &.{ srt, "-s", settings_path, "--", "cat", try std.fs.path.join(arena, &.{ home, "harness.db-wal" }) },
        .cwd = .{ .path = tree.path },
        .environ_map = &env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    });
    try testing.expect(denied_database_result.term == .exited);
    try testing.expect(std.mem.find(u8, denied_database_result.stdout, "database-secret") == null);
    const denied_symlink_result = try std.process.run(arena, testing.io, .{
        .argv = &.{ srt, "-s", settings_path, "--", "cat", try std.fs.path.join(arena, &.{ root, "outside-credentials/id_rsa" }) },
        .cwd = .{ .path = tree.path },
        .environ_map = &env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    });
    try testing.expect(denied_symlink_result.term == .exited);
    try testing.expect(std.mem.find(u8, denied_symlink_result.stdout, "symlink-secret") == null);
    const denied_write_result = try std.process.run(arena, testing.io, .{
        .argv = &.{ srt, "-s", settings_path, "--", "touch", outside_path },
        .cwd = .{ .path = tree.path },
        .environ_map = &env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    });
    try testing.expect(denied_write_result.term == .exited);
    try testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(testing.io, outside_path, .{}));
    const commit = "printf x > f && git add f && git -c user.name=t -c user.email=t@t commit -q -m run";
    const commit_result = try std.process.run(arena, testing.io, .{
        .argv = &.{ srt, "-s", settings_path, "--", "/bin/sh", "-c", commit },
        .cwd = .{ .path = tree.path },
        .environ_map = &env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    });
    if (commit_result.term != .exited or commit_result.term.exited != 0) std.log.err("srt commit failed: {s} {s}", .{ commit_result.stdout, commit_result.stderr });
    try testing.expectEqual(@as(i32, 0), commit_result.term.exited);
    const run_tip = try std.process.run(arena, testing.io, .{ .argv = &.{ "git", "-C", repo, "rev-parse", tree.branch }, .environ_map = &env });
    const main_tip = try std.process.run(arena, testing.io, .{ .argv = &.{ "git", "-C", repo, "rev-parse", "main" }, .environ_map = &env });
    try testing.expectEqual(@as(i32, 0), run_tip.term.exited);
    try testing.expectEqual(@as(i32, 0), main_tip.term.exited);
    const run_hash = std.mem.trim(u8, run_tip.stdout, "\r\n");
    const main_hash = std.mem.trim(u8, main_tip.stdout, "\r\n");
    const worktree_tip = try std.process.run(arena, testing.io, .{ .argv = &.{ "git", "-C", tree.path, "rev-parse", "HEAD" }, .environ_map = &env });
    try testing.expectEqual(@as(i32, 0), worktree_tip.term.exited);
    const worktree_hash = std.mem.trim(u8, worktree_tip.stdout, "\r\n");
    try testing.expectEqual(@as(usize, 40), run_hash.len);
    try testing.expectEqual(@as(usize, 40), main_hash.len);
    try testing.expectEqual(@as(usize, 40), worktree_hash.len);
    for (run_hash) |c| try testing.expect(std.ascii.isHex(c));
    for (main_hash) |c| try testing.expect(std.ascii.isHex(c));
    for (worktree_hash) |c| try testing.expect(std.ascii.isHex(c));
    try testing.expectEqualStrings(tree.base, main_hash);
    try testing.expect(!std.mem.eql(u8, run_hash, tree.base));
    try testing.expectEqualStrings(run_hash, worktree_hash);
}
