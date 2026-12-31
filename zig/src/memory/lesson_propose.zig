const std = @import("std");
const board = @import("../board/repo.zig");
const codes = @import("../auth/codes.zig");
const ids = @import("../ids.zig");
const laya = @import("../laya/client.zig");
const lesson_wakes = @import("lesson_wakes.zig");
const note = @import("../laya/note.zig");
const orgs = @import("../orgs/repo.zig");
const parity = @import("../parity.zig");
const redact = @import("../logs/redact.zig").redactSecrets;
const sqlite = @import("../db/sqlite.zig");
const tools = @import("../mcp/tools.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const eql = std.mem.eql;
const max_lessons = 3;

pub const Classifier = struct {
    context: *anyopaque,
    classify: *const fn (*anyopaque, []const u8) anyerror!note.Classification,

    pub fn fromClient(client: *laya.Client) Classifier {
        return .{ .context = client, .classify = classifyWithClient };
    }

    fn classifyWithClient(context: *anyopaque, body: []const u8) !note.Classification {
        return note.classifyLesson(@ptrCast(@alignCast(context)), body);
    }
};

pub const Event = struct {
    org_id: []const u8,
    task_id: []const u8,
    author_id: []const u8,
    lesson_ids: []const []const u8,
};

pub const ToolOutcome = struct {
    result: tools.Result,
    event: ?Event = null,
};

const Input = struct {
    arena: Allocator,
    token_hash: []const u8,
    run_id: []const u8,
    org_id: []const u8,
    member_id: []const u8,
    task_id: []const u8,
};

const Checked = union(enum) {
    failure: []const u8,
    ok: struct { project_id: []const u8, handle: []const u8 },
};

fn checkTask(db: sqlite.Db, input: Input) !Checked {
    const token = try codes.prepared(db,
        \\SELECT scopes FROM run_tokens
        \\WHERE hash = ? AND run_id = ? AND org_id = ? AND member_id = ? AND candidate_id IS NULL
    , &.{
        .{ .text = input.token_hash },
        .{ .text = input.run_id },
        .{ .text = input.org_id },
        .{ .text = input.member_id },
    });
    defer token.finalize();
    if (!try token.step()) return .{ .failure = "run token is no longer valid" };
    const scopes_text = (try token.text(0)) orelse return error.CorruptRow;
    const scopes = try std.json.parseFromSliceLeaky([]const []const u8, input.arena, scopes_text, .{});
    for (scopes) |scope| {
        if (eql(u8, scope, "memory")) break;
    } else return .{ .failure = "token lacks memory scope" };

    const mismatch: Checked = .{ .failure = "token does not match the member" };
    const member = try orgs.memberById(db, input.arena, input.member_id) orelse return mismatch;
    if (!eql(u8, member.orgId, input.org_id)) return mismatch;
    if (member.role == .viewer) return .{ .failure = "you are not allowed to do that here" };
    if (member.kind != .agent) return .{ .failure = "only an agent proposes lessons" };

    const missing: Checked = .{ .failure = "no such task" };
    const task = try board.task(db, input.arena, input.task_id) orelse return missing;
    if (!eql(u8, task.orgId, input.org_id)) return missing;
    if (task.assigneeId == null or !eql(u8, task.assigneeId.?, member.id)) return .{ .failure = "the task is not yours" };
    if (!eql(u8, task.status, "done")) return .{ .failure = "the task is not done yet" };
    return .{ .ok = .{ .project_id = task.projectId, .handle = member.handle } };
}

fn cleanBody(arena: Allocator, raw: []const u8) !?[]const u8 {
    const body = parity.jsTrim(try redact(arena, raw));
    const length = try parity.utf16Len(body);
    return if (length >= 20 and length <= 600) body else null;
}

const Row = struct {
    id: []const u8,
    body: []const u8,
    class: note.Classification,
};

const Insert = struct {
    input: Input,
    rows: []const Row,
    lesson_ids: []const []const u8,
    io: std.Io,
    now: i64,
};

fn insertAll(db: sqlite.Db, args: Insert) !?[]const u8 {
    const input = args.input;
    const checked = try checkTask(db, input);
    if (checked == .failure) return checked.failure;

    const earlier = try codes.prepared(db, "SELECT 1 FROM lessons WHERE task_id = ? AND author_id = ? LIMIT 1", &.{
        .{ .text = input.task_id },
        .{ .text = input.member_id },
    });
    defer earlier.finalize();
    if (try earlier.step()) return "lessons for this task were already proposed";

    const stmt = try db.prepare(
        \\INSERT INTO lessons (id, task_id, org_id, project_id, author_id, author_handle, run_id, body, scope, type, confidence, status, created_at)
        \\VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'lesson', ?, 'pending', ?)
    );
    defer stmt.finalize();
    for (args.rows) |row| {
        try stmt.bindText(1, row.id);
        try stmt.bindText(2, input.task_id);
        try stmt.bindText(3, input.org_id);
        try stmt.bindText(4, checked.ok.project_id);
        try stmt.bindText(5, input.member_id);
        try stmt.bindText(6, checked.ok.handle);
        try stmt.bindText(7, input.run_id);
        try stmt.bindText(8, row.body);
        try stmt.bindText(9, @tagName(row.class.scope));
        try stmt.bindReal(10, row.class.confidence);
        try stmt.bindInt(11, args.now);
        _ = try stmt.step();
        try stmt.reset();
    }
    try lesson_wakes.enqueue(db, args.io, input.arena, input.org_id, input.member_id, input.task_id, args.lesson_ids, args.now);
    return null;
}

