const std = @import("std");
const codes = @import("../auth/codes.zig");
const json = @import("../json.zig");
const redact = @import("../logs/redact.zig").redactSecrets;
const tokens = @import("../mcp/tokens.zig");
const parity = @import("../parity.zig");
const policy = @import("../http/policy.zig");
const orgs = @import("../orgs/repo.zig");
const sqlite = @import("../db/sqlite.zig");
const lessons = @import("lessons.zig");
const repo = @import("repo.zig");
const vault = @import("vault.zig");

const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const max_reason = 500;
pub const max_attempts = 50;
pub const ParseError = error{ InvalidBody, OutOfMemory };
pub const Decision = enum { accept, reject };

pub const Input = struct {
    decision: Decision,
    reason: []const u8,
    body: ?[]const u8 = null,
};

pub const Request = struct {
    arena: Allocator,
    lesson_id: []const u8,
    input: Input,
    source: union(enum) {
        human: struct { org_slug: []const u8, actor: policy.Actor },
        agent: tokens.Identity,
    },
};

pub const Authorized = struct {
    lesson: lessons.View,
    reviewer_id: []const u8,
    confidence: f64,
};

pub const Snapshot = struct {
    lesson: lessons.View,
    reviewer_id: []const u8,
    body: []const u8,
    reason: []const u8,
    promotion: ?Promotion,
};

pub const Promotion = struct {
    scope: repo.Scope,
    org_id: []const u8,
    project_id: ?[]const u8 = null,
    member_id: ?[]const u8 = null,
    author_id: ?[]const u8,
    source_agent: []const u8,
    confidence: f64,
    tags: []const []const u8,
    slug: []const u8,

    pub fn file(promotion: Promotion, arena: Allocator, attempt: usize) ![]const u8 {
        if (attempt == 0 or attempt > max_attempts) return error.InvalidAttempt;
        const org_id = promotion.org_id;
        const dir = switch (promotion.scope) {
            .org => try std.fmt.allocPrint(arena, "orgs/{s}/org/lessons", .{org_id}),
            .project => try std.fmt.allocPrint(arena, "orgs/{s}/projects/{s}/lessons", .{ org_id, promotion.project_id orelse return error.InvalidPath }),
            .agent => try std.fmt.allocPrint(arena, "orgs/{s}/agents/{s}/lessons", .{ org_id, promotion.member_id orelse return error.InvalidPath }),
            .global => return error.InvalidPath,
        };
        const disk = if (attempt == 1)
            try std.fmt.allocPrint(arena, "{s}/{s}.md", .{ dir, promotion.slug })
        else
            try std.fmt.allocPrint(arena, "{s}/{s}-{d}.md", .{ dir, promotion.slug, attempt });
        switch (vault.locate(disk) orelse return error.InvalidPath) {
            .org => |id| if (promotion.scope != .org or !eql(u8, id, org_id)) return error.InvalidPath,
            .project => |owner| if (promotion.scope != .project or !eql(u8, owner.org, org_id) or !eql(u8, owner.project, promotion.project_id.?)) return error.InvalidPath,
            .agent => |owner| if (promotion.scope != .agent or !eql(u8, owner.org, org_id) or !eql(u8, owner.member, promotion.member_id.?)) return error.InvalidPath,
            .global => return error.InvalidPath,
        }
        return disk;
    }
};

fn string(value: ?std.json.Value) ParseError![]const u8 {
    const field = value orelse return error.InvalidBody;
    return if (field == .string) field.string else error.InvalidBody;
}

fn validateReason(reason: []const u8) ParseError!void {
    if ((parity.codePoints(reason) catch return error.InvalidBody) > max_reason) return error.InvalidBody;
}

pub fn parseValue(value: std.json.Value) ParseError!Input {
    if (value != .object) return error.InvalidBody;
    const fields = value.object;
    const decision = std.meta.stringToEnum(Decision, try string(fields.get("decision"))) orelse return error.InvalidBody;
    const reason = try string(fields.get("reason"));
    try validateReason(reason);
    return .{
        .decision = decision,
        .reason = reason,
        .body = if (fields.get("body")) |body| try string(body) else null,
    };
}

