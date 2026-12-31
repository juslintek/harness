const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sessions = @import("../auth/sessions.zig");
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");
const headers = @import("../http/headers.zig");
const Call = @import("../http/routes.zig").Call;
const Actor = @import("../http/policy.zig").Actor;
const orgs = @import("../orgs/repo.zig");
const redact = @import("../logs/redact.zig").redactSecrets;
const memory = @import("routes.zig");
const repo = @import("repo.zig");
const vault = @import("vault.zig");
const stage = @import("vault_write.zig");
const Version = @import("vault_replace.zig").Version;
const create_intent = @import("create_intent.zig");
const create_store = @import("create_store.zig");
const update_intent = @import("update_intent.zig");
const requireIndexedLocation = @import("update_store.zig").requireIndexedLocation;
const history = @import("update_format.zig");

const Allocator = std.mem.Allocator;
const equal = std.mem.eql;

const Write = struct {
    note_id: []const u8,
    disk: []const u8,
    op: []const u8,
    before: ?[]const u8,
    before_hash: ?[]const u8,
    after_hash: ?[]const u8,
};

const Authorized = struct { member: orgs.MemberRow, write: Write, location: vault.Location };
const Response = struct { note: memory.View, redacted: bool };
const Restoration = struct {
    claim: create_intent.Intent,
    write: Write,
    body: []const u8,
    redacted: bool,
};
const Result = union(enum) { completed: Response, restore: Restoration };

