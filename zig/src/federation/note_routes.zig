const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const Call = @import("../http/routes.zig").Call;
const json = @import("../json.zig");
const create_access = @import("../memory/create_access.zig");
const NoteType = @import("../memory/create_format.zig").NoteType;
const repo = @import("../memory/repo.zig");
const memory = @import("../memory/routes.zig");
const update_store = @import("../memory/update_store.zig");
const vault = @import("../memory/vault.zig");
const access = @import("../orgs/access.zig");
const orgs = @import("../orgs/repo.zig");
const parity = @import("../parity.zig");
const peer_auth = @import("peer_auth.zig");

const Allocator = std.mem.Allocator;
const equal = std.mem.eql;

const Edit = struct {
    note_id: []const u8,
    member_id: []const u8,
    input: update_store.Input,
};

fn boundedString(value: std.json.ObjectMap, field: []const u8, min: usize, max: usize) ![]const u8 {
    const raw = value.get(field) orelse return error.InvalidBody;
    if (raw != .string) return error.InvalidBody;
    const length = parity.codePoints(raw.string) catch return error.InvalidBody;
    if (length < min or length > max) return error.InvalidBody;
    return raw.string;
}

fn confidence(value: std.json.Value) !f64 {
    const number: f64 = switch (value) {
        .integer => @floatFromInt(value.integer),
        .float => value.float,
        else => return error.InvalidBody,
    };
    if (!(number >= 0 and number <= 1)) return error.InvalidBody;
    return number;
}

fn parse(arena: Allocator, raw: []const u8) !Edit {
    const bytes = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    const normalized = try parity.normalizeJsonSurrogates(arena, bytes);
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, normalized, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidBody,
    };
    if (value != .object) return error.InvalidBody;
    const meta = meta: {
        const field = value.object.get("meta") orelse break :meta std.json.ObjectMap{};
        if (field != .object) return error.InvalidBody;
        break :meta field.object;
    };
    return .{
        .note_id = try boundedString(value.object, "noteId", 1, 100),
        .member_id = try boundedString(value.object, "memberId", 1, 100),
        .input = .{
            .base_hash = try boundedString(value.object, "baseHash", 1, 100),
            .body = try boundedString(value.object, "text", 0, 500_000),
            .note_type = if (meta.get("type")) |field| kind: {
                if (field != .string) return error.InvalidBody;
                break :kind std.meta.stringToEnum(NoteType, field.string) orelse return error.InvalidBody;
            } else null,
            .tags = if (meta.get("tags")) |field| try create_access.parseTags(arena, field) else null,
            .confidence = if (meta.get("confidence")) |field| try confidence(field) else null,
        },
    };
}

const Request = struct {
    arena: Allocator,
    io: std.Io,
    home: []const u8,
    peer_id: []const u8,
    edit: Edit,
};

fn target(db: sqlite.Db, args: Request) !update_store.Target {
    const edit = args.edit;
    const granted = try codes.exists(db,
        \\SELECT 1 FROM notes n
        \\JOIN projects p ON p.id = n.project_id AND p.org_id = n.org_id
        \\JOIN grants g ON g.project_id = p.id AND g.permission = 'write'
        \\JOIN orgs stub ON stub.id = g.org_id
        \\JOIN members m ON m.org_id = stub.id
        \\WHERE n.id = ? AND m.id = ? AND stub.home_instance = ?
        \\  AND n.scope = 'project' AND n.member_id IS NULL
        \\  AND p.home_instance IS NULL
    , &.{ .{ .text = edit.note_id }, .{ .text = edit.member_id }, .{ .text = args.peer_id } });
    if (!granted) return error.Forbidden;
    const note = try repo.get(db, args.arena, edit.note_id) orelse return error.Forbidden;
    const org_id = note.orgId orelse return error.Forbidden;
    const project_id = note.projectId orelse return error.Forbidden;
    const loc = vault.locate(note.path) orelse return error.Forbidden;
    if (loc != .project or !equal(u8, loc.project.org, org_id) or !equal(u8, loc.project.project, project_id))
        return error.Forbidden;
    switch (try access.projectAccess(db, args.arena, .{ .member = edit.member_id }, project_id)) {
        .write, .admin => {},
        else => return error.Forbidden,
    }
    const member = try orgs.memberById(db, args.arena, edit.member_id) orelse return error.Forbidden;
    return .{
        .arena = args.arena,
        .io = args.io,
        .home = args.home,
        .org_id = org_id,
        .actor_handle = member.handle,
        .note = note,
    };
}

fn write(db: sqlite.Db, args: Request) anyerror!update_store.Result {
    if (!try codes.exists(db, "SELECT 1 FROM peers WHERE id = ? AND revoked_at IS NULL", &.{.{ .text = args.peer_id }}))
        return error.Unauthorized;
    const note = try target(db, args);
    if (!equal(u8, note.note.hash, args.edit.input.base_hash)) return error.StaleNote;
    return update_store.update(db, note, args.edit.input);
}

pub fn handleNote(call: *Call) !void {
    const peer_id = try peer_auth.authenticate(call) orelse return headers.sendError(call.res, 401, "unauthorized");
    if (!equal(u8, call.req.url.path, "/federation/note")) return headers.sendHonoNotFound(call.res);
    const arena = call.res.arena;
    const edit = parse(arena, call.req.body() orelse "") catch |err| switch (err) {
        error.InvalidBody => return headers.sendError(call.res, 400, "invalid body"),
        else => return err,
    };
    const app = call.services.app;
    const result = codes.run(app, Request{
        .arena = arena,
        .io = app.io,
        .home = call.services.home,
        .peer_id = peer_id,
        .edit = edit,
    }, write) catch |err| switch (err) {
        error.Unauthorized => return headers.sendError(call.res, 401, "unauthorized"),
        error.Forbidden, error.NotFound, error.MissingFile, error.RemoteNote => {
            call.res.status = 403;
            return headers.sendJson(call.res, .{ .ok = false, .reason = "forbidden" });
        },
        error.PendingEdit, error.PendingDeletion, error.StaleNote, error.UnsupportedFrontmatter, error.InvalidId, error.InvalidUtf8, error.PathAlreadyExists, error.ReplacementConflict, error.PublishedNoteChanged, error.PostExchangeConflict, error.UnsafePath => return headers.sendError(call.res, 409, "conflict"),
        error.AtomicExchangeUnavailable => return headers.sendError(call.res, 503, "atomic note replacement is unavailable"),
        else => return err,
    };
    const saved = switch (result) {
        .stale => return headers.sendError(call.res, 409, "conflict"),
        .updated => |saved| saved,
    };
    memory.publishMemoryChange(call, saved.summary.orgId) catch |err| std.log.warn("memory nudge publish failed: {t}", .{err});
    return headers.sendJson(call.res, .{ .hash = saved.summary.hash });
}