pub fn parse(arena: Allocator, raw: []const u8) ParseError!Input {
    const normalized = try parity.normalizeJsonSurrogates(arena, raw);
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, normalized, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidBody,
    };
    return parseValue(value);
}

fn currentAgent(db: sqlite.Db, arena: Allocator, identity: tokens.Identity) !orgs.MemberRow {
    if (!identity.hasScope("memory")) return error.ScopeMissing;
    const member_id = identity.member_id orelse return error.TokenNoMember;
    const org_id = identity.org_id orelse return error.TokenNoMember;
    const hash = identity.verified_hash orelse return error.TokenInvalid;
    if (identity.candidate_id != null) return error.TokenInvalid;
    const stmt = try codes.prepared(db,
        \\SELECT scopes FROM run_tokens
        \\WHERE hash = ? AND run_id = ? AND org_id = ? AND member_id = ? AND candidate_id IS NULL AND revoked_at IS NULL
    , &.{ .{ .text = &hash }, .{ .text = identity.run_id }, .{ .text = org_id }, .{ .text = member_id } });
    defer stmt.finalize();
    if (!try stmt.step()) return error.TokenInvalid;
    const scopes_text = (try stmt.textAlloc(arena, 0)) orelse return error.CorruptRow;
    const scopes = std.json.parseFromSliceLeaky([]json.Str, arena, scopes_text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CorruptRow,
    };
    for (scopes) |scope| {
        if (eql(u8, scope.text, "memory")) break;
    } else return error.ScopeMissing;
    const member = try orgs.memberById(db, arena, member_id) orelse return error.AgentMissing;
    if (member.kind != .agent) return error.AgentMissing;
    if (!eql(u8, member.orgId, org_id)) return error.OrgMismatch;
    if (!member.role.atLeast(.member)) return error.ForbiddenRole;
    if (member.paused) return error.Forbidden;
    return member;
}

const Record = struct { lesson: lessons.View, confidence: f64 };

fn text(stmt: sqlite.Stmt, arena: Allocator, column: c_int) ![]const u8 {
    return try stmt.textAlloc(arena, column) orelse error.CorruptRow;
}

fn lookup(db: sqlite.Db, arena: Allocator, lesson_id: []const u8) !?Record {
    const stmt = try codes.prepared(db,
        \\SELECT id, task_id, org_id, project_id, author_id, author_handle, body, scope, status,
        \\       reviewer_id, reason, note_id, created_at, decided_at, confidence
        \\FROM lessons WHERE id = ?
    , &.{.{ .text = lesson_id }});
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return .{
        .lesson = .{
            .id = try text(stmt, arena, 0),
            .taskId = try text(stmt, arena, 1),
            .orgId = try text(stmt, arena, 2),
            .projectId = try stmt.textAlloc(arena, 3),
            .authorId = try stmt.textAlloc(arena, 4),
            .authorHandle = try text(stmt, arena, 5),
            .body = try text(stmt, arena, 6),
            .scope = try text(stmt, arena, 7),
            .status = try text(stmt, arena, 8),
            .reviewerId = try stmt.textAlloc(arena, 9),
            .reason = try stmt.textAlloc(arena, 10),
            .noteId = try stmt.textAlloc(arena, 11),
            .createdAt = stmt.int(12),
            .decidedAt = if (stmt.isNull(13)) null else stmt.int(13),
            .task = null,
        },
        .confidence = stmt.real(14),
    };
}

pub fn get(db: sqlite.Db, arena: Allocator, org_id: []const u8, lesson_id: []const u8) !?lessons.View {
    const row = try lookup(db, arena, lesson_id) orelse return null;
    return if (eql(u8, row.lesson.orgId, org_id)) row.lesson else null;
}

