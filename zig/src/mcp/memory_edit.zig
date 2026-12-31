const std = @import("std");
const agent_access = @import("../memory/create_agent_access.zig");
const access = @import("../orgs/access.zig");
const codes = @import("../auth/codes.zig");
const redact = @import("../logs/redact.zig").redactSecrets;
const repo = @import("../memory/repo.zig");
const sqlite = @import("../db/sqlite.zig");
const store = @import("../memory/update_store.zig");
const tools = @import("tools.zig");
const vault = @import("../memory/vault.zig");

const Allocator = std.mem.Allocator;

pub const Edit = union(enum) {
    replace: struct { old: []const u8, new: []const u8 },
    insert: struct { line: usize, text: []const u8 },
};

const Change = union(enum) { write: store.Write, refusal: []const u8 };
const TextEdit = union(enum) { body: []const u8, refusal: []const u8 };

fn changedText(arena: Allocator, body: []const u8, edit: Edit) !TextEdit {
    switch (edit) {
        .replace => |replacement| {
            const count = if (replacement.old.len == 0) 0 else std.mem.count(u8, body, replacement.old);
            if (count == 0) return .{ .refusal = "old_str not found in the note" };
            if (count != 1) return .{ .refusal = try std.fmt.allocPrint(arena, "old_str appears {d} times, make it unique", .{count}) };
            const start = std.mem.find(u8, body, replacement.old).?;
            return .{ .body = try std.mem.concat(arena, u8, &.{ body[0..start], replacement.new, body[start + replacement.old.len ..] }) };
        },
        .insert => |insertion| {
            const trailing = std.mem.endsWith(u8, body, "\n");
            const last = body.len - @as(usize, @intFromBool(trailing));
            const lines = std.mem.count(u8, body[0..last], "\n") + 1;
            if (insertion.line > lines) return .{ .refusal = try std.fmt.allocPrint(arena, "insert_line must be 0..{d}", .{lines}) };
            if (insertion.line == lines) return .{ .body = try std.mem.concat(arena, u8, &.{ body[0..last], "\n", insertion.text, body[last..] }) };
            var offset: usize = 0;
            for (0..insertion.line) |_| offset = std.mem.findScalarPos(u8, body, offset, '\n').? + 1;
            return .{ .body = try std.mem.concat(arena, u8, &.{ body[0..offset], insertion.text, "\n", body[offset..] }) };
        },
    }
}

const Work = struct {
    ctx: *tools.Ctx,
    path: []const u8,
    edit: Edit,

    fn apply(db: sqlite.Db, work: Work) anyerror!Change {
        const ctx = work.ctx;
        const seat = try agent_access.resolve(db, ctx.arena, ctx.identity, work.path);
        const home = ctx.home orelse return .{ .refusal = "memory vault is unavailable" };
        const ids = if (seat.project_id) |id| project: {
            if (try access.projectAccess(db, ctx.arena, .{ .member = seat.writer_member_id }, id) == .none)
                return .{ .refusal = "invalid path" };
            break :project try std.json.Stringify.valueAlloc(ctx.arena, [1][]const u8{id}, .{});
        } else "[]";
        const note = try repo.getByDiskForAgent(db, ctx.arena, seat.writer_org_id, seat.disk, .{
            .member_id = seat.writer_member_id,
            .project_ids_json = ids,
        }) orelse return .{ .refusal = "note not found" };
        const file = try vault.read(ctx.app.io, ctx.arena, home, seat.disk) orelse return error.MissingFile;
        if (!std.unicode.utf8ValidateSlice(file) or !vault.matchesHash(file, note.hash)) return error.StaleNote;
        const clean = try redact(ctx.arena, file);
        const body = vault.markdownBody(clean);
        const changed = switch (try changedText(ctx.arena, body, work.edit)) {
            .body => |next| next,
            .refusal => |reason| return .{ .refusal = reason },
        };
        return switch (try store.update(db, .{
            .arena = ctx.arena,
            .io = ctx.app.io,
            .home = home,
            .org_id = seat.writer_org_id,
            .actor_handle = seat.writer_handle,
            .actor_member_id = seat.writer_member_id,
            .run_id = ctx.identity.run_id,
            .note = note,
        }, .{ .base_hash = note.hash, .body = changed, .note_type = null, .tags = null })) {
            .updated => |result| saved: {
                var saved = result;
                saved.redacted = saved.redacted or !std.mem.eql(u8, file, clean);
                break :saved .{ .write = saved };
            },
            .stale => error.StaleNote,
        };
    }
};

pub fn run(ctx: *tools.Ctx, path: []const u8, edit: Edit) !tools.Result {
    const changed = codes.run(ctx.app, Work{ .ctx = ctx, .path = path, .edit = edit }, Work.apply) catch |err|
        return .{ .is_error = true, .text = switch (err) {
            error.MissingFile => "note not found",
            error.StaleNote, error.PublishedNoteChanged, error.ReplacementConflict, error.PendingEdit, error.PendingDeletion => "the note changed since you read it; view it again",
            error.UnsupportedFrontmatter, error.InvalidId => "note metadata cannot be edited safely",
            error.RemoteNote => "home instance is unavailable, note not saved",
            else => agent_access.refusal(err) orelse return err,
        } };
    const saved = switch (changed) {
        .refusal => |reason| return .{ .is_error = true, .text = reason },
        .write => |saved| saved,
    };
    if (ctx.deps.on_memory_change) |publish| {
        if (saved.summary.orgId) |org_id| publish(ctx.deps.memory_change_ctx, org_id);
    }
    return .{ .text = try std.fmt.allocPrint(ctx.arena, "edited {s}{s}", .{
        path,
        if (saved.redacted) "\nNote: secrets were redacted before saving." else "",
    }) };
}
