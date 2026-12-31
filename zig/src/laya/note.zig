const std = @import("std");
const laya = @import("client.zig");

pub const Scope = enum { project, agent, org };
pub const NoteType = enum { lesson, fact, decision, howto, reference };

pub const Classification = struct {
    scope: Scope = .project,
    confidence: f64 = 0.5,
};

const type_criteria = [_]laya.Criterion{
    .{ .key = "lesson", .text = "something learned from a mistake or a finished piece of work" },
    .{ .key = "fact", .text = "a statement about how things are" },
    .{ .key = "decision", .text = "a choice that was made and why" },
    .{ .key = "howto", .text = "steps or a rule for doing something" },
    .{ .key = "reference", .text = "a pointer to docs, a link or where something lives" },
};
const scope_criteria = [_]laya.Criterion{
    .{ .key = "project", .text = "only useful for one project" },
    .{ .key = "agent", .text = "personal to the agent that wrote it" },
    .{ .key = "org", .text = "useful across the whole organization" },
};
const questions = [_]laya.NamedQuestion{
    .{ .name = "type", .question = .{ .choice = .{ .instructions = "What kind of note is `text`?", .criteria = &type_criteria } } },
    .{ .name = "scope", .question = .{ .choice = .{ .instructions = "Who should see the note `text`?", .criteria = &scope_criteria } } },
};

fn confident(comptime T: type, answer: ?laya.Answer) ?struct { value: T, p: f64 } {
    const found = answer orelse return null;
    if (found != .choice) return null;
    const value = std.meta.stringToEnum(T, found.choice.choice) orelse return null;
    for (found.choice.probabilities) |probability| {
        if (std.mem.eql(u8, probability.key, found.choice.choice) and probability.p >= 0.5) {
            return .{ .value = value, .p = probability.p };
        }
    }
    return null;
}

pub fn classifyLesson(client: *laya.Client, body: []const u8) !Classification {
    var result = try client.decide(.{ .text = body }, &questions, 1500);
    defer result.deinit();
    if (result != .ok) return .{};
    const scope = confident(Scope, result.ok.get("scope"));
    const note_type = confident(NoteType, result.ok.get("type"));
    return .{
        .scope = if (scope) |found| found.value else .project,
        .confidence = if (note_type) |found| found.p else 0.5,
    };
}

fn wordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn containsWord(body: []const u8, word: []const u8) bool {
    var offset: usize = 0;
    while (std.ascii.findIgnoreCasePos(body, offset, word)) |first| {
        const end = first + word.len;
        if ((first == 0 or !wordChar(body[first - 1])) and (end == body.len or !wordChar(body[end])))
            return true;
        offset = end;
    }
    return false;
}

fn fallbackType(body: []const u8) NoteType {
    for ([_][]const u8{ "decided", "chose" }) |word| if (containsWord(body, word)) return .decision;
    for ([_][]const u8{ "always", "never", "run", "use", "how to", "steps" }) |word| if (containsWord(body, word)) return .howto;
    for ([_][]const u8{ "see", "link", "docs", "url" }) |word| if (containsWord(body, word)) return .reference;
    return .fact;
}

pub const Placement = struct {
    note_type: NoteType,
    scope: Scope,
};

pub fn classifyType(client: ?*laya.Client, body: []const u8) !NoteType {
    return (try classifyPlacement(client, body, true)).note_type;
}

pub fn classifyPlacement(client: ?*laya.Client, body: []const u8, project_allowed: bool) !Placement {
    const trimmed = @import("../parity.zig").jsTrim(body);
    const view = try std.unicode.Utf8View.init(trimmed);
    var chars = view.iterator();
    var length: usize = 0;
    var byte_length: usize = 0;
    while (chars.nextCodepointSlice()) |cp| {
        length += if (cp.len == 4) @as(usize, 2) else 1;
        if (length > 1500) break;
        byte_length += cp.len;
    }
    const limited = trimmed[0..byte_length];
    const fallback: Placement = .{
        .note_type = fallbackType(limited),
        .scope = if (project_allowed) .project else .agent,
    };
    const available = client orelse return fallback;
    var result = try available.decide(.{ .text = limited }, &questions, 1500);
    defer result.deinit();
    if (result != .ok) return fallback;
    const typed = confident(NoteType, result.ok.get("type"));
    const scoped = confident(Scope, result.ok.get("scope"));
    return .{
        .note_type = if (typed) |found| found.value else fallback.note_type,
        .scope = if (scoped) |found| switch (found.value) {
            .agent, .org => found.value,
            .project => fallback.scope,
        } else fallback.scope,
    };
}

test "note create classification fallback uses first rule and ASCII word boundaries" {
    try std.testing.expectEqual(NoteType.decision, try classifyType(null, "Always record what the group DECIDED."));
    try std.testing.expectEqual(NoteType.howto, try classifyType(null, "See how to resolve the issue."));
    try std.testing.expectEqual(NoteType.reference, try classifyType(null, "Useful docs."));
    try std.testing.expectEqual(NoteType.fact, try classifyType(null, "The runner stores useful resources."));
}

test "lesson_propose Laya adapter maps scope and uses note type confidence" {
    const Stub = @import("../guard/laya_stub.zig").Stub;
    const body =
        \\{"model":"laya:en","state_truncated":false,"answers":{
        \\  "type":{"type":"choice","choice":"howto","probabilities":{"howto":0.83}},
        \\  "scope":{"type":"choice","choice":"org","probabilities":{"org":0.72}}}}
    ;
    const stub = try Stub.start(&.{.{ .body = body }});
    defer stub.stop();
    var url: [64]u8 = undefined;
    var client = laya.Client.init(std.testing.allocator, std.testing.io, stub.url(&url));
    const clean = "Keep the review fixture local to the test process.";
    const classified = try classifyLesson(&client, clean);
    try std.testing.expectEqual(Classification{ .scope = .org, .confidence = 0.83 }, classified);
    try std.testing.expect(std.mem.indexOf(u8, stub.sent(), "\"state\":{\"text\":\"" ++ clean ++ "\"}") != null);
}

test "lesson_propose Laya adapter falls back on provider failure or low confidence" {
    const Stub = @import("../guard/laya_stub.zig").Stub;
    const body =
        \\{"model":"laya:en","state_truncated":false,"answers":{
        \\  "type":{"type":"choice","choice":"lesson","probabilities":{"lesson":0.49}},
        \\  "scope":{"type":"choice","choice":"global","probabilities":{"global":0.99}}}}
    ;
    const stub = try Stub.start(&.{ .{ .body = body }, .{ .status = 503, .body = "{}" } });
    defer stub.stop();
    var url: [64]u8 = undefined;
    var client = laya.Client.init(std.testing.allocator, std.testing.io, stub.url(&url));
    const clean = "Keep the review fixture local to the test process.";
    try std.testing.expectEqual(Classification{}, try classifyLesson(&client, clean));
    try std.testing.expectEqual(Classification{}, try classifyLesson(&client, clean));
}
