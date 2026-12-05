const std = @import("std");
const client_mod = @import("client.zig");
const log_text = @import("../logs/text.zig");
const parity = @import("../parity.zig");
const stub_mod = @import("../guard/laya_stub.zig");
const triage_mod = @import("../router/triage.zig");

const Client = client_mod.Client;
const Allocator = std.mem.Allocator;
const max_text_units = 1500;
const minimum_probability = 0.5;

const JsonText = struct {
    units: []const u16,

    pub fn jsonStringify(self: JsonText, jw: anytype) !void {
        try jw.beginWriteRaw();
        try log_text.writeJsonString(jw.writer, self.units);
        jw.endWriteRaw();
    }
};

const State = struct { text: JsonText };

const difficulty_criteria = [_]client_mod.Criterion{
    .{ .key = "easy", .text = "a small, well understood change" },
    .{ .key = "medium", .text = "needs some design or reading of existing code" },
    .{ .key = "hard", .text = "unclear, risky or touches many parts" },
};
const type_criteria = [_]client_mod.Criterion{
    .{ .key = "feature", .text = "new behaviour" },
    .{ .key = "bugfix", .text = "something is broken" },
    .{ .key = "refactor", .text = "restructure without changing behaviour" },
    .{ .key = "test", .text = "write or fix tests" },
    .{ .key = "docs", .text = "documentation" },
    .{ .key = "review", .text = "review someone else's work" },
    .{ .key = "ops", .text = "deploy, CI, infrastructure" },
    .{ .key = "research", .text = "investigate and report" },
};
const specialty_criteria = [_]client_mod.Criterion{
    .{ .key = "frontend", .text = "UI, CSS, browser code" },
    .{ .key = "backend", .text = "server code, APIs, business logic" },
    .{ .key = "database", .text = "schema, queries, migrations" },
    .{ .key = "devops", .text = "CI, deploy, containers, servers" },
    .{ .key = "security", .text = "auth, secrets, vulnerabilities" },
    .{ .key = "writing", .text = "docs, copy, release notes" },
    .{ .key = "mobile", .text = "iOS or Android apps" },
    .{ .key = "unknown", .text = "unclear or mixed" },
};
const size_criteria = [_]client_mod.Criterion{
    .{ .key = "xs", .text = "minutes, a one-line change" },
    .{ .key = "s", .text = "about an hour" },
    .{ .key = "m", .text = "about half a day" },
    .{ .key = "l", .text = "a few days" },
    .{ .key = "xl", .text = "a week or more" },
};
const questions = [_]client_mod.NamedQuestion{
    .{ .name = "difficulty", .question = .{ .choice = .{ .instructions = "How hard is the work described in `text`?", .criteria = &difficulty_criteria } } },
    .{ .name = "taskType", .question = .{ .choice = .{ .instructions = "What kind of work is `text`?", .criteria = &type_criteria } } },
    .{ .name = "specialty", .question = .{ .choice = .{ .instructions = "Which skill does `text` mainly need?", .criteria = &specialty_criteria } } },
    .{ .name = "size", .question = .{ .choice = .{ .instructions = "How much work is `text` for one person?", .criteria = &size_criteria } } },
};

fn appendUtf16(out: *std.ArrayList(u16), allocator: Allocator, cp: u21) Allocator.Error!void {
    if (cp < 0x10000) return out.append(allocator, @intCast(cp));
    const value = cp - 0x10000;
    try out.append(allocator, @intCast(0xd800 + (value >> 10)));
    try out.append(allocator, @intCast(0xdc00 + (value & 0x3ff)));
}

fn lowerProjection(allocator: Allocator, units: []const u16) Allocator.Error![]u16 {
    var lowered: std.ArrayList(u16) = .empty;
    errdefer lowered.deinit(allocator);
    var i: usize = 0;
    while (i < units.len) : (i += 1) {
        const unit = units[i];
        if (unit >= 0xd800 and unit < 0xdc00 and i + 1 < units.len and units[i + 1] >= 0xdc00 and units[i + 1] < 0xe000) {
            const cp: u21 = 0x10000 + ((@as(u21, unit) - 0xd800) << 10) + (units[i + 1] - 0xdc00);
            try appendUtf16(&lowered, allocator, log_text.lowerCp(cp));
            i += 1;
        } else if (unit >= 0xd800 and unit < 0xe000) {
            try lowered.append(allocator, unit);
        } else if (unit == 0x0130) {
            try lowered.appendSlice(allocator, &.{ 'i', 0x0307 });
        } else if (unit == 0x212a) {
            try lowered.append(allocator, 'k');
        } else {
            try lowered.append(allocator, @intCast(log_text.lowerCp(unit)));
        }
    }
    return lowered.toOwnedSlice(allocator);
}

