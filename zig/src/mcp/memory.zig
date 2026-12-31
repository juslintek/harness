const std = @import("std");
const create = @import("memory_create.zig");
const edit_note = @import("memory_edit.zig");
const access = @import("../orgs/access.zig");
const codes = @import("../auth/codes.zig");
const ids = @import("../ids.zig");
const orgs = @import("../orgs/repo.zig");
const parity = @import("../parity.zig");
const redact = @import("../logs/redact.zig").redactSecrets;
const repo = @import("../memory/repo.zig");
const sqlite = @import("../db/sqlite.zig");
const tools = @import("tools.zig");
const vault = @import("../memory/vault.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const eql = std.mem.eql;
const Action = enum { view, create, str_replace, insert, delete, rename, search, backlinks };
const invalid_path = "invalid path";
const missing_note = "note not found";

const Args = struct {
    action: Action,
    path: ?[]const u8,
    range: ?[2]i64,
    query: repo.Query,
};

fn refusal(message: []const u8) tools.Result {
    return .{ .is_error = true, .text = message };
}

fn invalidType(ctx: *tools.Ctx, field: []const u8, expected: []const u8, value: Value) !tools.Result {
    const message = try std.fmt.allocPrint(ctx.arena, "Invalid input: expected {s}, received {s}", .{ expected, tools.jsKind(value) });
    return tools.invalidArguments(ctx.arena, ctx.tool.name, message, field);
}

fn enumIssue(ctx: *tools.Ctx, comptime T: type, field: []const u8) !tools.Result {
    const options = comptime options: {
        var joined: []const u8 = "Invalid option: expected one of ";
        for (@typeInfo(T).@"enum".field_names, 0..) |name, index| {
            joined = joined ++ (if (index == 0) "" else "|") ++ "\"" ++ name ++ "\"";
        }
        break :options joined;
    };
    return tools.invalidArguments(ctx.arena, ctx.tool.name, options, field);
}

const Integer = union(enum) { value: i64, type_error, issue: []const u8 };

fn integer(value: Value) Integer {
    const number: f64 = switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return .type_error,
        else => return .type_error,
    };
    if (!std.math.isFinite(number)) return .{ .issue = if (number < 0) "Invalid input: expected number, received -Infinity" else "Invalid input: expected number, received Infinity" };
    if (number != @floor(number)) return .{ .issue = "Invalid input: expected int, received number" };
    if (number < -9007199254740991) return .{ .issue = "Too small: expected int to be >=-9007199254740991" };
    if (number > 9007199254740991) return .{ .issue = "Too big: expected int to be <=9007199254740991" };
    return .{ .value = @intFromFloat(number) };
}

fn invalidInteger(ctx: *tools.Ctx, field: []const u8, value: Value, result: Integer) !tools.Result {
    return switch (result) {
        .value => unreachable,
        .type_error => invalidType(ctx, field, "number", value),
        .issue => |message| tools.invalidArguments(ctx.arena, ctx.tool.name, message, field),
    };
}