pub fn authorize(db: sqlite.Db, request: Request) !Authorized {
    const arena = request.arena;
    const member = switch (request.source) {
        .human => |human| blk: {
            const org = try orgs.orgBySlug(db, arena, human.org_slug) orelse return error.NotFound;
            const member = try orgs.memberForUser(db, arena, org.id, human.actor.user_id) orelse return error.NotFound;
            if (member.kind != .human or !member.role.atLeast(.admin)) return error.ForbiddenRole;
            break :blk member;
        },
        .agent => |identity| try currentAgent(db, arena, identity),
    };
    const row = try lookup(db, arena, request.lesson_id) orelse return error.LessonNotFound;
    if (!eql(u8, row.lesson.orgId, member.orgId)) {
        return if (request.source == .human) error.LessonNotFound else error.Forbidden;
    }
    if (row.lesson.authorId) |author_id| if (eql(u8, author_id, member.id)) return error.Forbidden;
    return .{ .lesson = row.lesson, .confidence = row.confidence, .reviewer_id = member.id };
}

fn cleanBody(arena: Allocator, raw: []const u8) ![]const u8 {
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidLessonBody;
    const body = parity.jsTrim(try redact(arena, raw));
    const length = try parity.utf16Len(body);
    if (length < 20 or length > 600) return error.InvalidLessonBody;
    return body;
}

fn cleanReason(arena: Allocator, reason: []const u8) ![]const u8 {
    try validateReason(reason);
    const clean = try redact(arena, reason);
    var remaining: usize = max_reason;
    var it = (try std.unicode.Utf8View.init(clean)).iterator();
    while (it.nextCodepointSlice()) |part| {
        if (remaining == 0) return clean[0 .. it.i - part.len];
        const units: usize = if (part.len == 4) 2 else 1;
        if (units > remaining) return std.mem.concat(arena, u8, &.{ clean[0 .. it.i - part.len], "\u{fffd}" });
        remaining -= units;
    }
    return clean;
}

fn slugOf(arena: Allocator, body: []const u8, lesson_id: []const u8) ![]const u8 {
    const lower = try parity.jsLowerEmail(arena, body);
    var offset: usize = 0;
    var count: usize = 0;
    var slug: std.ArrayList(u8) = .empty;
    while (offset < lower.len and count < 6 and slug.items.len < 60) {
        if (!std.ascii.isAlphanumeric(lower[offset])) {
            offset += 1;
            continue;
        }
        if (count != 0) try slug.append(arena, '-');
        count += 1;
        const start = offset;
        while (offset < lower.len and std.ascii.isAlphanumeric(lower[offset])) offset += 1;
        try slug.appendSlice(arena, lower[start .. start + @min(offset - start, 60 - slug.items.len)]);
    }

    var suffix: [8]u8 = undefined;
    var start = suffix.len;
    var i = lesson_id.len;
    while (i > 0 and start > 0) {
        i -= 1;
        if (lesson_id[i] == '-') continue;
        start -= 1;
        suffix[start] = lesson_id[i];
    }
    return std.fmt.allocPrint(arena, "{s}-{s}", .{ if (slug.items.len == 0) "lesson" else slug.items, suffix[start..] });
}

pub fn plan(db: sqlite.Db, arena: Allocator, lesson: lessons.View, confidence: f64, body: []const u8) !Promotion {
    const scope = std.meta.stringToEnum(repo.Scope, lesson.scope) orelse return error.InvalidPath;
    const author = if (lesson.authorId) |id| try orgs.memberById(db, arena, id) else null;
    const live_author = if (author) |member|
        if (member.kind == .agent and eql(u8, member.orgId, lesson.orgId)) member else null
    else
        null;
    var promotion: Promotion = .{
        .scope = scope,
        .org_id = lesson.orgId,
        .author_id = if (live_author) |member| member.id else null,
        .source_agent = if (live_author) |member| member.handle else lesson.authorHandle,
        .confidence = confidence,
        .tags = &.{},
        .slug = try slugOf(arena, body, lesson.id),
    };
    switch (scope) {
        .org => {},
        .project => {
            const project_id = lesson.projectId orelse return error.Forbidden;
            if (!try repo.ownsProject(db, lesson.orgId, project_id)) return error.Forbidden;
            promotion.project_id = project_id;
        },
        .agent => promotion.member_id = promotion.author_id orelse return error.AuthorGone,
        .global => return error.InvalidPath,
    }
    _ = try promotion.file(arena, 1);

    const task = try codes.prepared(db, "SELECT number FROM tasks WHERE id = ? AND org_id = ?", &.{
        .{ .text = lesson.taskId }, .{ .text = lesson.orgId },
    });
    defer task.finalize();
    const number = if (try task.step()) task.int(0) else 0;
    const tags = try arena.alloc([]const u8, 3);
    tags[0] = "lesson";
    tags[1] = try std.fmt.allocPrint(arena, "task-{d}", .{number});
    tags[2] = try std.fmt.allocPrint(arena, "lesson-{s}", .{lesson.id});
    promotion.tags = tags;
    return promotion;
}