fn asciiWord(unit: u16) bool {
    return unit == '_' or (unit >= 'a' and unit <= 'z') or (unit >= 'A' and unit <= 'Z') or (unit >= '0' and unit <= '9');
}

fn contains(units: []const u16, needle: []const u8, left_boundary: bool, right_boundary: bool) bool {
    if (needle.len > units.len) return false;
    for (0..units.len - needle.len + 1) |start| {
        if (left_boundary and start > 0 and asciiWord(units[start - 1])) continue;
        var matches = true;
        for (needle, 0..) |byte, offset| {
            if (units[start + offset] != byte) {
                matches = false;
                break;
            }
        }
        if (!matches) continue;
        const end = start + needle.len;
        if (right_boundary and end < units.len and asciiWord(units[end])) continue;
        return true;
    }
    return false;
}

fn firstType(units: []const u16) triage_mod.TaskType {
    if (contains(units, "fix", true, false) or contains(units, "bug", true, false) or contains(units, "crash", true, false)) return .bugfix;
    if (contains(units, "test", true, false)) return .@"test";
    if (contains(units, "doc", true, false) or contains(units, "readme", false, false)) return .docs;
    if (contains(units, "refactor", true, false) or contains(units, "rename", true, false) or contains(units, "clean", true, false)) return .refactor;
    if (contains(units, "deploy", true, false) or contains(units, "docker", true, false) or contains(units, "ci", true, true)) return .ops;
    return .feature;
}

fn firstSpecialty(units: []const u16) ?triage_mod.Specialty {
    if (contains(units, "sql", true, false) or contains(units, "migration", true, false) or contains(units, "query", true, false) or contains(units, "schema", true, false) or contains(units, "index", true, false)) return .database;
    if (contains(units, "css", true, false) or contains(units, "page", true, false) or contains(units, "component", true, false) or contains(units, "ui", true, true)) return .frontend;
    if (contains(units, "endpoint", true, false) or contains(units, "server", true, false) or contains(units, "api", true, true)) return .backend;
    return null;
}

fn fallback(allocator: Allocator, units: []const u16) Allocator.Error!triage_mod.TaskTriage {
    const lowered = try lowerProjection(allocator, units);
    const size: triage_mod.Size = if (lowered.len <= 120) .s else if (lowered.len <= 600) .m else .l;
    return .{
        .source = .fallback,
        .difficulty = .medium,
        .taskType = firstType(lowered),
        .specialty = firstSpecialty(lowered),
        .size = size,
        .p = .{},
    };
}

fn findProbability(probabilities: []const client_mod.Prob, choice: []const u8) f64 {
    for (probabilities) |probability| if (std.mem.eql(u8, probability.key, choice)) return probability.p;
    return 0;
}

fn mapAnswer(answer: ?client_mod.Answer, comptime T: type, comptime allowed: []const []const u8) ?struct { value: T, p: f64 } {
    const a = answer orelse return null;
    if (a != .choice) return null;
    const p = findProbability(a.choice.probabilities, a.choice.choice);
    if (p < minimum_probability) return null;
    inline for (allowed) |label| {
        if (std.mem.eql(u8, a.choice.choice, label)) return .{ .value = std.meta.stringToEnum(T, label).?, .p = p };
    }
    return null;
}

fn confidentUnknown(answer: ?client_mod.Answer) bool {
    const a = answer orelse return false;
    if (a != .choice or !std.mem.eql(u8, a.choice.choice, "unknown")) return false;
    return findProbability(a.choice.probabilities, "unknown") >= minimum_probability;
}

pub fn triageTask(client: *Client, arena: Allocator, text: []const u8) error{OutOfMemory}!triage_mod.TaskTriage {
    const trimmed = parity.jsTrim(text);
    const all_units = try log_text.toUtf16(arena, trimmed);
    const units = all_units[0..@min(all_units.len, max_text_units)];
    const base = try fallback(arena, units);
    const state = State{ .text = .{ .units = units } };
    var result = try client.decide(state, &questions, 2000);
    defer result.deinit();
    if (result == .failed) return base;

    const answers = &result.ok;
    const difficulty = mapAnswer(answers.get("difficulty"), triage_mod.Difficulty, &.{ "easy", "medium", "hard" });
    const task_type = mapAnswer(answers.get("taskType"), triage_mod.TaskType, &.{ "feature", "bugfix", "refactor", "test", "docs", "review", "ops", "research" });
    const specialty = mapAnswer(answers.get("specialty"), triage_mod.Specialty, &.{ "frontend", "backend", "database", "devops", "security", "writing", "mobile" });
    const size = mapAnswer(answers.get("size"), triage_mod.Size, &.{ "xs", "s", "m", "l", "xl" });
    var p: triage_mod.Confidence = .{};
    if (difficulty) |hit| p.difficulty = hit.p;
    if (task_type) |hit| p.taskType = hit.p;
    if (specialty) |hit| p.specialty = hit.p;
    if (size) |hit| p.size = hit.p;
    return .{
        .source = .laya,
        .difficulty = if (difficulty) |hit| hit.value else base.difficulty,
        .taskType = if (task_type) |hit| hit.value else base.taskType,
        .specialty = if (specialty) |hit| hit.value else if (confidentUnknown(answers.get("specialty"))) null else base.specialty,
        .size = if (size) |hit| hit.value else base.size,
        .p = p,
    };
}