pub fn run(ctx: *tools.Ctx) anyerror!tools.Result {
    const fields = if (ctx.args) |value| switch (value) {
        .object => value.object,
        else => return refusal("invalid arguments"),
    } else std.json.ObjectMap{};
    const action = if (fields.get("action")) |value|
        if (value == .string) std.meta.stringToEnum(Action, value.string) else null
    else
        null;
    if (action == null) return enumIssue(ctx, Action, "action");

    inline for (.{ "path", "file_text", "old_str", "new_str", "insert_text", "old_path", "new_path", "query", "tag" }) |field| {
        if (fields.get(field)) |value| {
            if (value != .string) return invalidType(ctx, field, "string", value);
        }
    }
    const scope = if (fields.get("scope")) |value|
        if (value == .string) std.meta.stringToEnum(repo.Scope, value.string) else null
    else
        null;
    if (scope == null and fields.contains("scope")) return enumIssue(ctx, repo.Scope, "scope");
    const note_type = if (fields.get("type")) |value|
        if (value == .string) std.meta.stringToEnum(repo.NoteType, value.string) else null
    else
        null;
    if (note_type == null and fields.contains("type")) return enumIssue(ctx, repo.NoteType, "type");

    var view_range: ?[2]i64 = null;
    if (fields.get("view_range")) |value| {
        if (value != .array) return invalidType(ctx, "view_range", "array", value);
        const items = value.array.items;
        if (items.len != 2) {
            const issue = if (items.len < 2) "Too small: expected array to have exactly 2 items" else "Too big: expected array to have exactly 2 items";
            return tools.invalidArguments(ctx.arena, ctx.tool.name, issue, "view_range");
        }
        var range: [2]i64 = undefined;
        for (items, &range, 0..) |item, *bound, index| {
            const parsed = integer(item);
            if (parsed != .value) {
                const field = try std.fmt.allocPrint(ctx.arena, "view_range.{d}", .{index});
                return invalidInteger(ctx, field, item, parsed);
            }
            bound.* = parsed.value;
        }
        view_range = range;
    }
    var insert_line: ?usize = null;
    if (fields.get("insert_line")) |value| {
        const line = integer(value);
        if (line != .value) return invalidInteger(ctx, "insert_line", value, line);
        if (line.value < 0) return tools.invalidArguments(ctx.arena, ctx.tool.name, "Too small: expected number to be >=0", "insert_line");
        insert_line = @intCast(line.value);
    }

    if (tools.requireScope(ctx)) |refused| return refused;
    if (action.? == .create) return create.run(ctx, stringField(fields, "path"), stringField(fields, "file_text"));
    if (action.? == .str_replace or action.? == .insert) {
        const path = stringField(fields, "path") orelse return refusal("path is required");
        return edit_note.run(ctx, path, if (action.? == .str_replace) .{
            .replace = .{
                .old = stringField(fields, "old_str") orelse return refusal("old_str is required"),
                .new = stringField(fields, "new_str") orelse "",
            },
        } else .{
            .insert = .{
                .line = insert_line orelse return refusal("insert_line is required"),
                .text = stringField(fields, "insert_text") orelse return refusal("insert_text is required"),
            },
        });
    }
    return codes.run(ctx.app, .{
        ctx,
        Args{
            .action = action.?,
            .path = stringField(fields, "path"),
            .range = view_range,
            .query = .{ .text = stringField(fields, "query"), .scope = scope, .note_type = note_type, .tag = stringField(fields, "tag") },
        },
    }, runLocked);
}

fn stringField(fields: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    return if (fields.get(name)) |value| value.string else null;
}

const Viewer = struct {
    org_id: []const u8,
    member_id: []const u8,
    projects: []const orgs.ProjectRow,

    fn projectId(viewer: Viewer, slug: []const u8) ?[]const u8 {
        for (viewer.projects) |project| if (eql(u8, project.key, slug)) return project.id;
        return null;
    }

    fn projectSlug(viewer: Viewer, id: []const u8) ?[]const u8 {
        for (viewer.projects) |project| if (eql(u8, project.id, id)) return project.key;
        return null;
    }

    fn reach(viewer: Viewer, arena: Allocator) !repo.AgentReach {
        const project_ids = try arena.alloc([]const u8, viewer.projects.len);
        for (viewer.projects, project_ids) |project, *id| id.* = project.id;
        return .{ .member_id = viewer.member_id, .project_ids_json = try std.json.Stringify.valueAlloc(arena, project_ids, .{}) };
    }
};