fn invalidType(arena: Allocator, issues: *std.ArrayList([]const u8), path: []const u8, expected: []const u8, value: ?Value) !void {
    try issues.append(arena, try std.fmt.allocPrint(arena, "Invalid input: expected {s}, received {s} at {s}", .{ expected, tools.jsKind(value), path }));
}

fn refusal(message: []const u8) ToolOutcome {
    return .{ .result = .{ .is_error = true, .text = message } };
}

pub fn run(ctx: *tools.Ctx, token_hash: []const u8, classifier: ?Classifier) !ToolOutcome {
    const arena = ctx.arena;
    const fields = if (ctx.args) |value| switch (value) {
        .object => value.object,
        else => return refusal("invalid arguments"),
    } else std.json.ObjectMap{};
    var issues: std.ArrayList([]const u8) = .empty;
    const task_id = fields.get("taskId");
    if (task_id == null or task_id.? != .string) try invalidType(arena, &issues, "taskId", "string", task_id);
    const lessons = fields.get("lessons");
    var items: []const Value = &.{};
    if (lessons == null or lessons.? != .array) {
        try invalidType(arena, &issues, "lessons", "array", lessons);
    } else {
        items = lessons.?.array.items;
        if (items.len == 0) {
            try issues.append(arena, "Too small: expected array to have >=1 items at lessons");
        } else if (items.len > max_lessons) {
            try issues.append(arena, "Too big: expected array to have <=3 items at lessons");
        } else {
            for (items, 0..) |item, index| {
                if (item != .string) try invalidType(arena, &issues, try std.fmt.allocPrint(arena, "lessons[{d}]", .{index}), "string", item);
            }
        }
    }
    if (issues.items.len != 0) {
        return refusal(try std.fmt.allocPrint(arena, "MCP error -32602: Input validation error: Invalid arguments for tool {s}: {s}", .{
            ctx.tool.name, try std.mem.join(arena, "\n", issues.items),
        }));
    }

    if (tools.requireScope(ctx)) |refused| return .{ .result = refused };
    const input: Input = .{
        .arena = arena,
        .token_hash = token_hash,
        .run_id = ctx.identity.run_id,
        .org_id = ctx.identity.org_id orelse return refusal("token has no member"),
        .member_id = ctx.identity.member_id orelse return refusal("token has no member"),
        .task_id = task_id.?.string,
    };
    const checked = try codes.run(ctx.app, input, checkTask);
    if (checked == .failure) return refusal(checked.failure);

    var row_storage: [max_lessons]Row = undefined;
    const rows = row_storage[0..items.len];
    for (rows, items) |*row, item| {
        row.body = try cleanBody(arena, item.string) orelse return refusal("a lesson is 20 to 600 characters");
    }

    const lesson_ids = try arena.alloc([]const u8, items.len);
    for (rows, lesson_ids) |*row, *lesson_id| {
        row.class = if (classifier) |provider| try provider.classify(provider.context, row.body) else .{};
        row.id = try arena.dupe(u8, &ids.uuidV7(ctx.app.io));
        lesson_id.* = row.id;
    }
    const result = try std.fmt.allocPrint(arena, "proposed {d} lesson(s): {s}", .{ rows.len, try std.mem.join(arena, ", ", lesson_ids) });
    if (try codes.runTx(ctx.app, Insert{
        .input = input,
        .rows = rows,
        .lesson_ids = lesson_ids,
        .io = ctx.app.io,
        .now = ids.nowMs(ctx.app.io),
    }, insertAll)) |message| {
        return refusal(message);
    }
    return .{
        .result = .{ .text = result },
        .event = .{
            .org_id = input.org_id,
            .task_id = input.task_id,
            .author_id = input.member_id,
            .lesson_ids = lesson_ids,
        },
    };
}

