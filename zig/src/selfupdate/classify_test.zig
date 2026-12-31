const std = @import("std");
const classifier = @import("classify.zig");
const Change = classifier.Change;

fn content(context: ?*anyopaque, _: []const u8) anyerror!?[]const u8 {
    const text: *const []const u8 = @ptrCast(@alignCast(context.?));
    return text.*;
}

fn unavailable(_: ?*anyopaque, _: []const u8) anyerror!?[]const u8 {
    return error.NewFileReadFailed;
}

fn expectPaths(changes: []const Change, text: []const u8, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var sql = text;
    const flagged = try classifier.classify(arena.allocator(), changes, .{ .context = @ptrCast(&sql), .read = content });
    try std.testing.expectEqual(expected.len, flagged.len);
    for (expected, flagged) |wanted, actual| try std.testing.expectEqualStrings(wanted, actual);
}

fn expectVariants(path: []const u8) !void {
    for ([_][]const u8{ "A", "M", "D", "T" }) |status| {
        try expectPaths(&.{.{ .status = status, .path = path }}, "select 1", &.{path});
    }
    for ([_][]const u8{ "R100", "R090", "C100", "C075" }) |status| {
        try expectPaths(&.{.{ .status = status, .path = path, .old_path = "docs/ordinary.md" }}, "select 1", &.{path});
        try expectPaths(&.{.{ .status = status, .path = "docs/ordinary.md", .old_path = path }}, "select 1", &.{path});
    }
}

test "selfupdate classifier Bun guard and native boundaries across change statuses" {
    for (classifier.guarded_files) |path| try expectVariants(path);
    for ([_][]const u8{
        "code/src/server/features/guard/x.ts",         "code/src/server/features/auth/passkeys.ts",
        "code/src/server/features/federation/sign.ts", "code/src/server/features/oauth/api.ts",
        "code/src/server/features/mcp/tools.ts",       "code/src/server/features/selfupdate/pipeline.ts",
        "code/config/sandbox-profile.json",            "code/src/server/srt-wrap.ts",
        "code/tsconfig.build.json",                    "zig/src/auth/routes.zig",
        "zig/src/guard/check.zig",                     "zig/src/federation/identity.zig",
        "zig/src/mcp/tools.zig",                       "zig/src/selfupdate/classify.zig",
        "zig/src/http/boot.zig",                       "zig/src/policies/resolve.zig",
        "zig/src/orgs/access.zig",                     "zig/src/runtimes/raw_process.c",
        "zig/src/agents/runner.zig",                   "zig/src/deploy/request_run.zig",
        "zig/src/db/migrate.zig",                      "zig/src/integrations/local_desktop.zig",
        "zig/vendor/sqlite3/sqlite3.c",                "zig/vendor/zstd/SHA256SUMS",
        "zig/src/main.zig",                            "zig/src/hook_main.zig",
        "zig/src/mcp_stdio_main.zig",                  "zig/src/app.zig",
        "zig/src/config.zig",                          "zig/src/json.zig",
        "zig/src/ids.zig",                             "zig/src/errors.zig",
        "zig/src/events.zig",                          "zig/src/git.zig",
        "zig/src/parity.zig",                          "zig/src/health.zig",
        "zig/build.zig",                               "zig/build.zig.zon",
        "contract/onboarding-guides.json",             "zig/src/native-notices.txt",
        "contract/mcp-tools.json",                     "ui/vite.config.ts",
        "ui/biome.json",                               "ui/bun.lock",
        "ui/index.html",                               "ui/package.json",
        "ui/tsconfig.json",                            "ui/vite.config.js",
        "ui/vite.config.mts",                          "ui/vite.config",
        "zig/src/laya/client.zig",                     "zig/src/laya/breaker.zig",
    }) |path| try expectVariants(path);
}