fn runLocked(db: sqlite.Db, input: struct { *tools.Ctx, Args }) !tools.Result {
    const ctx, const args = input;
    const member_id = ctx.identity.member_id orelse return refusal("this token's member no longer exists");
    const member = try orgs.memberById(db, ctx.arena, member_id) orelse return refusal("this token's member no longer exists");
    if (member.kind != .agent) return refusal("this token's member no longer exists");
    if (ctx.identity.org_id == null or !eql(u8, member.orgId, ctx.identity.org_id.?)) {
        return refusal("token does not match the member's org");
    }

    switch (args.action) {
        .view, .search, .backlinks => {},
        else => return refusal(if (member.role.atLeast(.member)) "memory writes are not implemented yet" else "you are not allowed to do that here"),
    }
    var projects: std.ArrayList(orgs.ProjectRow) = .empty;
    for (try orgs.projects(db, ctx.arena, member.orgId)) |project| {
        if (!eql(u8, project.orgId, member.orgId)) continue;
        if (try access.projectAccess(db, ctx.arena, .{ .member = member.id }, project.id) == .none) continue;
        try projects.append(ctx.arena, project);
    }
    const viewer: Viewer = .{ .org_id = member.orgId, .member_id = member.id, .projects = projects.items };
    const op: Operation = .{ .ctx = ctx, .db = db, .viewer = viewer, .reach = try viewer.reach(ctx.arena) };
    return switch (args.action) {
        .search => op.search(args.query),
        .view => op.view(args.path orelse return refusal("path is required"), args.range),
        .backlinks => op.backlinks(args.path orelse return refusal("path is required")),
        else => unreachable,
    };
}

const Directory = struct { prefix: []const u8, nested: bool };
const Path = union(enum) { root, projects, directory: Directory, note: []const u8 };

fn resolvePath(arena: Allocator, viewer: Viewer, path: []const u8) !?Path {
    const root = "/memories";
    if (eql(u8, path, root)) return .root;
    if (!std.mem.startsWith(u8, path, root ++ "/") or std.mem.findAny(u8, path, "\\\x00") != null) return null;
    var parts = std.mem.splitScalar(u8, path[root.len + 1 ..], '/');
    const scope = std.meta.stringToEnum(repo.Scope, parts.next().?) orelse return null;
    const prefix = switch (scope) {
        .global => "global/",
        .org => try std.fmt.allocPrint(arena, "orgs/{s}/org/", .{viewer.org_id}),
        .agent => try std.fmt.allocPrint(arena, "orgs/{s}/agents/{s}/", .{ viewer.org_id, viewer.member_id }),
        .project => blk: {
            const slug = parts.next() orelse return .projects;
            const project = viewer.projectId(slug) orelse return null;
            break :blk try std.fmt.allocPrint(arena, "orgs/{s}/projects/{s}/", .{ viewer.org_id, project });
        },
    };
    if (parts.index == null) return .{ .directory = .{ .prefix = prefix, .nested = false } };
    const relative = parts.rest();
    if (vault.validRelative(relative, .directory)) {
        return .{ .directory = .{ .prefix = try std.mem.concat(arena, u8, &.{ prefix, relative, "/" }), .nested = true } };
    }
    if (!vault.validRelative(relative, .file)) return null;
    const disk = try std.mem.concat(arena, u8, &.{ prefix, relative });
    if (vault.locate(disk) == null) return null;
    return .{ .note = disk };
}

fn virtualPath(arena: Allocator, viewer: Viewer, disk: []const u8) !?[]const u8 {
    switch (vault.locate(disk) orelse return null) {
        .global => return try std.mem.concat(arena, u8, &.{ "/memories/", disk }),
        .org => |org_id| {
            if (!eql(u8, viewer.org_id, org_id)) return null;
            return try std.mem.concat(arena, u8, &.{ "/memories/", disk["orgs//".len + org_id.len ..] });
        },
        .agent => |owner| {
            if (!eql(u8, viewer.org_id, owner.org) or !eql(u8, viewer.member_id, owner.member)) return null;
            return try std.mem.concat(arena, u8, &.{ "/memories/agent/", disk["orgs//agents//".len + owner.org.len + owner.member.len ..] });
        },
        .project => |owner| {
            if (!eql(u8, viewer.org_id, owner.org)) return null;
            const slug = viewer.projectSlug(owner.project) orelse return null;
            return try std.mem.concat(arena, u8, &.{ "/memories/project/", slug, "/", disk["orgs//projects//".len + owner.org.len + owner.project.len ..] });
        },
    }
}

