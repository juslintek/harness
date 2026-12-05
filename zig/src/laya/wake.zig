const std = @import("std");
const client_mod = @import("client.zig");
const log_text = @import("../logs/text.zig");
const parity = @import("../parity.zig");
const stub_mod = @import("../guard/laya_stub.zig");

const Allocator = std.mem.Allocator;
const Client = client_mod.Client;

pub const Specialty = @import("../router/triage.zig").Specialty;
pub const Source = enum { laya, fallback, skipped };
pub const WakeTriage = struct {
    source: Source,
    chitchat: ?f64,
    specialty: ?Specialty,
    p: ?f64,
};

const State = struct { text: log_text.JsonText };
const specialty_criteria = [_]client_mod.Criterion{
    .{ .key = "frontend", .text = "UI, CSS, browser code" },
    .{ .key = "backend", .text = "server code, APIs, business logic" },
    .{ .key = "database", .text = "schema, queries, migrations" },
    .{ .key = "devops", .text = "CI, deploy, containers, servers" },
    .{ .key = "security", .text = "auth, secrets, vulnerabilities" },
    .{ .key = "writing", .text = "docs, copy, release notes" },
    .{ .key = "mobile", .text = "iOS or Android apps" },
    .{ .key = "unknown", .text = "small talk, unclear or mixed" },
};
const questions = [_]client_mod.NamedQuestion{
    .{ .name = "specialty", .question = .{ .choice = .{ .instructions = "Which skill does `text` mainly need?", .criteria = &specialty_criteria } } },
    .{ .name = "chitchat", .question = .{ .noul = .{ .instructions = "`text` is thanks, a greeting or small talk that needs no action." } } },
};

const fallback: WakeTriage = .{ .source = .fallback, .chitchat = null, .specialty = null, .p = null };
const skipped: WakeTriage = .{ .source = .skipped, .chitchat = null, .specialty = null, .p = null };

pub fn triageWake(client: *Client, allocator: Allocator, text: []const u8) error{OutOfMemory}!WakeTriage {
    const trimmed = parity.jsTrim(text);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const all_units = try log_text.toUtf16(arena.allocator(), trimmed);
    const units = all_units[0..@min(all_units.len, 1500)];
    if (all_units.len < 15) return skipped;

    var result = try client.decide(State{ .text = .{ .units = units } }, &questions, 1500);
    defer result.deinit();
    if (result == .failed) return fallback;

    const specialty_answer = result.ok.get("specialty") orelse return fallback;
    const chitchat_answer = result.ok.get("chitchat") orelse return fallback;
    if (specialty_answer != .choice or chitchat_answer != .noul) return fallback;

    const choice = specialty_answer.choice.choice;
    const confidence = probability(specialty_answer.choice.probabilities, choice);
    const social = chitchat_answer.noul >= 0.8;
    const specialty = std.meta.stringToEnum(Specialty, choice);
    return .{
        .source = .laya,
        .chitchat = chitchat_answer.noul,
        .specialty = if (!social and confidence != null and confidence.? >= 0.6) specialty else null,
        .p = confidence,
    };
}

fn probability(probabilities: []const client_mod.Prob, choice: []const u8) ?f64 {
    for (probabilities) |entry| if (std.mem.eql(u8, entry.key, choice)) return entry.p;
    return null;
}

const good_answers = "{\"model\":\"laya:en\",\"answers\":{" ++
    "\"specialty\":{\"type\":\"choice\",\"choice\":\"database\",\"probabilities\":{\"database\":0.97}}," ++
    "\"chitchat\":{\"type\":\"noul\",\"noul\":0.05}}}";

fn runAgainst(replies: []const stub_mod.Reply, text: []const u8) !struct { result: WakeTriage, stub: *stub_mod.Stub } {
    const stub = try stub_mod.Stub.start(replies);
    errdefer stub.stop();
    var url: [64]u8 = undefined;
    var client = Client.init(std.testing.allocator, std.testing.io, stub.url(&url));
    const result = try triageWake(&client, std.testing.allocator, text);
    return .{ .result = result, .stub = stub };
}