test "laya task fallback uses JavaScript keyword order, boundaries and UTF-16 lengths" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const units = try log_text.toUtf16(arena.allocator(), "README deploy sql test crash");
    const result = try fallback(arena.allocator(), units);
    try std.testing.expectEqual(triage_mod.TaskType.bugfix, result.taskType);
    try std.testing.expectEqual(triage_mod.Specialty.database, result.specialty.?);
    try std.testing.expectEqual(triage_mod.Size.s, result.size);

    const kelvin = try log_text.toUtf16(arena.allocator(), "Kfix");
    const lowered = try lowerProjection(arena.allocator(), kelvin);
    try std.testing.expect(!contains(lowered, "fix", true, false));
    const dotted = try arena.allocator().alloc(u16, 120);
    @memset(dotted, 0x0130);
    const dotted_lower = try lowerProjection(arena.allocator(), dotted);
    try std.testing.expectEqual(@as(usize, 240), dotted_lower.len);
    try std.testing.expectEqual(triage_mod.Size.m, (try fallback(arena.allocator(), dotted)).size);
}

test "laya task text slicing preserves a split surrogate in JSON" {
    var raw = std.ArrayList(u8).empty;
    defer raw.deinit(std.testing.allocator);
    try raw.appendNTimes(std.testing.allocator, 'a', 1499);
    try raw.appendSlice(std.testing.allocator, "🙂");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const units = try log_text.toUtf16(arena.allocator(), raw.items);
    const slice = units[0..@min(units.len, max_text_units)];
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try log_text.writeJsonString(&out.writer, slice);
    try std.testing.expectEqual(@as(usize, 1500), slice.len);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "\\ud83d\""));
}

test "laya task triage propagates allocation failure" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var client = Client.init(failing.allocator(), std.testing.io, "http://127.0.0.1:1");
    try std.testing.expectError(error.OutOfMemory, triageTask(&client, failing.allocator(), "crash"));
}

test "laya task provider maps only confident known answers and keeps question order" {
    const body =
        "{\"model\":\"laya:en\",\"state_truncated\":false,\"answers\":{" ++
        "\"difficulty\":{\"type\":\"choice\",\"choice\":\"easy\",\"probabilities\":{\"easy\":0.49,\"hard\":0.9}}," ++
        "\"taskType\":{\"type\":\"choice\",\"choice\":\"feature\",\"probabilities\":{\"feature\":0.8}}," ++
        "\"specialty\":{\"type\":\"choice\",\"choice\":\"unknown\",\"probabilities\":{\"unknown\":0.9}}," ++
        "\"size\":{\"type\":\"choice\",\"choice\":\"xl\",\"probabilities\":{\"xl\":0.5}}}}";
    const stub = try stub_mod.Stub.start(&.{.{ .body = body }});
    defer stub.stop();
    var url: [64]u8 = undefined;
    var client = Client.init(std.testing.allocator, std.testing.io, stub.url(&url));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try triageTask(&client, arena.allocator(), "  fix sql  ");
    try std.testing.expectEqual(triage_mod.Source.laya, result.source);
    try std.testing.expectEqual(triage_mod.Difficulty.medium, result.difficulty);
    try std.testing.expectEqual(triage_mod.TaskType.feature, result.taskType);
    try std.testing.expect(result.specialty == null);
    try std.testing.expectEqual(triage_mod.Size.xl, result.size);
    try std.testing.expectEqual(@as(?f64, 0.8), result.p.taskType);
    try std.testing.expectEqual(@as(?f64, 0.5), result.p.size);
    try std.testing.expect(result.p.difficulty == null and result.p.specialty == null);

    const sent = stub.sent();
    const body_at = std.mem.indexOf(u8, sent, "\r\n\r\n").? + 4;
    const expected =
        "{\"model\":\"laya\",\"state\":{\"text\":\"fix sql\"},\"questions\":{" ++
        "\"difficulty\":{\"type\":\"choice\",\"instructions\":\"How hard is the work described in `text`?\",\"criteria\":{" ++
        "\"easy\":\"a small, well understood change\",\"medium\":\"needs some design or reading of existing code\",\"hard\":\"unclear, risky or touches many parts\"}}," ++
        "\"taskType\":{\"type\":\"choice\",\"instructions\":\"What kind of work is `text`?\",\"criteria\":{" ++
        "\"feature\":\"new behaviour\",\"bugfix\":\"something is broken\",\"refactor\":\"restructure without changing behaviour\",\"test\":\"write or fix tests\",\"docs\":\"documentation\",\"review\":\"review someone else's work\",\"ops\":\"deploy, CI, infrastructure\",\"research\":\"investigate and report\"}}," ++
        "\"specialty\":{\"type\":\"choice\",\"instructions\":\"Which skill does `text` mainly need?\",\"criteria\":{" ++
        "\"frontend\":\"UI, CSS, browser code\",\"backend\":\"server code, APIs, business logic\",\"database\":\"schema, queries, migrations\",\"devops\":\"CI, deploy, containers, servers\",\"security\":\"auth, secrets, vulnerabilities\",\"writing\":\"docs, copy, release notes\",\"mobile\":\"iOS or Android apps\",\"unknown\":\"unclear or mixed\"}}," ++
        "\"size\":{\"type\":\"choice\",\"instructions\":\"How much work is `text` for one person?\",\"criteria\":{" ++
        "\"xs\":\"minutes, a one-line change\",\"s\":\"about an hour\",\"m\":\"about half a day\",\"l\":\"a few days\",\"xl\":\"a week or more\"}}}}";
    try std.testing.expectEqualStrings(expected, sent[body_at .. body_at + expected.len]);
}