const Operation = struct {
    ctx: *tools.Ctx,
    db: sqlite.Db,
    viewer: Viewer,
    reach: repo.AgentReach,

    fn readNote(op: Operation, disk: []const u8) !struct { id: []const u8, body: []const u8 } {
        const ctx = op.ctx;
        const note = try repo.getByDiskForAgent(op.db, ctx.arena, op.viewer.org_id, disk, op.reach) orelse return error.NoteNotFound;
        const home = ctx.home orelse return error.NoteNotFound;
        const text = try vault.read(ctx.app.io, ctx.arena, home, disk) orelse return error.NoteNotFound;
        if (!std.unicode.utf8ValidateSlice(text) or !vault.matchesHash(text, note.hash)) return error.NoteChanged;
        const clean = try redact(ctx.arena, text);
        return .{ .id = note.id, .body = vault.markdownBody(clean) };
    }

    fn view(op: Operation, raw: []const u8, range: ?[2]i64) !tools.Result {
        const path = if (raw.len > 1 and raw[raw.len - 1] == '/') raw[0 .. raw.len - 1] else raw;
        switch (try resolvePath(op.ctx.arena, op.viewer, path) orelse return refusal(invalid_path)) {
            .root => return .{ .text = "/memories/agent/\n/memories/org/\n/memories/global/\n/memories/project/" },
            .projects => {
                var out: std.Io.Writer.Allocating = .init(op.ctx.arena);
                for (op.viewer.projects, 0..) |project, index| {
                    if (index > 0) try out.writer.writeByte('\n');
                    try out.writer.print("/memories/project/{s}/", .{project.key});
                }
                return .{ .text = out.written() };
            },
            .directory => |dir| return op.listDirectory(dir),
            .note => |disk| {
                const note = op.readNote(disk) catch |err| return noteError(err);
                try op.logRead(note.id, .view);
                return .{ .text = try numbered(op.ctx.arena, note.body, range) orelse return refusal("invalid view_range") };
            },
        }
    }

    fn listDirectory(op: Operation, dir: Directory) !tools.Result {
        const arena = op.ctx.arena;
        const probe = try std.mem.concat(arena, u8, &.{ dir.prefix, "x.md" });
        if (vault.locate(probe) == null) return refusal(invalid_path);
        const hits = try repo.listForAgent(op.db, arena, op.viewer.org_id, .{ .limit = 200 }, op.reach, dir.prefix);
        var out: std.Io.Writer.Allocating = .init(arena);
        for (hits) |hit| _ = try op.appendSummary(&out, hit.summary, null);
        if (out.written().len == 0 and dir.nested) return refusal("not found");
        return .{ .text = out.written() };
    }

    fn search(op: Operation, query: repo.Query) !tools.Result {
        const arena = op.ctx.arena;
        const hits = try repo.listForAgent(op.db, arena, op.viewer.org_id, query, op.reach, null);
        var out: std.Io.Writer.Allocating = .init(arena);
        for (hits) |hit| {
            const snippet = try safeSnippet(arena, hit.indexed_body, hit.snippet orelse "");
            if (try op.appendSummary(&out, hit.summary, snippet)) try op.logRead(hit.summary.id, .search);
        }
        return .{ .text = if (out.written().len == 0) "no matches" else out.written() };
    }

    fn backlinks(op: Operation, path: []const u8) !tools.Result {
        const resolved = try resolvePath(op.ctx.arena, op.viewer, path) orelse return refusal(invalid_path);
        if (resolved != .note) return refusal("that path is a folder, not a note");
        const note = op.readNote(resolved.note) catch |err| return noteError(err);
        const hits = try repo.backlinksForAgent(op.db, op.ctx.arena, op.viewer.org_id, note.id, op.reach);
        var out: std.Io.Writer.Allocating = .init(op.ctx.arena);
        for (hits) |hit| _ = try op.appendSummary(&out, hit, null);
        return .{ .text = if (out.written().len == 0) "no backlinks" else out.written() };
    }

    fn logRead(op: Operation, id: []const u8, via: repo.ReadVia) !void {
        try repo.logRead(op.db, id, op.ctx.identity.run_id, op.viewer.member_id, via, ids.nowMs(op.ctx.app.io));
    }

    fn appendSummary(op: Operation, out: *std.Io.Writer.Allocating, note: repo.Summary, snippet: ?[]const u8) !bool {
        const path = try virtualPath(op.ctx.arena, op.viewer, note.path) orelse return false;
        const title = try redact(op.ctx.arena, note.title);
        if (out.written().len > 0) try out.writer.writeByte('\n');
        try out.writer.print("{s} — {s}", .{ path, title });
        if (snippet) |text| try out.writer.print(" — {s}", .{text});
        return true;
    }
};