pub fn load(db: sqlite.Db, request: Request) !Snapshot {
    const authorized = try authorize(db, request);
    const lesson = authorized.lesson;
    if (!eql(u8, lesson.status, "pending")) return error.AlreadyDecided;
    const arena = request.arena;
    const reason = try cleanReason(arena, request.input.reason);
    const body = if (request.input.decision == .accept and request.input.body != null)
        try cleanBody(arena, request.input.body.?)
    else
        lesson.body;
    return .{
        .lesson = lesson,
        .reviewer_id = authorized.reviewer_id,
        .body = body,
        .reason = reason,
        .promotion = if (request.input.decision == .accept) try plan(db, arena, lesson, authorized.confidence, body) else null,
    };
}

const Rejection = struct {
    request: Request,
    now: i64,

    fn run(rejection: Rejection, db: sqlite.Db) !lessons.View {
        const snapshot = try load(db, rejection.request);
        const count = try codes.touched(db,
            \\UPDATE lessons SET status = 'rejected', reviewer_id = ?, reason = ?, decided_at = ?
            \\WHERE id = ? AND org_id = ? AND status = 'pending'
            \\RETURNING id
        , &.{
            .{ .text = snapshot.reviewer_id }, .{ .text = snapshot.reason },       .{ .int = rejection.now },
            .{ .text = snapshot.lesson.id },   .{ .text = snapshot.lesson.orgId },
        });
        if (count != 1) return error.AlreadyDecided;
        return (try get(db, rejection.request.arena, snapshot.lesson.orgId, snapshot.lesson.id)) orelse error.CorruptRow;
    }
};

pub fn reject(db: sqlite.Db, request: Request, now: i64) !lessons.View {
    if (request.input.decision != .reject) return error.InvalidBody;
    const rejection: Rejection = .{ .request = request, .now = now };
    if (db.inTransaction()) return rejection.run(db);
    return db.transaction(rejection, Rejection.run);
}

const testing = std.testing;
const token_hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const sibling_hash = "1123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const fixture_lesson_id = "01930000-0000-7000-8000-0012abcd1234";
const original_body = "Original note body recorded by the proposer.";
const identity_fixture: tokens.Identity = .{
    .run_id = "review-run",
    .scopes = &.{"memory"},
    .member_id = "reviewer",
    .org_id = "org-1",
    .candidate_id = null,
    .verified_hash = token_hash.*,
};