const Request = struct {
    arena: Allocator,
    io: std.Io,
    home_path: []const u8,
    home: std.Io.Dir,
    actor: Actor,
    slug: []const u8,
    id: []const u8,

    fn authorize(request: Request, db: sqlite.Db) !Authorized {
        const admin = try sessions.currentInstanceAdmin(db, request.actor, ids.nowMs(request.io)) orelse return error.Unauthorized;
        const org = try orgs.orgBySlug(db, request.arena, request.slug) orelse return error.NotFound;
        const member = try orgs.memberForUser(db, request.arena, org.id, request.actor.user_id) orelse return error.NotFound;
        if (!member.role.atLeast(.member)) return error.Forbidden;
        const write = try selectWrite(db, request.arena, request.id, org.id, admin) orelse return error.MissingWrite;
        const location = try authorizedLocation(db, org.id, write.disk, admin);
        if (try update_intent.pendingOperation(db, write.disk)) |operation|
            return switch (operation) {
                .edit => error.PendingEdit,
                .deletion => error.PendingDeletion,
            };
        return .{ .member = member, .write = write, .location = location };
    }

    fn plan(db: sqlite.Db, request: Request) anyerror!Result {
        const allowed = try request.authorize(db);
        const write = allowed.write;
        if (equal(u8, write.op, "rename")) return error.RenameWrite;
        if (equal(u8, write.op, "outside")) return error.OutsideWrite;
        const current = try vault.read(request.io, request.arena, request.home_path, write.disk);
        const current_version = if (current) |bytes| Version.fromBytes(bytes) else null;
        if (current_version) |version| {
            if (!equal(u8, &version.hash, write.after_hash orelse "")) return error.ChangedSinceWrite;
        } else if (write.after_hash != null) return error.ChangedSinceWrite;
        if (write.before == null and write.before_hash != null) return error.PreviousTextUnknown;

        const now = ids.nowMs(request.io);
        const audit_id = ids.uuidV7(request.io);
        const actor = try redact(request.arena, allowed.member.handle);
        if (current) |text| {
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
            const indexed = try repo.get(db, request.arena, write.note_id) orelse return error.MissingNote;
            if (!equal(u8, indexed.path, write.disk) or !equal(u8, indexed.hash, &current_version.?.hash))
                return error.ChangedSinceWrite;
            try requireIndexedLocation(indexed, allowed.location, allowed.member.orgId);
            const audit = @import("update_index.zig").UpdateAudit{
                .id = &audit_id,
                .org_id = allowed.member.orgId,
                .actor = actor,
                .before_text = try redact(request.arena, text),
                .at = now,
                .revert = true,
            };
            if (write.before == null) {
                try update_intent.apply(db, request.arena, request.io, request.home, current_version.?, .{ .delete = .{
                    .id = indexed.id,
                    .disk = indexed.path,
                    .base_hash = indexed.hash,
                    .audit = audit,
                } });
                return .{ .completed = .{
                    .note = .{ .note = indexed, .body = vault.markdownBody(audit.before_text), .can_write = true },
                    .redacted = false,
                } };
            }
            const restored = try formatBefore(request.arena, write, now);
            var updated_audit = audit;
            updated_audit.after_text = restored.note.bytes;
            try update_intent.apply(db, request.arena, request.io, request.home, current_version.?, .{ .update = .{
                .id = indexed.id,
                .disk = indexed.path,
                .base_hash = indexed.hash,
                .note_type = @fromBackingInt(@intCast(@backingInt(restored.note_type))),
                .title = restored.note.title,
                .tags = restored.note.tags,
                .source_agent = restored.source_agent,
                .confidence = restored.confidence,
                .updated = restored.updated,
                .hash = &restored.note.hash,
                .title_key = restored.note.title_key,
                .body = restored.note.indexed_body,
                .links = restored.note.link_keys,
                .audit = updated_audit,
            } });
            const updated = try repo.get(db, request.arena, indexed.id) orelse return error.CorruptRow;
            return .{ .completed = response(updated, restored.note.body, restored.note.redacted) };
        }

        if (write.before == null) return error.MissingNote;
        if (try stage.probe(request.io, request.home, write.disk) != .absent) return error.ChangedSinceWrite;
        const restored = try formatBefore(request.arena, write, now);
        const claim = try create_intent.prepare(db, request.arena, .{
            .id = write.note_id,
            .disk = write.disk,
            .scope = @fromBackingInt(@intCast(@backingInt(restored.note.scope))),
            .org_id = if (allowed.location == .global) null else allowed.member.orgId,
            .project_id = if (allowed.location == .project) allowed.location.project.project else null,
            .member_id = if (allowed.location == .agent) allowed.location.agent.member else null,
            .note_type = @fromBackingInt(@intCast(@backingInt(restored.note_type))),
            .title = restored.note.title,
            .tags = restored.note.tags,
            .source_agent = restored.source_agent,
            .confidence = restored.confidence,
            .created = restored.created,
            .updated = restored.updated,
            .hash = try request.arena.dupe(u8, &restored.note.hash),
            .slug = restored.note.slug,
            .title_key = restored.note.title_key,
            .body = restored.note.indexed_body,
            .links = restored.note.link_keys,
            .audit = .{
                .id = try request.arena.dupe(u8, &audit_id),
                .org_id = allowed.member.orgId,
                .actor = actor,
                .after_text = restored.note.bytes,
                .at = now,
                .revert = true,
            },
        }, try stage.newStagedId(request.io));
        return .{ .restore = .{ .claim = claim, .write = write, .body = restored.note.body, .redacted = restored.note.redacted } };
    }
};

const Recheck = struct {
    request: Request,
    expected: Write,

    pub fn verify(recheck: Recheck, db: sqlite.Db) !void {
        const write = (try recheck.request.authorize(db)).write;
        if (!equal(u8, write.disk, recheck.expected.disk) or !equal(u8, write.note_id, recheck.expected.note_id) or
            !equal(u8, write.op, recheck.expected.op) or write.after_hash != null or
            !same(write.before_hash, recheck.expected.before_hash) or !same(write.before, recheck.expected.before))
            return error.ChangedSinceWrite;
    }
};

fn same(a: ?[]const u8, b: ?[]const u8) bool {
    return if (a) |value| if (b) |other| equal(u8, value, other) else false else b == null;
}