const Fixture = @import("../auth/fixture.zig").Fixture;
const sessions = @import("../auth/sessions.zig");
const tokens = @import("../mcp/tokens.zig");
const testing = std.testing;

const sample = "Keep the review fixture local to the test process.";

fn seed(fx: *Fixture) !void {
    try fx.run(
        \\INSERT INTO orgs (id, name, slug, created_at) VALUES ('o', 'Org', 'org', 1), ('x', 'External', 'external', 1);
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
        \\VALUES ('a', 'o', 'agent', 'test-agent', 'author', 'Author', 'member', 1),
        \\       ('b', 'o', 'agent', 'test-agent', 'other', 'Other', 'member', 1);
        \\INSERT INTO teams (id, org_id, name, created_at) VALUES ('g', 'o', 'Team', 1);
        \\INSERT INTO team_members (team_id, member_id) VALUES ('g', 'a'), ('g', 'b');
        \\INSERT INTO projects (id, org_id, key, name, created_at)
        \\VALUES ('p', 'o', 'local', 'Local', 1), ('px', 'x', 'other', 'Other', 1);
        \\INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, assignee_id, created_by, created_at, updated_at)
        \\VALUES ('t', 'o', 'p', 1, 'Local task', 'done', 1, 'a', 'a', 1, 1),
        \\       ('tx', 'x', 'px', 1, 'External task', 'done', 1, 'a', 'a', 1, 1);
    );
}

fn mint(fx: *Fixture, scopes: []const tokens.Scope) ![tokens.token_len]u8 {
    return tokens.mint(&fx.app, "r", scopes, .{ .member = .{ .member_id = "a", .org_id = "o" } }, 1);
}

fn call(fx: *Fixture, arena: Allocator, token: []const u8, json_body: []const u8, classifier: ?Classifier) !ToolOutcome {
    var ctx: tools.Ctx = .{
        .arena = arena,
        .app = &fx.app,
        .deps = &.{},
        .identity = (try tokens.verify(&fx.app, arena, token)).?,
        .tool = tools.find("lesson_propose").?,
        .args = try std.json.parseFromSliceLeaky(Value, arena, json_body, .{}),
    };
    return run(&ctx, &sessions.tokenHash(token), classifier);
}

fn count(fx: *Fixture) !i64 {
    const stmt = try fx.db.prepare("SELECT count(*) FROM lessons");
    defer stmt.finalize();
    try testing.expect(try stmt.step());
    return stmt.int(0);
}

const Fake = struct {
    fx: *Fixture,
    change: ?[:0]const u8 = null,
    calls: usize = 0,
    text: ?[]const u8 = null,

    fn classifier(self: *Fake) Classifier {
        return .{ .context = self, .classify = classify };
    }

    fn classify(ptr: *anyopaque, body: []const u8) !note.Classification {
        const self: *Fake = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        self.text = body;
        if (self.change) |sql| try self.fx.db.exec(sql);
        return .{ .scope = .org, .confidence = 0.9 };
    }
};