test "selfupdate classifier normalization cannot bypass guarded boundaries" {
    for ([_][]const u8{
        "Code/Src/Server/Features/Guard/x.ts",        "./code/src/server/features/guard/x.ts",
        "code/src/server/features//guard/x.ts",       "code/src/server/features//auth/../auth/x.ts",
        "code/src/web/../server/features/guard/x.ts", "code\\src\\server\\features\\guard\\x.ts",
        "ZIG/SRC/AUTH/routes.zig",                    "zig/src/chat/../auth/routes.zig",
        ".//zig\\src\\http\\boot.zig",                "../../zig/src/guard/check.zig",
    }) |path| try expectVariants(path);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("src/server/features/auth/x.ts", try classifier.normalise(arena.allocator(), "./Code\\src//server/features/notes/../auth/X.ts"));
    try std.testing.expectEqualStrings("notes.md", try classifier.normalise(arena.allocator(), "../../code/notes.md"));
}

test "selfupdate classifier Bun guarded source stem shadow matrix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (classifier.guarded_files) |path| {
        var source = false;
        for ([_][]const u8{ ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs" }) |extension| {
            if (std.mem.endsWith(u8, path, extension)) source = true;
        }
        if (!source) continue;
        const dot = std.mem.lastIndexOfScalar(u8, path, '.').?;
        for ([_][]const u8{ "ts", "tsx", "js", "jsx", "mjs", "cjs", "mts", "cts", "json", "" }) |extension| {
            const shadow = if (extension.len == 0)
                try std.fmt.allocPrint(arena.allocator(), "code/{s}", .{path[0..dot]})
            else
                try std.fmt.allocPrint(arena.allocator(), "code/{s}.{s}", .{ path[0..dot], extension });
            try expectVariants(shadow);
        }
    }
}

test "selfupdate classifier disguised and nested resolution matrix" {
    for ([_][]const u8{
        "code/ſrc/server/features/auth/api",
        "code/ſrc/server/features/auth/.gitignore",
        "code/src/server/features/notes/ﬆore.ts",
        "code/src/server/features/notes/re\u{301}adme.md",
        "code/src/server/features/notes/a\x07b.md",
        "code/src/server/features/notes/a\x7fb.md",
        "code/src/server/features/notes./readme.md",
        "code/src/server/features/notes /readme.md",
        "docs/readme.md.",
        "docs\\notes \\readme.md",
        "docs/a\x00b.md",
        "docs/a\nb.md",
        "code/src/server/features/node_modules/@simplewebauthn/server/index.js",
        "code/src/server/features/notes/package.json",
        "code/src/server/features/notes/tsconfig.json",
        "code/src/server/features/notes/tsconfig.base.json",
        "code/src/server/features/notes/jsconfig.json",
        "code/src/server/features/notes/bunfig.toml",
        "code/src/web/Node_Modules/x/y.js",
        "zig/src/board/node_modules/x/index.js",
        "ui/src/features/nested/package.json",
    }) |path| try expectVariants(path);
}

test "selfupdate classifier ordinary board chat and UI changes remain unflagged" {
    for ([_][]const u8{
        "code/src/server/features/board/routes.ts",      "code/src/web/App.tsx",                         "docs/design.md",
        "code/src/server/features/board/guard-notes.md", "code/src/server/features/guarded/x.ts",        "code/biome.ts",
        "code/package.ts",                               "lefthook.json",                                "code/src/server/features/notes/readme.md",
        "code/src/server/features/notes/config.json",    "code/src/web/components/node-modules-help.ts", "docs/a.b/readme.md",
        "code/src/web/nested/package-notes.md",          "zig/src/board/routes.zig",                     "zig/src/chat/routes.zig",
        "ui/src/features/chat/chat-page.tsx",            "ui/src/features/board/board.tsx",              "zig/src/guarded/x.zig",
        "zig/vendor-notes.md",                           "contract/schemas/chat.json",                   "code/src/server/db/migrations/041_x.sql",
        "code/src/server/db/seed/001_x.sql",
    }) |path| {
        try expectPaths(&.{.{ .status = "M", .path = path }}, "ALTER TABLE board_cards ADD note TEXT", &.{});
    }
    try expectPaths(&.{.{ .status = "R100", .path = "docs/b.md", .old_path = "docs/a.md" }}, "select 1", &.{});
}

