const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Change = struct {
    status: []const u8,
    path: []const u8,
    old_path: ?[]const u8 = null,
};

pub const ReadNew = struct {
    context: ?*anyopaque = null,
    read: *const fn (?*anyopaque, []const u8) anyerror!?[]const u8 = missing,

    fn missing(_: ?*anyopaque, _: []const u8) anyerror!?[]const u8 {
        return null;
    }
};

pub const guarded_files = [_][]const u8{
    "src/server/features/policies/routes.ts",
    "src/server/features/policies/proposals.ts",
    "src/server/features/policies/resolve.ts",
    "src/server/features/runtimes/launch.ts",
    "src/server/features/runtimes/decide.ts",
    "src/server/features/orgs/roles.ts",
    "src/server/features/orgs/routes-kit.ts",
    "src/main.ts",
    "src/server/db/migrations.ts",
    "src/server/config.ts",
    "scripts/guard-hook.ts",
    ".dependency-cruiser.cjs",
    "biome.json",
    "lefthook.yml",
    "src/server/http.ts",
    "src/server/origin-app.ts",
    "src/server/packaged.ts",
    "src/server/acp-adapter.ts",
    "package.json",
    "bun.lock",
    "bunfig.toml",
    "scripts/build.ts",
};

const guarded_dirs = [_][]const u8{
    "src/server/features/guard", "src/server/features/auth", "src/server/features/federation",
    "src/server/features/oauth", "src/server/features/mcp",  "src/server/features/selfupdate",
    "zig/src/auth",              "zig/src/guard",            "zig/src/federation",
    "zig/src/mcp",               "zig/src/selfupdate",       "zig/src/http",
    "zig/src/policies",          "zig/src/orgs",             "zig/src/runtimes",
    "zig/src/agents",            "zig/src/deploy",           "zig/src/db",
    "zig/src/integrations",      "zig/vendor",
};

const native_files = [_][]const u8{
    "zig/src/main.zig",        "zig/src/hook_main.zig",   "zig/src/mcp_stdio_main.zig",      "zig/src/app.zig",
    "zig/src/config.zig",      "zig/src/json.zig",        "zig/src/ids.zig",                 "zig/src/errors.zig",
    "zig/src/events.zig",      "zig/src/git.zig",         "zig/src/parity.zig",              "zig/src/health.zig",
    "zig/build.zig",           "zig/build.zig.zon",       "contract/onboarding-guides.json", "zig/src/native-notices.txt",
    "contract/mcp-tools.json", "ui/vite.config.ts",       "ui/biome.json",                   "ui/bun.lock",
    "ui/index.html",           "zig/src/laya/client.zig", "zig/src/laya/breaker.zig",        "zig/src/fs_identity.zig",
};

const migration_terms = [_][]const u8{
    "approvals",      "sessions",    "passkey",         "grants",          "tokens",         "users",       "members",     "polic",
    "peers",          "fed_invites", "oidc_",           "oauth_",          "recovery_codes", "email_codes", "enrollments", "challenges",
    "notify_targets", "instance",    "update_requests", "deploy_requests",
};

pub fn normalise(arena: Allocator, path: []const u8) ![]const u8 {
    const folded = try arena.dupe(u8, path);
    defer arena.free(folded);
    for (folded) |*byte| byte.* = if (byte.* == '\\') '/' else std.ascii.toLower(byte.*);
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(arena);
    var segments = std.mem.splitScalar(u8, folded, '/');
    while (segments.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) {
            if (parts.items.len != 0) _ = parts.pop();
        } else try parts.append(arena, segment);
    }
    const start: usize = if (parts.items.len != 0 and std.mem.eql(u8, parts.items[0], "code")) 1 else 0;
    return std.mem.join(arena, "/", parts.items[start..]);
}

fn under(path: []const u8, dir: []const u8) bool {
    return std.mem.eql(u8, path, dir) or (path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/');
}

fn disguised(path: []const u8) bool {
    for (path) |byte| if (byte < 32 or byte > 126) return true;
    var segments = std.mem.tokenizeAny(u8, path, "/\\");
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) continue;
        if (segment[segment.len - 1] == '.' or segment[segment.len - 1] == ' ') return true;
    }
    return false;
}

fn stripExtension(path: []const u8, extensions: []const []const u8) []const u8 {
    for (extensions) |extension| if (std.mem.endsWith(u8, path, extension)) return path[0 .. path.len - extension.len];
    return path;
}

fn guarded(arena: Allocator, path: []const u8) !bool {
    if (disguised(path)) return true;
    const norm = try normalise(arena, path);
    defer arena.free(norm);
    var segments = std.mem.splitScalar(u8, norm, '/');
    var base: []const u8 = "";
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, "node_modules")) return true;
        base = segment;
    }
    if (std.mem.startsWith(u8, base, "tsconfig")) return true;
    for ([_][]const u8{ "package.json", "jsconfig.json", "bunfig.toml" }) |name| if (std.mem.eql(u8, base, name)) return true;
    for (guarded_dirs) |dir| if (under(norm, dir)) return true;
    for (native_files) |file| if (std.mem.eql(u8, norm, file)) return true;
    const shadow = stripExtension(norm, &.{ ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".mts", ".cts", ".json" });
    if (std.mem.eql(u8, shadow, "ui/vite.config")) return true;
    for (guarded_files) |file| {
        if (std.mem.eql(u8, norm, file)) return true;
        const stem = stripExtension(file, &.{ ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs" });
        if (stem.len != file.len and std.mem.eql(u8, shadow, stem)) return true;
    }
    return std.mem.indexOf(u8, norm, "sandbox") != null or std.mem.indexOf(u8, norm, "srt") != null;
}

fn isSql(arena: Allocator, path: []const u8) !bool {
    const norm = try normalise(arena, path);
    defer arena.free(norm);
    return under(norm, "src/server/db") and std.mem.endsWith(u8, norm, ".sql");
}

fn sensitiveMigration(arena: Allocator, change: Change, read_new: ReadNew) !bool {
    if (change.old_path) |old_path| if (try isSql(arena, old_path)) return true;
    if (!try isSql(arena, change.path)) return false;
    if (std.mem.startsWith(u8, change.status, "D")) return true;
    const text = (try read_new.read(read_new.context, change.path)) orelse return true;
    for (migration_terms) |term| {
        if (text.len < term.len) continue;
        for (0..text.len - term.len + 1) |offset| {
            if (std.ascii.eqlIgnoreCase(text[offset .. offset + term.len], term)) return true;
        }
    }
    return false;
}

fn appendUnique(arena: Allocator, flagged: *std.ArrayList([]const u8), path: []const u8) !void {
    for (flagged.items) |existing| if (std.mem.eql(u8, existing, path)) return;
    try flagged.append(arena, try arena.dupe(u8, path));
}

pub fn classify(arena: Allocator, changes: []const Change, read_new: ReadNew) ![]const []const u8 {
    var flagged: std.ArrayList([]const u8) = .empty;
    for (changes) |change| {
        if (try guarded(arena, change.path)) try appendUnique(arena, &flagged, change.path);
        if (change.old_path) |old_path| {
            if (try guarded(arena, old_path)) try appendUnique(arena, &flagged, old_path);
        }
        if (try sensitiveMigration(arena, change, read_new)) try appendUnique(arena, &flagged, change.path);
    }
    return flagged.toOwnedSlice(arena);
}