fn fixtureDb() !sqlite.Db {
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    errdefer db.close();
    try db.exec(@embedFile("migration_004"));
    try db.exec(@embedFile("migration_010"));
    try db.exec(@embedFile("migration_011"));
    try db.exec(@embedFile("migration_026"));
    try db.exec(
        \\ALTER TABLE run_tokens ADD COLUMN member_id TEXT;
        \\ALTER TABLE run_tokens ADD COLUMN org_id TEXT;
        \\ALTER TABLE run_tokens ADD COLUMN candidate_id TEXT;
        \\INSERT INTO orgs VALUES ('org-1', 'one', 'One', 0), ('org-2', 'two', 'Two', 0);
        \\INSERT INTO members (id, org_id, kind, user_id, agent_id, handle, display_name, role, created_at)
        \\VALUES ('admin', 'org-1', 'human', 'user-1', NULL, 'admin', 'Admin', 'admin', 0),
        \\       ('other-admin', 'org-2', 'human', 'user-1', NULL, 'admin', 'Admin', 'admin', 0),
        \\       ('reviewer', 'org-1', 'agent', NULL, 'reviewer-agent', 'reviewer', 'Reviewer', 'member', 0),
        \\       ('author', 'org-1', 'agent', NULL, 'author-agent', 'live-author', 'Author', 'viewer', 0);
        \\INSERT INTO projects (id, org_id, key, name, created_at)
        \\VALUES ('project-1', 'org-1', 'project', 'Project', 0), ('project-2', 'org-2', 'project', 'Project', 0);
        \\INSERT INTO grants VALUES ('mirror', 'project-2', 'org-1', 'write', 'user-1', 0);
        \\INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, created_by, created_at, updated_at)
        \\VALUES ('task-1', 'org-1', 'project-1', 23, 'Task', 'done', 0, 'user-1', 0, 0);
        \\INSERT INTO run_tokens (hash, run_id, scopes, created_at, member_id, org_id)
        \\VALUES ('
    ++ token_hash ++ "', 'review-run', '[\"memory\"]', 0, 'reviewer', 'org-1'),\n('" ++
        sibling_hash ++ "', 'review-run', '[\"memory\"]', 0, 'reviewer', 'org-1')");
    try db.exec(
        \\INSERT INTO lessons (id, task_id, org_id, project_id, author_id, author_handle, body, scope, type, confidence, status, created_at)
        \\VALUES ('
    ++ fixture_lesson_id ++ "', 'task-1', 'org-1', 'project-1', 'author', 'stored-author', '" ++
        original_body ++ "', 'project', 'lesson', 0.8, 'pending', 0)");
    return db;
}

fn repeat(comptime part: []const u8, comptime count: usize) [part.len * count]u8 {
    var bytes: [part.len * count]u8 = undefined;
    for (0..count) |i| @memcpy(bytes[i * part.len ..][0..part.len], part);
    return bytes;
}

fn agentRequest(arena: Allocator) Request {
    return .{
        .arena = arena,
        .lesson_id = fixture_lesson_id,
        .input = .{ .decision = .reject, .reason = "No action necessary." },
        .source = .{ .agent = identity_fixture },
    };
}

test "lesson decision validates the reason using code points and clips the redacted value using JS code units" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const feathers = repeat("🪶", 500);
    const valid = try parse(a, "{\"decision\":\"accept\",\"reason\":\"" ++ feathers ++ "\",\"body\":\"\",\"unknown\":true}");
    try testing.expectEqualStrings(&feathers, valid.reason);
    try testing.expectEqualStrings("", valid.body.?);
    try testing.expectEqualStrings(&repeat("🪶", 250), try cleanReason(a, valid.reason));
    const split = repeat("x", 499) ++ "🪶";
    try testing.expectEqualStrings(repeat("x", 499) ++ "\u{fffd}", try cleanReason(a, split));
    const secret = "secret=x " ++ repeat("z", 491);
    const redacted = try cleanReason(a, secret);
    try testing.expect(std.mem.startsWith(u8, redacted, "secret=[REDACTED:secret] "));
    try testing.expectEqual(@as(usize, 500), redacted.len);
    for ([_][]const u8{
        "[]",
        "{\"decision\":\"maybe\",\"reason\":\"\"}",
        "{\"decision\":\"reject\"}",
        "{\"decision\":\"reject\",\"reason\":[],\"body\":\"\"}",
        "{\"decision\":\"reject\",\"reason\":\"\",\"body\":null}",
        "{\"decision\":\"reject\",\"reason\":\"" ++ feathers ++ "x\"}",
    }) |bad| try testing.expectError(error.InvalidBody, parse(a, bad));
}

