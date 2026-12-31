const std = @import("std");
const access = @import("../memory/create_agent_access.zig");
const classify = @import("../laya/note.zig");
const codes = @import("../auth/codes.zig");
const redact = @import("../logs/redact.zig").redactSecrets;
const repo = @import("../memory/repo.zig");
const sqlite = @import("../db/sqlite.zig");
const store = @import("../memory/create_store.zig");
const tools = @import("tools.zig");
const vault = @import("../memory/vault.zig");

fn fail(text: []const u8) tools.Result {
    return .{ .is_error = true, .text = text };
}

const Destination = struct {
    ctx: *tools.Ctx,
    personal: []const u8,

    const Project = struct { id: []const u8, key: []const u8 };

    fn project(db: sqlite.Db, args: Destination) anyerror!?Project {
        const ctx = args.ctx;
        const viewer = try access.resolve(db, ctx.arena, ctx.identity, args.personal);
        const stmt = try codes.prepared(db,
            \\SELECT p.id, p.key FROM runs r JOIN projects p ON p.id = r.project_id
            \\WHERE r.id = ? AND p.org_id = ?
        , &.{ .{ .text = ctx.identity.run_id }, .{ .text = viewer.writer_org_id } });
        defer stmt.finalize();
        if (!try stmt.step()) return null;
        return .{
            .id = (try stmt.textAlloc(ctx.arena, 0)) orelse return error.CorruptRow,
            .key = (try stmt.textAlloc(ctx.arena, 1)) orelse return error.CorruptRow,
        };
    }
};

const Placement = struct {
    path: []const u8,
    note_type: ?repo.NoteType = null,
    expected_project_id: ?[]const u8 = null,
};

fn place(ctx: *tools.Ctx, input_path: []const u8, body: []const u8) !Placement {
    const prefix = "/memories/";
    if (!std.mem.startsWith(u8, input_path, prefix)) return .{ .path = input_path };
    const relative = input_path[prefix.len..];
    const end = std.mem.findScalar(u8, relative, '/') orelse relative.len;
    if (std.meta.stringToEnum(repo.Scope, relative[0..end]) != null or relative.len == 0)
        return .{ .path = input_path };
    if (!vault.validRelative(relative, .file)) {
        return if (vault.validRelative(relative, .directory)) error.FolderPath else error.InvalidPath;
    }
    const personal = try std.mem.concat(ctx.arena, u8, &.{ prefix, "agent/", relative });
    const project = try codes.run(ctx.app, Destination{ .ctx = ctx, .personal = personal }, Destination.project);
    const clean = try redact(ctx.arena, body);
    const choice = try classify.classifyPlacement(ctx.deps.laya_client, clean, project != null);
    return .{
        .path = switch (choice.scope) {
            .agent => personal,
            .org => try std.mem.concat(ctx.arena, u8, &.{ prefix, "org/", relative }),
            .project => try std.mem.concat(ctx.arena, u8, &.{ prefix, "project/", project.?.key, "/", relative }),
        },
        .note_type = std.meta.stringToEnum(repo.NoteType, @tagName(choice.note_type)).?,
        .expected_project_id = if (choice.scope == .project) project.?.id else null,
    };
}

pub fn run(ctx: *tools.Ctx, path: ?[]const u8, body: ?[]const u8) !tools.Result {
    const input_path = path orelse return fail("path is required");
    const file_text = body orelse return fail("file_text is required");
    const home = ctx.home orelse return fail("memory vault is unavailable");
    const selected = place(ctx, input_path, file_text) catch |err| return fail(access.refusal(err) orelse return err);
    const made = store.create(ctx.app, home, .{
        .arena = ctx.arena,
        .source = .{ .agent = .{
            .identity = ctx.identity,
            .path = selected.path,
            .body = file_text,
            .note_type = selected.note_type,
            .expected_project_id = selected.expected_project_id,
        } },
    }, ctx.deps.laya_client) catch |err| return fail(switch (err) {
        error.RevokedNoteWrite => "not allowed to write there",
        error.IntentConflict, error.PathAlreadyExists => "a note already exists there",
        error.UnsafePath, error.StagingFileChanged, error.PublishedNoteChanged => "note path is unsafe or changed",
        else => access.refusal(err) orelse return err,
    });
    if (ctx.deps.on_memory_change) |publish| {
        if (made.summary.orgId) |org_id| publish(ctx.deps.memory_change_ctx, org_id);
    }
    return .{ .text = try std.fmt.allocPrint(ctx.arena, "created {s}{s}", .{
        selected.path,
        if (made.redacted) "\nNote: secrets were redacted before saving." else "",
    }) };
}
