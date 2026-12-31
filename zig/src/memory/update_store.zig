const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const parity = @import("../parity.zig");
const redact = @import("../logs/redact.zig").redactSecrets;
const create_access = @import("create_access.zig");
const create_format = @import("create_format.zig");
const repo = @import("repo.zig");
const vault = @import("vault.zig");
const Version = @import("vault_replace.zig").Version;
const intent = @import("update_intent.zig");
const Audit = @import("update_index.zig").UpdateAudit;
const format = @import("update_format.zig").format;

const Allocator = std.mem.Allocator;
const equal = std.mem.eql;

pub const Input = struct {
    base_hash: []const u8,
    body: []const u8,
    note_type: ?create_format.NoteType,
    tags: ?[]const []const u8,
    confidence: ?f64 = null,
};

pub fn parse(arena: Allocator, raw: []const u8) create_access.ParseError!Input {
    const bytes = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    const normalized = try parity.normalizeJsonSurrogates(arena, bytes);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, normalized, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidBody,
    };
    if (parsed != .object) return error.InvalidBody;
    const value = parsed.object;
    const base_hash = value.get("baseHash") orelse return error.InvalidBody;
    const body = value.get("body") orelse return error.InvalidBody;
    if (base_hash != .string or body != .string) return error.InvalidBody;
    return .{
        .base_hash = base_hash.string,
        .body = body.string,
        .note_type = if (value.get("type")) |kind| kind: {
            if (kind != .string) return error.InvalidBody;
            break :kind std.meta.stringToEnum(create_format.NoteType, kind.string) orelse return error.InvalidBody;
        } else null,
        .tags = if (value.get("tags")) |tags| try create_access.parseTags(arena, tags) else null,
    };
}

pub const Write = struct { summary: repo.Summary, body: []const u8, redacted: bool };
pub const Result = union(enum) { updated: Write, stale: [64]u8 };

pub const Target = struct {
    arena: Allocator,
    io: std.Io,
    home: []const u8,
    org_id: []const u8,
    actor_handle: []const u8,
    actor_member_id: ?[]const u8 = null,
    run_id: ?[]const u8 = null,
    note: repo.Summary,

    fn audit(target: Target, before: []const u8, after: ?[]const u8, at: i64) !Audit {
        const id = ids.uuidV7(target.io);
        return .{
            .id = try target.arena.dupe(u8, &id),
            .org_id = target.org_id,
            .actor = try redact(target.arena, target.actor_handle),
            .member_id = target.actor_member_id,
            .run_id = target.run_id,
            .before_text = try redact(target.arena, before),
            .after_text = after,
            .at = at,
        };
    }
};

const Metadata = struct { source_agent: ?[]const u8, confidence: ?f64 };

fn metadata(db: sqlite.Db, args: Target) !Metadata {
    const stmt = try codes.prepared(db, "SELECT source_agent, confidence FROM notes WHERE id = ?", &.{.{ .text = args.note.id }});
    defer stmt.finalize();
    if (!try stmt.step()) return error.NotFound;
    return .{
        .source_agent = try stmt.textAlloc(args.arena, 0),
        .confidence = if (stmt.isNull(1)) null else stmt.real(1),
    };
}

const Snapshot = struct { text: []const u8, version: Version };

pub fn requireIndexedLocation(note: repo.Summary, location: vault.Location, org: []const u8) !void {
    const expected_org = if (location == .global) "" else org;
    const project = if (location == .project) location.project.project else "";
    const member = if (location == .agent) location.agent.member else "";
    if (!equal(u8, note.scope, @tagName(location)) or !equal(u8, note.orgId orelse "", expected_org) or
        !equal(u8, note.projectId orelse "", project) or !equal(u8, note.memberId orelse "", member))
        return error.UnsupportedFrontmatter;
}

fn read(db: sqlite.Db, args: Target) !Snapshot {
    const note = args.note;
    if (try intent.pendingOperation(db, note.path)) |operation|
        return switch (operation) {
            .edit => error.PendingEdit,
            .deletion => error.PendingDeletion,
        };
    const location = vault.locate(note.path) orelse return error.UnsupportedFrontmatter;
    try requireIndexedLocation(note, location, args.org_id);
    if (location == .project) {
        const project = location.project.project;
        if (try codes.exists(db, "SELECT 1 FROM projects WHERE id = ? AND home_instance <> ''", &.{.{ .text = project }}))
            return error.RemoteNote;
    }
    const text = try vault.read(args.io, args.arena, args.home, note.path) orelse return error.MissingFile;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    return .{ .text = text, .version = Version.fromBytes(text) };
}

fn stale(current: Snapshot, note: repo.Summary, base_hash: []const u8) bool {
    return !equal(u8, &current.version.hash, base_hash) or !equal(u8, &current.version.hash, note.hash);
}

pub fn update(db: sqlite.Db, args: Target, input: Input) !Result {
    const note = args.note;
    const current = try read(db, args);
    if (stale(current, note, input.base_hash)) return .{ .stale = current.version.hash };
    const meta = try metadata(db, args);
    const now = ids.nowMs(args.io);
    const saved = try format(args.arena, .{
        .disk = note.path,
        .id = note.id,
        .created = note.created,
        .now = try repo.isoDate(args.arena, now),
        .before = current.text,
        .body = input.body,
        .existing_type = std.meta.stringToEnum(create_format.NoteType, note.type) orelse return error.CorruptRow,
        .existing_tags = note.tags,
        .existing_source_agent = meta.source_agent,
        .existing_confidence = meta.confidence,
        .note_type = input.note_type,
        .tags = input.tags,
        .confidence = input.confidence,
    });
    const home = try std.Io.Dir.cwd().openDir(args.io, args.home, .{ .iterate = true });
    defer home.close(args.io);
    try intent.apply(db, args.arena, args.io, home, current.version, .{ .update = .{
        .id = note.id,
        .disk = note.path,
        .base_hash = &current.version.hash,
        .note_type = @fromBackingInt(@intCast(@backingInt(saved.note_type))),
        .title = saved.note.title,
        .tags = saved.note.tags,
        .source_agent = saved.source_agent,
        .confidence = saved.confidence,
        .updated = now,
        .hash = &saved.note.hash,
        .title_key = saved.note.title_key,
        .body = saved.note.indexed_body,
        .links = saved.note.link_keys,
        .audit = try args.audit(current.text, saved.note.bytes, now),
    } });
    const summary = try repo.get(db, args.arena, note.id) orelse return error.CorruptRow;
    return .{ .updated = .{ .summary = summary, .body = saved.note.body, .redacted = saved.note.redacted } };
}

pub fn delete(db: sqlite.Db, args: Target, base_hash: []const u8) !void {
    const current = try read(db, args);
    if (stale(current, args.note, base_hash)) return error.StaleNote;
    const home = try std.Io.Dir.cwd().openDir(args.io, args.home, .{ .iterate = true });
    defer home.close(args.io);
    try intent.apply(db, args.arena, args.io, home, current.version, .{ .delete = .{
        .id = args.note.id,
        .disk = args.note.path,
        .base_hash = &current.version.hash,
        .audit = try args.audit(current.text, null, ids.nowMs(args.io)),
    } });
}