test "lesson decision rechecks the exact run token and live agent authority" {
    const db = try fixtureDb();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var request = agentRequest(arena.allocator());
    try testing.expectEqualStrings("reviewer", (try authorize(db, request)).reviewer_id);

    request.source.agent.verified_hash = null;
    try testing.expectError(error.TokenInvalid, authorize(db, request));
    request.source.agent = identity_fixture;
    request.source.agent.run_id = "other-run";
    try testing.expectError(error.TokenInvalid, authorize(db, request));
    request.source.agent = identity_fixture;
    request.source.agent.candidate_id = "candidate";
    try testing.expectError(error.TokenInvalid, authorize(db, request));
    request.source.agent = identity_fixture;
    try db.exec("UPDATE run_tokens SET candidate_id = 'candidate' WHERE hash = '" ++ token_hash ++ "'");
    try testing.expectError(error.TokenInvalid, authorize(db, request));
    try db.exec("UPDATE run_tokens SET candidate_id = NULL, scopes = '[\"chat\"]' WHERE hash = '" ++ token_hash ++ "'");
    try testing.expectError(error.ScopeMissing, authorize(db, request));
    try db.exec("UPDATE run_tokens SET revoked_at = 1, scopes = '[\"memory\"]' WHERE hash = '" ++ token_hash ++ "'");
    try testing.expectError(error.TokenInvalid, authorize(db, request));
    try db.exec("DELETE FROM run_tokens WHERE hash = '" ++ token_hash ++ "'");
    try testing.expectError(error.TokenInvalid, authorize(db, request));

    request.source.agent.verified_hash = sibling_hash.*;
    try db.exec("UPDATE members SET paused = 1 WHERE id = 'reviewer'");
    try testing.expectError(error.Forbidden, authorize(db, request));
    try db.exec("UPDATE members SET paused = 0, role = 'viewer' WHERE id = 'reviewer'");
    try testing.expectError(error.ForbiddenRole, authorize(db, request));
    try db.exec("UPDATE members SET role = 'member', org_id = 'org-2' WHERE id = 'reviewer'");
    try testing.expectError(error.OrgMismatch, authorize(db, request));
    try db.exec("UPDATE members SET org_id = 'org-1' WHERE id = 'reviewer'");
    try db.exec("UPDATE lessons SET author_id = 'reviewer'");
    try testing.expectError(error.Forbidden, authorize(db, request));
    try db.exec("UPDATE lessons SET author_id = 'author', org_id = 'org-2'");
    try testing.expectError(error.Forbidden, authorize(db, request));
    try db.exec("DELETE FROM members WHERE id = 'reviewer'");
    try testing.expectError(error.AgentMissing, authorize(db, request));
}

test "lesson decision HTTP admin can reject once with redaction, preserving the unedited lesson" {
    const db = try fixtureDb();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var request = agentRequest(arena.allocator());
    request.source = .{ .human = .{ .org_slug = "two", .actor = .{ .user_id = "user-1", .instance_admin = true } } };
    try testing.expectError(error.LessonNotFound, reject(db, request, 123));
    request.source.human.org_slug = "one";
    request.source.human.actor.user_id = "stranger";
    try testing.expectError(error.NotFound, reject(db, request, 123));
    request.source.human.actor.user_id = "user-1";
    try db.exec("UPDATE members SET role = 'member' WHERE id = 'admin'");
    try testing.expectError(error.ForbiddenRole, reject(db, request, 123));
    try db.exec("UPDATE members SET role = 'admin' WHERE id = 'admin'");
    try db.exec("UPDATE lessons SET author_id = 'admin'");
    try testing.expectError(error.Forbidden, reject(db, request, 123));
    try db.exec("UPDATE lessons SET author_id = 'author'");
    request.input = .{ .decision = .reject, .reason = "secret=example", .body = "x" };
    const decided = try reject(db, request, 123);
    try testing.expectEqualStrings("rejected", decided.status);
    try testing.expectEqualStrings("admin", decided.reviewerId.?);
    try testing.expectEqualStrings("secret=[REDACTED:secret]", decided.reason.?);
    try testing.expectEqualStrings(original_body, decided.body);
    try testing.expectEqual(@as(?i64, 123), decided.decidedAt);
    try testing.expectEqual(null, decided.noteId);
    try testing.expectError(error.AlreadyDecided, reject(db, request, 124));
    try testing.expectEqualStrings("rejected", (try authorize(db, request)).lesson.status);
    try testing.expectEqual(null, try get(db, request.arena, "org-2", fixture_lesson_id));
}