test "lesson_propose stores one complete proposal after redaction and returns its event" {
    const fx = try Fixture.create(testing.allocator, testing.io);
    defer fx.destroy();
    try seed(fx);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const token = try mint(fx, &.{.memory});
    var fake: Fake = .{ .fx = fx };

    const out = try call(fx, a, &token,
        \\{"taskId":"t","lessons":["Keep the review fixture local to the test process.","\uFEFF Avoid printing bearer fixture-secret-123 during review. \u3000"]}
    , fake.classifier());
    try testing.expect(!out.result.is_error);
    const event = out.event.?;
    try testing.expectEqualStrings("o", event.org_id);
    try testing.expectEqualStrings("t", event.task_id);
    try testing.expectEqualStrings("a", event.author_id);
    try testing.expectEqual(@as(usize, 2), event.lesson_ids.len);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "proposed 2 lesson(s): {s}, {s}", .{ event.lesson_ids[0], event.lesson_ids[1] }), out.result.text);
    try testing.expectEqual(@as(usize, 2), fake.calls);
    const sanitized = "Avoid printing [REDACTED:bearer] during review.";
    try testing.expectEqualStrings(sanitized, fake.text.?);

    const stmt = try fx.db.prepare("SELECT id, task_id, org_id, project_id, author_id, author_handle, run_id, body, scope, type, confidence, status, created_at FROM lessons ORDER BY id");
    defer stmt.finalize();
    var created: ?i64 = null;
    for (event.lesson_ids, [_][]const u8{ sample, sanitized }) |id, body| {
        try testing.expect(try stmt.step());
        for ([_][]const u8{ id, "t", "o", "p", "a", "author", "r", body, "org", "lesson" }, 0..) |value, index| {
            try testing.expectEqualStrings(value, (try stmt.text(@intCast(index))).?);
        }
        try testing.expectEqual(@as(f64, 0.9), stmt.real(10));
        try testing.expectEqualStrings("pending", (try stmt.text(11)).?);
        if (created) |now| try testing.expectEqual(now, stmt.int(12)) else created = stmt.int(12);
    }
    try testing.expect(!try stmt.step());
    const wake = try fx.db.prepare("SELECT member_id, status, detail FROM wakeups WHERE task_id = 't' AND reason = 'lesson_review'");
    defer wake.finalize();
    try testing.expect(try wake.step());
    try testing.expectEqualStrings("b", (try wake.text(0)).?);
    try testing.expectEqualStrings("pending", (try wake.text(1)).?);
    try testing.expectEqualStrings(try std.json.Stringify.valueAlloc(a, .{ .lessonIds = event.lesson_ids }, .{}), (try wake.text(2)).?);
    try testing.expect(!try wake.step());
    const duplicate = try call(fx, a, &token, "{\"taskId\":\"t\",\"lessons\":[\"" ++ sample ++ "\"]}", null);
    try testing.expectEqualStrings("lessons for this task were already proposed", duplicate.result.text);
    try testing.expect(duplicate.result.is_error and duplicate.event == null);
    try testing.expectEqual(@as(i64, 2), try count(fx));
}

test "lesson_propose validates complete input and task eligibility before calling the classifier" {
    const fx = try Fixture.create(testing.allocator, testing.io);
    defer fx.destroy();
    try seed(fx);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const token = try mint(fx, &.{.memory});
    const report = try mint(fx, &.{.report});
    var fake: Fake = .{ .fx = fx };
    const valid = "{\"taskId\":\"t\",\"lessons\":[\"" ++ sample ++ "\"]}";
    const missing_scope = try call(fx, a, &report, valid, fake.classifier());
    try testing.expectEqualStrings("token lacks memory scope", missing_scope.result.text);
    const bad_args = try call(fx, a, &token, "{\"taskId\":false,\"lessons\":[4, null]}", fake.classifier());
    try testing.expectEqualStrings(
        "MCP error -32602: Input validation error: Invalid arguments for tool lesson_propose: Invalid input: expected string, received boolean at taskId\n" ++
            "Invalid input: expected string, received number at lessons[0]\nInvalid input: expected string, received null at lessons[1]",
        bad_args.result.text,
    );
    const large = try call(fx, a, &token, "{\"taskId\":\"t\",\"lessons\":[\"\",\"\",\"\",\"\"]}", fake.classifier());
    try testing.expect(std.mem.endsWith(u8, large.result.text, "Too big: expected array to have <=3 items at lessons"));
    const cross_org = try call(fx, a, &token, "{\"taskId\":\"tx\",\"lessons\":[\"" ++ sample ++ "\"]}", fake.classifier());
    try testing.expectEqualStrings("no such task", cross_org.result.text);
    const too_short = try call(fx, a, &token, "{\"taskId\":\"t\",\"lessons\":[\"" ++ sample ++ "\",\"bearer very-long-fixture-secret-123\"]}", fake.classifier());
    try testing.expectEqualStrings("a lesson is 20 to 600 characters", too_short.result.text);
    try testing.expectEqual(@as(usize, 0), fake.calls);
    try testing.expectEqual(@as(i64, 0), try count(fx));
}