test "laya wake: confident specialty and exact ordered request" {
    var run = try runAgainst(&.{.{ .body = good_answers }}, "Please add an index on the events table");
    defer run.stub.stop();
    try std.testing.expectEqual(WakeTriage{ .source = .laya, .chitchat = 0.05, .specialty = .database, .p = 0.97 }, run.result);
    const router_specialty: ?@import("../router/triage.zig").Specialty = run.result.specialty;
    try std.testing.expectEqual(@as(?Specialty, .database), router_specialty);
    const request = run.stub.sent();
    try std.testing.expect(std.mem.indexOf(u8, request, "\"specialty\"").? < std.mem.indexOf(u8, request, "\"chitchat\"").?);
    try std.testing.expect(std.mem.indexOf(u8, request, "Which skill does `text` mainly need?") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "`text` is thanks, a greeting or small talk that needs no action.") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "small talk, unclear or mixed") != null);
}

test "laya wake: confidence and chitchat thresholds preserve the provider confidence" {
    const split_body = "{\"model\":\"laya\",\"answers\":{" ++
        "\"specialty\":{\"type\":\"choice\",\"choice\":\"backend\",\"probabilities\":{\"backend\":0.59}}," ++
        "\"chitchat\":{\"type\":\"noul\",\"noul\":0.05}}}";
    var split = try runAgainst(&.{.{ .body = split_body }}, "Please update the API response shape");
    defer split.stub.stop();
    try std.testing.expectEqual(@as(?Specialty, null), split.result.specialty);
    try std.testing.expectEqual(@as(?f64, 0.59), split.result.p);

    const chat_body = "{\"model\":\"laya\",\"answers\":{" ++
        "\"specialty\":{\"type\":\"choice\",\"choice\":\"frontend\",\"probabilities\":{\"frontend\":0.9}}," ++
        "\"chitchat\":{\"type\":\"noul\",\"noul\":0.8}}}";
    var social = try runAgainst(&.{.{ .body = chat_body }}, "Please update the API response shape");
    defer social.stub.stop();
    try std.testing.expectEqual(@as(?Specialty, null), social.result.specialty);
    try std.testing.expectEqual(@as(?f64, 0.9), social.result.p);
}

test "laya wake: unknown and missing chosen confidence stay valid null labels" {
    const unknown_body = "{\"model\":\"laya\",\"answers\":{" ++
        "\"specialty\":{\"type\":\"choice\",\"choice\":\"unknown\",\"probabilities\":{\"unknown\":0.61}}," ++
        "\"chitchat\":{\"type\":\"noul\",\"noul\":0.05}}}";
    var unknown = try runAgainst(&.{.{ .body = unknown_body }}, "Please investigate this strange issue");
    defer unknown.stub.stop();
    try std.testing.expectEqual(Source.laya, unknown.result.source);
    try std.testing.expectEqual(@as(?Specialty, null), unknown.result.specialty);
    try std.testing.expectEqual(@as(?f64, 0.61), unknown.result.p);

    const missing_p_body = "{\"model\":\"laya\",\"answers\":{" ++
        "\"specialty\":{\"type\":\"choice\",\"choice\":\"security\",\"probabilities\":{}}," ++
        "\"chitchat\":{\"type\":\"noul\",\"noul\":0.05}}}";
    var missing = try runAgainst(&.{.{ .body = missing_p_body }}, "Please review the authentication implementation");
    defer missing.stub.stop();
    try std.testing.expectEqual(Source.laya, missing.result.source);
    try std.testing.expectEqual(@as(?Specialty, null), missing.result.specialty);
    try std.testing.expectEqual(@as(?f64, null), missing.result.p);
}

