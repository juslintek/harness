const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const Call = @import("../http/routes.zig").Call;
const text = @import("../logs/text.zig");
const raw_process = @import("../runtimes/raw_process.zig");
const running_commit = @import("build_options").running_commit;

const Allocator = std.mem.Allocator;
const stat_cap = 20_000;

const Request = struct {
    id: []const u8,
    repo: []const u8,
    commitSha: []const u8,
    status: []const u8,
    flagged: []const []const u8,
};

const Lookup = struct {
    arena: Allocator,
    id: []const u8,

    fn read(db: sqlite.Db, args: Lookup) !?Request {
        const stmt = try codes.prepared(
            db,
            "SELECT id, repo, commit_sha, status, flagged_paths FROM update_requests WHERE id = ?",
            &.{.{ .text = args.id }},
        );
        defer stmt.finalize();
        if (!try stmt.step()) return null;

        const flagged = (try stmt.text(4)) orelse return error.CorruptRow;
        return .{
            .id = (try stmt.textAlloc(args.arena, 0)) orelse return error.CorruptRow,
            .repo = (try stmt.textAlloc(args.arena, 1)) orelse return error.CorruptRow,
            .commitSha = (try stmt.textAlloc(args.arena, 2)) orelse return error.CorruptRow,
            .status = (try stmt.textAlloc(args.arena, 3)) orelse return error.CorruptRow,
            .flagged = try std.json.parseFromSliceLeaky([]const []const u8, args.arena, flagged, .{ .allocate = .alloc_always }),
        };
    }
};

fn isObjectId(bytes: []const u8) bool {
    if (bytes.len != 40 and bytes.len != 64) return false;
    for (bytes) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

fn diffStat(call: *Call, request: Request) ![]const u16 {
    if (!isObjectId(running_commit) or !isObjectId(request.commitSha)) return &.{};
    if (!std.fs.path.isAbsolute(request.repo) or std.mem.findScalar(u8, request.repo, 0) != null) return &.{};

    const arena = call.res.arena;
    const app = call.services.app;
    var env = std.process.Environ.Map.init(app.gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("LC_ALL", "C");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_ALLOW_PROTOCOL", "");
    try env.put("GIT_NO_LAZY_FETCH", "1");
    try env.put("GIT_NO_REPLACE_OBJECTS", "1");
    try env.put("GIT_OPTIONAL_LOCKS", "0");
    try env.put("GIT_TERMINAL_PROMPT", "0");

    const base = try std.fmt.allocPrint(arena, "{s}^{{commit}}", .{running_commit});
    const target = try std.fmt.allocPrint(arena, "{s}^{{commit}}", .{request.commitSha});
    const outcome = raw_process.run(app.gpa, app.io, .{
        .argv = &.{
            "/usr/bin/git", "--no-pager",    "-c",            "core.fsmonitor=false", "diff", "--stat",
            "--no-color",   "--no-ext-diff", "--no-textconv", base,                   target, "--",
        },
        .cwd = request.repo,
        .env = &env,
        .stdout_limit = stat_cap * 4,
        .truncate_stdout = true,
        .stderr_limit = 4096,
        .timeout = .{ .raw = .fromMilliseconds(5000), .clock = .awake },
    });
    const output = switch (outcome) {
        .completed => |result| result,
        .failed => |failure| {
            var pending = failure;
            if (pending.survivor != null) _ = pending.retryCleanup();
            if (pending.survivor != null or pending.cleanup_error != null) {
                std.log.err("self-update review Git process cleanup could not be confirmed", .{});
            }
            return &.{};
        },
    };
    defer app.gpa.free(output.stdout);
    defer app.gpa.free(output.stderr);
    if (output.term != .exited or output.term.exited != 0) return &.{};

    const units = try text.toUtf16(arena, output.stdout);
    return units[0..@min(stat_cap, units.len)];
}

pub fn get(call: *Call) anyerror!void {
    const arena = call.res.arena;
    const id = try middleware.percentDecode(arena, call.req.param("id") orelse "");
    const request = (try codes.run(call.services.app, Lookup{ .arena = arena, .id = id }, Lookup.read)) orelse
        return headers.sendNotFoundJson(call.res);
    const stat = try diffStat(call, request);
    try headers.sendJson(call.res, .{
        .id = request.id,
        .status = request.status,
        .commitSha = request.commitSha,
        .flagged = request.flagged,
        .stat = text.JsonText{ .units = stat },
    });
}