test "lesson_propose counts trimmed UTF-16 units through both endpoints" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var input: [1201]u8 = undefined;
    for (0..300) |index| @memcpy(input[index * 4 ..][0..4], "🙂");
    input[1200] = 'a';
    try testing.expect((try cleanBody(a, input[0..36])) == null);
    try testing.expectEqualStrings(input[0..40], (try cleanBody(a, input[0..40])).?);
    try testing.expectEqualStrings(input[0..1200], (try cleanBody(a, input[0..1200])).?);
    try testing.expect((try cleanBody(a, input[0..1201])) == null);
}

test "lesson_propose refuses changes to task and token made during classification" {
    const scenarios = .{
        .{ "UPDATE tasks SET status = 'todo' WHERE id = 't'", "the task is not done yet" },
        .{ "UPDATE tasks SET assignee_id = 'b' WHERE id = 't'", "the task is not yours" },
        .{ "UPDATE members SET role = 'viewer' WHERE id = 'a'", "you are not allowed to do that here" },
        .{ "UPDATE members SET org_id = 'x' WHERE id = 'a'", "token does not match the member" },
        .{ "UPDATE run_tokens SET scopes = '[\"report\"]' WHERE run_id = 'r'", "token lacks memory scope" },
        .{ "DELETE FROM run_tokens WHERE run_id = 'r'", "run token is no longer valid" },
    };
    inline for (scenarios) |scenario| {
        const fx = try Fixture.create(testing.allocator, testing.io);
        defer fx.destroy();
        try seed(fx);
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const token = try mint(fx, &.{.memory});
        var fake: Fake = .{ .fx = fx, .change = scenario[0] };
        const out = try call(fx, arena.allocator(), &token, "{\"taskId\":\"t\",\"lessons\":[\"" ++ sample ++ "\"]}", fake.classifier());
        try testing.expectEqualStrings(scenario[1], out.result.text);
        try testing.expect(out.result.is_error and out.event == null);
        try testing.expectEqual(@as(usize, 1), fake.calls);
        try testing.expectEqual(@as(i64, 0), try count(fx));
    }
}

test "lesson_propose rolls back the full batch when an insert fails" {
    const fx = try Fixture.create(testing.allocator, testing.io);
    defer fx.destroy();
    try seed(fx);
    try fx.run("CREATE TRIGGER refuse_second_lesson BEFORE INSERT ON lessons WHEN NEW.body LIKE 'Second%' BEGIN SELECT RAISE(ABORT, 'fixture rejected'); END");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const token = try mint(fx, &.{.memory});
    try testing.expectError(error.Constraint, call(fx, arena.allocator(), &token,
        \\{"taskId":"t","lessons":["Keep the review fixture local to the test process.","Second insert fails inside the transaction."]}
    , null));
    try testing.expectEqual(@as(i64, 0), try count(fx));
    try fx.run("CREATE TRIGGER refuse_review_wake BEFORE INSERT ON wakeups WHEN NEW.reason = 'lesson_review' BEGIN SELECT RAISE(ABORT, 'fixture rejected'); END");
    try testing.expectError(error.Constraint, call(fx, arena.allocator(), &token, "{\"taskId\":\"t\",\"lessons\":[\"" ++ sample ++ "\"]}", null));
    try testing.expectEqual(@as(i64, 0), try count(fx));
    try fx.run("DROP TRIGGER refuse_review_wake");
    const retry = try call(fx, arena.allocator(), &token, "{\"taskId\":\"t\",\"lessons\":[\"" ++ sample ++ "\"]}", null);
    try testing.expect(!retry.result.is_error);
    const stmt = try fx.db.prepare("SELECT scope, confidence FROM lessons");
    defer stmt.finalize();
    try testing.expect(try stmt.step());
    try testing.expectEqualStrings("project", (try stmt.text(0)).?);
    try testing.expectEqual(@as(f64, 0.5), stmt.real(1));
}