fn noteError(err: anyerror) !tools.Result {
    return switch (err) {
        error.NoteNotFound => refusal(missing_note),
        error.NoteChanged => refusal("the note changed since you read it; view it again"),
        else => err,
    };
}

fn numbered(arena: Allocator, body: []const u8, range: ?[2]i64) !?[]const u8 {
    const count: i64 = @intCast(std.mem.count(u8, body, "\n") + 1);
    const low, const requested_end = range orelse .{ 1, count };
    const high = if (requested_end == -1) count else requested_end;
    if (low < 1 or high < low or low > count) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    var lines = std.mem.splitScalar(u8, body, '\n');
    var index: i64 = 1;
    while (lines.next()) |line| : (index += 1) {
        if (index < low) continue;
        if (index > high) break;
        if (index > low) try out.writer.writeByte('\n');
        try out.writer.print("{d: >6}\t{s}", .{ @as(u64, @intCast(index)), line });
    }
    return out.written();
}

fn safeSnippet(arena: Allocator, indexed_body: ?[]const u8, excerpt: []const u8) ![]const u8 {
    if (indexed_body) |body| {
        if (!eql(u8, body, try redact(arena, body))) return "[REDACTED]";
    }
    return collapseWhitespace(arena, try redact(arena, excerpt));
}

fn collapseWhitespace(arena: Allocator, text: []const u8) ![]const u8 {
    var chars = (try std.unicode.Utf8View.init(text)).iterator();
    var out: std.Io.Writer.Allocating = .init(arena);
    var needs_space = false;
    while (chars.nextCodepointSlice()) |bytes| {
        if (parity.jsTrim(bytes).len == 0) {
            needs_space = out.written().len != 0;
            continue;
        }
        if (needs_space) try out.writer.writeByte(' ');
        try out.writer.writeAll(bytes);
        needs_space = false;
    }
    return out.written();
}

test "mcp: memory search suppresses an excerpt with highlighted or truncated secret text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("[REDACTED]", try safeSnippet(a, "bearer fixture-secret-123", "bearer [fixture]-secret…"));
    try std.testing.expectEqualStrings("[fern] care [REDACTED:bearer]", try safeSnippet(a, "fern care\n[REDACTED:bearer]", " [fern] care\n[REDACTED:bearer] "));
}

test "mcp: memory views retain original line numbers and the trailing empty line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("     2\tsecond\n     3\t", (try numbered(a, "first\nsecond\n", .{ 2, -1 })).?);
    try std.testing.expect(try numbered(a, "one", .{ 2, -1 }) == null);
}