test "selfupdate classifier sensitive SQL substring and case matrix" {
    const path = "code/src/server/db/migrations/045_x.sql";
    for ([_][]const u8{
        "APPROVALS",       "sessions",       "PassKey_x",   "grants",          "run_tokens",      "users",       "team_members",
        "channel_members", "bridge_users",   "policies",    "policy_rules",    "peers",           "fed_invites", "oidc_providers",
        "oidc_identities", "oauth_clients",  "oauth_codes", "oauth_tokens",    "recovery_codes",  "email_codes", "enrollments",
        "challenges",      "notify_targets", "instance",    "update_requests", "deploy_requests",
    }) |table| try expectPaths(&.{.{ .status = "M", .path = path }}, table, &.{path});
    try expectPaths(&.{.{ .status = "T", .path = "CODE/SRC/SERVER/DB/seed/001_X.SQL" }}, "INSERT INTO oidc_providers", &.{"CODE/SRC/SERVER/DB/seed/001_X.SQL"});
    try expectPaths(&.{.{ .status = "M", .path = "docs/seed.sql" }}, "UPDATE users", &.{});
    try expectPaths(&.{.{ .status = "D", .path = path }}, "select 1", &.{path});
    for ([_][]const u8{ "R100", "C100" }) |status| {
        try expectPaths(&.{.{ .status = status, .path = "docs/ordinary.md", .old_path = path }}, "select 1", &.{"docs/ordinary.md"});
        try expectPaths(&.{.{ .status = status, .path = path, .old_path = "code/src/server/db/seed/old.sql" }}, "select 1", &.{path});
    }
}

test "selfupdate classifier missing SQL flags and read failures propagate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const path = "code/src/server/db/migrations/001.sql";
    const changes = &[_]Change{.{ .status = "M", .path = path }};
    const flagged = try classifier.classify(arena.allocator(), changes, .{});
    try std.testing.expectEqual(@as(usize, 1), flagged.len);
    try std.testing.expectEqualStrings(path, flagged[0]);
    try std.testing.expectError(error.NewFileReadFailed, classifier.classify(arena.allocator(), changes, .{ .read = unavailable }));
    const deleted = try classifier.classify(arena.allocator(), &.{.{ .status = "D", .path = path }}, .{ .read = unavailable });
    try std.testing.expectEqualStrings(path, deleted[0]);
    const ordinary = try classifier.classify(arena.allocator(), &.{.{ .status = "M", .path = "ui/src/App.tsx" }}, .{ .read = unavailable });
    try std.testing.expectEqual(@as(usize, 0), ordinary.len);
}

test "selfupdate classifier flagged original paths are deduplicated in encounter order" {
    const auth = "code/src/server/features/auth/x.ts";
    const guard = "zig/src/guard/check.zig";
    try expectPaths(&.{
        .{ .status = "R100", .path = guard, .old_path = auth },
        .{ .status = "M", .path = auth },
        .{ .status = "M", .path = "CODE/SRC/SERVER/FEATURES/AUTH/x.ts" },
    }, "select 1", &.{ guard, auth, "CODE/SRC/SERVER/FEATURES/AUTH/x.ts" });
    try expectPaths(&.{}, "select 1", &.{});
}

test "selfupdate classifier descriptor identity helper is guarded across statuses and normalized paths" {
    try expectVariants("zig/src/fs_identity.zig");
    try expectVariants("./ZIG/SRC/FS_IDENTITY.ZIG");
    try expectVariants("zig/src/db/../fs_identity.zig");
}