test "laya wake: absent and wrong answer types fall back with nulls" {
    const bodies = [_][]const u8{
        "{\"model\":\"laya\",\"answers\":{}}",
        "{\"model\":\"laya\",\"answers\":{" ++
            "\"specialty\":{\"type\":\"noul\",\"noul\":0.1}," ++
            "\"chitchat\":{\"type\":\"choice\",\"choice\":\"unknown\",\"probabilities\":{}}}}",
    };
    for (bodies) |body| {
        var run = try runAgainst(&.{.{ .body = body }}, "Please update the database migration strategy");
        defer run.stub.stop();
        try std.testing.expectEqual(fallback, run.result);
    }
}

test "laya wake: trim minimum is UTF-16 and short text sends no request" {
    var short = try runAgainst(&.{.{ .body = good_answers }}, " \u{feff}🙂🙂🙂🙂🙂🙂🙂\u{feff} ");
    defer short.stub.stop();
    try std.testing.expectEqual(skipped, short.result);
    try std.testing.expectEqual(@as(u32, 0), short.stub.hits.load(.acquire));

    var boundary = try runAgainst(&.{.{ .body = good_answers }}, " \u{feff}🙂🙂🙂🙂🙂🙂🙂a\u{feff} ");
    defer boundary.stub.stop();
    try std.testing.expectEqual(Source.laya, boundary.result.source);
    try std.testing.expectEqual(@as(u32, 1), boundary.stub.hits.load(.acquire));
    try std.testing.expect(std.mem.indexOf(u8, boundary.stub.sent(), "🙂🙂🙂🙂🙂🙂🙂a") != null);
    try std.testing.expect(std.mem.indexOf(u8, boundary.stub.sent(), "\xef\xbb\xbf") == null);
}

test "laya wake: 1500 UTF-16 units preserve split surrogate on the JSON wire" {
    var text = std.ArrayList(u8).empty;
    defer text.deinit(std.testing.allocator);
    try text.appendNTimes(std.testing.allocator, 'a', 1499);
    try text.appendSlice(std.testing.allocator, "🙂");
    var run = try runAgainst(&.{.{ .body = good_answers }}, text.items);
    defer run.stub.stop();
    try std.testing.expect(std.mem.indexOf(u8, run.stub.sent(), "\\ud83d") != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stub.sent(), "\\ude42") == null);
}

test "laya wake: timeout is 1500ms and the client circuit opens after three failures" {
    const stub = try stub_mod.Stub.start(&.{.{ .body = good_answers, .delay_ms = 1600 }});
    defer stub.stop();
    var url: [64]u8 = undefined;
    var client = Client.init(std.testing.allocator, std.testing.io, stub.url(&url));
    const started = std.Io.Clock.real.now(std.testing.io).toMilliseconds();
    try std.testing.expectEqual(fallback, try triageWake(&client, std.testing.allocator, "Please change the API response shape"));
    const elapsed = std.Io.Clock.real.now(std.testing.io).toMilliseconds() - started;
    try std.testing.expect(elapsed >= 1400 and elapsed < 2400);

    const any: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const listener = try any.listen(std.testing.io, .{});
    const closed_port = listener.socket.address.getPort();
    var closed_listener = listener;
    closed_listener.deinit(std.testing.io);
    var closed_url: [64]u8 = undefined;
    const down_url = try std.fmt.bufPrint(&closed_url, "http://127.0.0.1:{d}", .{closed_port});
    var down_client = Client.init(std.testing.allocator, std.testing.io, down_url);
    for (0..3) |_| try std.testing.expectEqual(fallback, try triageWake(&down_client, std.testing.allocator, "Please change the API response shape"));
    var opened = try down_client.decide(.{ .text = "probe" }, &questions, 1500);
    defer opened.deinit();
    try std.testing.expectEqual(client_mod.Result{ .failed = .circuit_open }, opened);
}

test "laya wake: allocation failure remains an error" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var client = Client.init(failing.allocator(), std.testing.io, "http://127.0.0.1:1");
    try std.testing.expectError(error.OutOfMemory, triageWake(&client, failing.allocator(), "Please investigate the database issue"));
}