test "lesson decision plans canonical scope and note metadata from current ownership without writing" {
    const db = try fixtureDb();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var request = agentRequest(a);
    request.input = .{ .decision = .accept, .reason = "Ready.", .body = " \u{3000}K İ Two THREE Four Five Six Seven token=example  " };
    const snapshot = try load(db, request);
    const promotion = snapshot.promotion.?;
    try testing.expectEqualStrings("K İ Two THREE Four Five Six Seven token=[REDACTED:secret]", snapshot.body);
    try testing.expectEqualStrings(original_body, snapshot.lesson.body);
    try testing.expectEqualStrings("live-author", promotion.source_agent);
    try testing.expectEqualStrings("author", promotion.author_id.?);
    try testing.expectEqual(.project, promotion.scope);
    try testing.expectEqual(@as(f64, 0.8), promotion.confidence);
    try testing.expectEqualStrings("lesson", promotion.tags[0]);
    try testing.expectEqualStrings("task-23", promotion.tags[1]);
    try testing.expectEqualStrings("lesson-" ++ fixture_lesson_id, promotion.tags[2]);
    try testing.expectEqualStrings("orgs/org-1/projects/project-1/lessons/k-i-two-three-four-five-abcd1234.md", try promotion.file(a, 1));
    try testing.expectEqualStrings("orgs/org-1/projects/project-1/lessons/k-i-two-three-four-five-abcd1234-50.md", try promotion.file(a, 50));
    try testing.expectError(error.InvalidAttempt, promotion.file(a, 51));
    try testing.expectEqualStrings("pending", (try get(db, a, "org-1", fixture_lesson_id)).?.status);

    try db.exec("UPDATE lessons SET project_id = 'project-2'");
    try testing.expectError(error.Forbidden, load(db, request));
    try db.exec("UPDATE lessons SET project_id = 'project-1', scope = 'agent'");
    try testing.expect(std.mem.startsWith(u8, try (try load(db, request)).promotion.?.file(a, 1), "orgs/org-1/agents/author/lessons/"));
    try db.exec("UPDATE members SET org_id = 'org-2' WHERE id = 'author'");
    try testing.expectError(error.AuthorGone, load(db, request));
    try db.exec("DELETE FROM members WHERE id = 'author'");
    try testing.expectError(error.AuthorGone, load(db, request));
    request.input.body = &repeat("📚", 10);
    for ([_][]const u8{ "org", "project" }) |scope| {
        try codes.execute(db, "UPDATE lessons SET scope = ?", &.{.{ .text = scope }});
        const retained = (try load(db, request)).promotion.?;
        try testing.expectEqualStrings("stored-author", retained.source_agent);
        try testing.expectEqual(null, retained.author_id);
        try testing.expect(std.mem.endsWith(u8, try retained.file(a, 1), "/lessons/lesson-abcd1234.md"));
    }
}

test "lesson decision checks edited accepted body length after trim and redaction" {
    const db = try fixtureDb();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var request = agentRequest(arena.allocator());
    request.input = .{ .decision = .accept, .reason = "" };
    try db.exec("UPDATE lessons SET body = 'old short text'");
    try testing.expectEqualStrings("old short text", (try load(db, request)).body);
    for ([_][]const u8{ repeat("🪶", 9) ++ " ", repeat("🪶", 300) ++ "x" }) |bad| {
        request.input.body = bad;
        try testing.expectError(error.InvalidLessonBody, load(db, request));
    }
    request.input.body = &repeat("🪶", 300);
    try testing.expectEqualStrings(request.input.body.?, (try load(db, request)).body);
    request.input.body = "secret=x";
    try testing.expectEqualStrings("secret=[REDACTED:secret]", (try load(db, request)).body);
}
