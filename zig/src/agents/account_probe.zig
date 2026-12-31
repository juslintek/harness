const std = @import("std");
const discover = @import("discover.zig");
const parity = @import("../parity.zig");
const raw_process = @import("../runtimes/raw_process.zig");
const LogoutCleanup = @import("runner.zig").LogoutCleanup;
const specs = @import("specs.zig");

const output_limit = 64 * 1024;
const hint_limit = 48;

pub const Result = struct {
    state: enum { active, logged_out, probe_failed },
    hint: ?[]const u8 = null,
};

pub fn homeKey(runtime: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, runtime, "codex")) return "CODEX_HOME";
    if (std.mem.eql(u8, runtime, "claude")) return "CLAUDE_CONFIG_DIR";
    return null;
}

pub fn run(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    base_env: *const std.process.Environ.Map,
    spec: *const specs.Spec,
    home: ?specs.EnvPair,
    cleanup: *LogoutCleanup,
) !Result {
    std.debug.assert(cleanup.failure == null);
    const failed: Result = .{ .state = .probe_failed };
    const login = spec.login_probe orelse return failed;
    if (login.args.len == 0) return failed;

    var env = try base_env.clone(gpa);
    defer env.deinit();
    for (login.env) |pair| try env.put(pair.name, pair.value);
    if (home) |pair| try env.put(pair.name, pair.value);
    const result = raw_process.run(gpa, io, .{
        .argv = login.args,
        .cwd = ".",
        .env = &env,
        .stdout_limit = output_limit,
        .stderr_limit = output_limit,
        .timeout = .{ .raw = .fromMilliseconds(discover.probe_timeout_ms), .clock = .awake },
    });
    const out = switch (result) {
        .completed => |out| out,
        .failed => |failure| {
            if (failure.cleanup_error != null or failure.survivor != null) {
                cleanup.failure = failure;
                return error.ProbeExitUnconfirmed;
            }
            return failed;
        },
    };
    defer gpa.free(out.stdout);
    defer gpa.free(out.stderr);
    if (out.term != .exited or out.term.exited == 127) return failed;

    const logged_in = out.term.exited == 0 and switch (login.logged_in_when) {
        .exit0 => true,
        .stdout_includes => |needle| std.mem.find(u8, out.stdout, needle) != null or
            std.mem.find(u8, out.stderr, needle) != null,
    };
    if (!logged_in) return .{ .state = .logged_out };
    return .{ .state = .active, .hint = try identityHint(arena, spec.id, out.stdout) };
}

fn clean(value: []const u8) ?[]const u8 {
    const text = parity.jsTrim(value);
    if (text.len == 0 or text.len > hint_limit or !std.ascii.isAlphanumeric(text[0])) return null;

    var word: usize = 0;
    for (text) |byte| {
        if (std.ascii.isAlphanumeric(byte)) {
            word += 1;
            if (word > 15) return null;
        } else {
            if (std.mem.findScalar(u8, " ._()&'-", byte) == null) return null;
            word = 0;
        }
    }

    var segments = std.mem.splitScalar(u8, text, '.');
    var long_segments: usize = 0;
    while (segments.next()) |segment| {
        if (segment.len >= 8) long_segments += 1;
        if (long_segments == 2) return null;
    }
    return text;
}

fn identityHint(arena: std.mem.Allocator, runtime: []const u8, stdout: []const u8) !?[]const u8 {
    if (std.mem.eql(u8, runtime, "codex")) {
        var lines = std.mem.tokenizeAny(u8, stdout, "\r\n");
        while (lines.next()) |line| {
            const value = std.mem.cutPrefix(u8, line, "Plan:") orelse continue;
            const plan = clean(value) orelse break;
            return try std.fmt.allocPrint(arena, "ChatGPT {s}", .{plan});
        }
        return "ChatGPT";
    }
    if (!std.mem.eql(u8, runtime, "claude")) return null;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, stdout, .{ .duplicate_field_behavior = .use_last }) catch return null;
    if (parsed != .object) return null;
    var parts: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "subscriptionType", "orgName" }) |key| {
        const field = parsed.object.get(key) orelse continue;
        if (field != .string) continue;
        if (clean(field.string)) |part| try parts.append(arena, part);
    }
    if (parts.items.len == 0) return null;
    const hint = try std.mem.join(arena, ", ", parts.items);
    return hint[0..@min(hint.len, hint_limit)];
}
