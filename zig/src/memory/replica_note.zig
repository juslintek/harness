const std = @import("std");
const sqlite = @import("../db/sqlite.zig");
const revision = @import("../federation/note_revision.zig");
const Clock = @import("../federation/feed_capture.zig").Clock;
const index = @import("index_write.zig");
const journal = @import("update_intent.zig");
const repo = @import("repo.zig");
const replacement = @import("vault_replace.zig");
const format = @import("update_format.zig");

const Allocator = std.mem.Allocator;
const equal = std.mem.eql;

pub fn project(arena: Allocator, rev: revision.Revision) !index.NewNote {
    const stamp = try Clock.parse(rev.hlc);
    const restored = try format.restoreReplica(arena, .{
        .disk = rev.disk,
        .id = rev.id,
        .before = rev.bytes,
        .before_hash = rev.hash,
        .recorded_at = @intCast(stamp.ms),
    });
    if (restored.note.redacted or !equal(u8, restored.note.bytes, rev.bytes)) return error.InvalidFederationNote;
    return .{
        .id = rev.id,
        .disk = rev.disk,
        .scope = .project,
        .org_id = rev.org_id,
        .project_id = rev.project_id,
        .note_type = std.meta.stringToEnum(repo.NoteType, @tagName(restored.note_type)) orelse return error.InvalidFederationNote,
        .title = restored.note.title,
        .tags = restored.note.tags,
        .source_agent = restored.source_agent,
        .confidence = restored.confidence,
        .created = restored.created,
        .updated = restored.updated,
        .hash = rev.hash,
        .slug = restored.note.slug,
        .title_key = restored.note.title_key,
        .body = restored.note.indexed_body,
        .links = restored.note.link_keys,
    };
}

pub const Import = struct {
    arena: Allocator,
    io: std.Io,
    home: []const u8,
    base_hash: []const u8,
    revision: revision.Revision,
};

pub fn update(db: sqlite.Db, args: Import, note: index.NewNote) !void {
    const rev = args.revision;
    const home = try std.Io.Dir.cwd().openDir(args.io, args.home, .{ .iterate = true });
    defer home.close(args.io);
    const version = try replacement.currentVersion(args.io, home, rev.disk, 16 * 1024 * 1024) orelse return error.MissingFile;
    if (!equal(u8, &version.hash, args.base_hash)) return error.StaleNote;
    try journal.apply(db, args.arena, args.io, home, version, .{ .replica = .{
        .id = rev.id,
        .disk = rev.disk,
        .base_hash = &version.hash,
        .project_id = rev.project_id,
        .origin = rev.origin,
        .hlc = rev.hlc,
        .after_text = rev.bytes,
        .note_type = note.note_type,
        .title = note.title,
        .tags = note.tags,
        .source_agent = note.source_agent,
        .confidence = note.confidence,
        .updated = note.updated,
        .hash = rev.hash,
        .title_key = note.title_key,
        .body = note.body,
        .links = note.links,
    } });
}