test "laya task provider failure uses trimmed keyword fallback and preserves split surrogate JSON" {
    const stub = try stub_mod.Stub.start(&.{.{ .status = 503, .body = "{}" }});
    defer stub.stop();
    var url: [64]u8 = undefined;
    var client = Client.init(std.testing.allocator, std.testing.io, stub.url(&url));
    var input = std.ArrayList(u8).empty;
    defer input.deinit(std.testing.allocator);
    try input.appendSlice(std.testing.allocator, "fix SQL ");
    try input.appendNTimes(std.testing.allocator, 'a', 1491);
    try input.appendSlice(std.testing.allocator, "🙂");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try triageTask(&client, arena.allocator(), input.items);
    try std.testing.expectEqual(triage_mod.Source.fallback, result.source);
    try std.testing.expectEqual(triage_mod.TaskType.bugfix, result.taskType);
    try std.testing.expectEqual(triage_mod.Specialty.database, result.specialty.?);
    try std.testing.expectEqual(triage_mod.Size.l, result.size);
    const sent = stub.sent();
    var expected = std.ArrayList(u8).empty;
    defer expected.deinit(std.testing.allocator);
    try expected.appendSlice(std.testing.allocator, "{\"model\":\"laya\",\"state\":{\"text\":\"fix SQL ");
    try expected.appendNTimes(std.testing.allocator, 'a', 1491);
    try expected.appendSlice(std.testing.allocator, "\\ud83d\"},\"questions\":{\"difficulty\":");
    try std.testing.expect(std.mem.indexOf(u8, sent, expected.items) != null);

    const boundary_stub = try stub_mod.Stub.start(&.{.{ .status = 503, .body = "{}" }});
    defer boundary_stub.stop();
    var boundary_url: [64]u8 = undefined;
    var boundary_client = Client.init(std.testing.allocator, std.testing.io, boundary_stub.url(&boundary_url));
    const boundary = try triageTask(&boundary_client, arena.allocator(), " \u{2000}Kfix\u{00a0} ");
    try std.testing.expectEqual(triage_mod.TaskType.feature, boundary.taskType);
    try std.testing.expectEqual(triage_mod.Size.s, boundary.size);
}

test "laya task overflowing probability uses the shared client failure and text fallback" {
    const stub = try stub_mod.Stub.start(&.{.{ .body =
        \\{"model":"laya:test","answers":{"size":{"type":"choice","choice":"xl","probabilities":{"xl":1e309}}}}
    }});
    defer stub.stop();
    var url: [64]u8 = undefined;
    var client = Client.init(std.testing.allocator, std.testing.io, stub.url(&url));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try triageTask(&client, arena.allocator(), "Fix SQL crash");
    try std.testing.expectEqual(triage_mod.Source.fallback, result.source);
    try std.testing.expectEqual(triage_mod.TaskType.bugfix, result.taskType);
    try std.testing.expectEqual(triage_mod.Specialty.database, result.specialty.?);
    try std.testing.expectEqual(@as(u32, 1), client.breaker.failures);
}