fn selectWrite(db: sqlite.Db, arena: Allocator, id: []const u8, org: []const u8, admin: bool) !?Write {
    const stmt = try codes.prepared(db,
        \\SELECT note_id, disk, op, before_text, before_hash, after_hash FROM note_writes
        \\WHERE id = ?1 AND (org_id = ?2 OR (?3 AND org_id IS NULL AND substr(disk, 1, 7) = 'global/'))
    , &.{ .{ .text = id }, .{ .text = org }, .{ .int = @intFromBool(admin) } });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return .{
        .note_id = (try stmt.textAlloc(arena, 0)) orelse return error.CorruptRow,
        .disk = (try stmt.textAlloc(arena, 1)) orelse return error.CorruptRow,
        .op = (try stmt.textAlloc(arena, 2)) orelse return error.CorruptRow,
        .before = try stmt.textAlloc(arena, 3),
        .before_hash = try stmt.textAlloc(arena, 4),
        .after_hash = try stmt.textAlloc(arena, 5),
    };
}

fn authorizedLocation(db: sqlite.Db, org: []const u8, disk: []const u8, admin: bool) !vault.Location {
    const location = vault.locate(disk) orelse return error.MissingWrite;
    switch (location) {
        .global => if (!admin) return error.NoteForbidden,
        .org => |id| if (!equal(u8, org, id)) return error.MissingWrite,
        .agent => |agent| if (!equal(u8, org, agent.org)) return error.MissingWrite,
        .project => |project| {
            if (!equal(u8, org, project.org) or !try repo.ownsProject(db, org, project.project)) return error.MissingWrite;
            if (try codes.exists(db, "SELECT 1 FROM projects WHERE id = ? AND home_instance <> ''", &.{.{ .text = project.project }}))
                return error.RemoteNote;
        },
    }
    return location;
}

fn formatBefore(arena: Allocator, write: Write, now: i64) !history.Restored {
    return history.restore(arena, .{
        .disk = write.disk,
        .id = write.note_id,
        .before = write.before orelse return error.PreviousTextUnknown,
        .before_hash = write.before_hash,
        .recorded_at = now,
    });
}

fn response(note: repo.Summary, body: []const u8, redacted: bool) Response {
    return .{ .note = .{ .note = note, .body = body, .can_write = true }, .redacted = redacted };
}

fn failure(call: *Call, err: anyerror) anyerror!void {
    switch (err) {
        error.MissingWrite => return memory.noteError(call, 404, "not_found", "write not found"),
        error.RenameWrite => return memory.noteError(call, 400, "invalid", "rename back instead of reverting"),
        error.OutsideWrite => return memory.noteError(call, 400, "invalid", "outside edits cannot be reverted"),
        error.PreviousTextUnknown => return memory.noteError(call, 400, "invalid", "previous text unknown"),
        error.ChangedSinceWrite, error.IntentConflict, error.PathAlreadyExists => return memory.noteError(call, 409, "conflict", "note changed since that write"),
        else => return memory.writeFailure(call, err),
    }
}

pub fn revert(call: *Call) anyerror!void {
    const actor = call.actor orelse return error.Unauthorized;
    const arena = call.res.arena;
    const app = call.services.app;
    const home = try std.Io.Dir.cwd().openDir(app.io, call.services.home, .{ .iterate = true });
    defer home.close(app.io);
    const request: Request = .{
        .arena = arena,
        .io = app.io,
        .home_path = call.services.home,
        .home = home,
        .actor = actor,
        .slug = try middleware.percentDecode(arena, call.req.param("org") orelse ""),
        .id = try middleware.percentDecode(arena, call.req.param("id") orelse ""),
    };
    const planned = codes.run(app, request, Request.plan) catch |err| return failure(call, err);
    const result = switch (planned) {
        .completed => |value| value,
        .restore => |restoration| restored: {
            const saved = create_store.publishPrepared(app, arena, home, restoration.claim, Recheck{
                .request = request,
                .expected = restoration.write,
            }) catch |err| return failure(call, err);
            break :restored response(saved, restoration.body, restoration.redacted);
        },
    };
    memory.publishMemoryChange(call, result.note.note.orgId) catch |err| std.log.warn("memory nudge publish failed: {t}", .{err});
    try headers.sendJson(call.res, result);
}
