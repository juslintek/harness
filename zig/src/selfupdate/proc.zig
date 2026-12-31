const std = @import("std");
const raw_process = @import("../runtimes/raw_process.zig");
const launch = @import("../runtimes/launch.zig");

const Allocator = std.mem.Allocator;
pub const Options = struct {
    argv: []const []const u8,
    cwd: []const u8,
    timeout_ms: i64 = 600_000,
    stdout_limit: usize = 1024 * 1024,
    stderr_limit: usize = 1024 * 1024,
    abort: ?*std.Io.Event = null,
};
pub const Result = struct { code: i32, stdout: []const u8, stderr: []const u8 };

pub const Runner = struct {
    gpa: Allocator,
    io: std.Io,
    parent_env: *const std.process.Environ.Map,
    pending: ?raw_process.Failure = null,

    pub fn init(gpa: Allocator, io: std.Io, parent_env: *const std.process.Environ.Map) Runner {
        return .{ .gpa = gpa, .io = io, .parent_env = parent_env };
    }

    pub fn hasPending(self: *const Runner) bool {
        return self.pending != null;
    }

    pub fn cleanup(self: *Runner) !void {
        const failure = if (self.pending) |*owned| owned else return;
        if (failure.survivor != null) _ = failure.retryCleanup();
        if (failure.survivor != null or failure.cleanup_error != null) return error.CleanupUnconfirmed;
        self.pending = null;
    }

    pub fn run(self: *Runner, arena: Allocator, options: Options) !Result {
        if (self.hasPending()) return error.CleanupUnconfirmed;
        if (options.argv.len == 0 or options.argv[0].len == 0) return error.InvalidCommand;
        if (options.timeout_ms <= 0) return error.InvalidTimeout;
        var env = try environment(self.gpa, self.parent_env);
        defer env.deinit();
        const cwd = try std.Io.Dir.cwd().realPathFileAlloc(self.io, options.cwd, arena);
        defer arena.free(cwd);
        const executable = try self.resolveExecutable(arena, options.argv[0], cwd, env.get("PATH") orelse "/usr/bin:/bin");
        defer arena.free(executable);
        const argv = try arena.dupe([]const u8, options.argv);
        defer arena.free(argv);
        argv[0] = executable;
        const outcome = raw_process.run(self.gpa, self.io, .{
            .argv = argv,
            .cwd = cwd,
            .env = &env,
            .stdout_limit = options.stdout_limit,
            .stderr_limit = options.stderr_limit,
            .timeout = .{ .raw = .fromMilliseconds(options.timeout_ms), .clock = .awake },
            .abort = options.abort,
        });
        const captured = switch (outcome) {
            .completed => |result| result,
            .failed => |failure| {
                if (failure.survivor != null or failure.cleanup_error != null) {
                    self.pending = failure;
                    return error.CleanupUnconfirmed;
                }
                return failure.cause;
            },
        };
        defer self.gpa.free(captured.stdout);
        defer self.gpa.free(captured.stderr);
        const stdout = try arena.dupe(u8, captured.stdout);
        errdefer arena.free(stdout);
        const stderr = try arena.dupe(u8, captured.stderr);
        return .{
            .code = switch (captured.term) {
                .exited => |code| code,
                .signal, .stopped => |signal| 128 + @as(i32, @intCast(@backingInt(signal))),
                .unknown => 255,
            },
            .stdout = stdout,
            .stderr = stderr,
        };
    }

    fn resolveExecutable(self: *Runner, arena: Allocator, name: []const u8, cwd: []const u8, path: []const u8) ![]u8 {
        if (std.mem.findScalar(u8, name, 0) != null) return error.InvalidCommand;
        if (std.mem.findScalar(u8, name, '/') != null) return std.fs.path.resolve(arena, &.{ cwd, name });
        var entries = std.mem.splitScalar(u8, path, std.fs.path.delimiter);
        while (entries.next()) |entry| {
            const candidate = try std.fs.path.resolve(arena, &.{ cwd, entry, name });
            var keep = false;
            defer if (!keep) arena.free(candidate);
            const stat = std.Io.Dir.cwd().statFile(self.io, candidate, .{}) catch |err| switch (err) {
                error.FileNotFound, error.NotDir, error.AccessDenied, error.SymLinkLoop => continue,
                else => return err,
            };
            if (stat.kind != .file) continue;
            std.Io.Dir.cwd().access(self.io, candidate, .{ .execute = true }) catch |err| switch (err) {
                error.FileNotFound, error.AccessDenied, error.PermissionDenied, error.SymLinkLoop => continue,
                else => return err,
            };
            keep = true;
            return candidate;
        }
        return error.FileNotFound;
    }
};

pub fn environment(gpa: Allocator, parent: *const std.process.Environ.Map) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(gpa);
    errdefer env.deinit();
    var entries = parent.iterator();
    while (entries.next()) |entry| {
        if (launch.keepsVariable(entry.key_ptr.*)) try env.put(entry.key_ptr.*, entry.value_ptr.*);
    }
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_NO_LAZY_FETCH", "1");
    try env.put("GIT_NO_REPLACE_OBJECTS", "1");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("GIT_PAGER", "cat");
    try env.put("PAGER", "cat");
    return env;
}

test "selfupdate process: sanitized PATH resolves commands and output remains exact" {
    const testing = std.testing;
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    try parent.put("PATH", "/usr/bin:/bin");
    try parent.put("HOME", "/fixture-home");
    try parent.put("HARNESS_HOME", "/live-home");
    try parent.put("GIT_DIR", "/foreign-repository");
    try parent.put("PROVIDER_API_KEY", "fixture-secret");
    var runner = Runner.init(testing.allocator, testing.io, &parent);
    const result = try runner.run(testing.allocator, .{
        .argv = &.{ "sh", "-c", "test -z \"$HARNESS_HOME$GIT_DIR$PROVIDER_API_KEY\"; test \"$HOME\" = /fixture-home; printf 'a\\000b'; printf 'diagnostic\\n' >&2; exit 7" },
        .cwd = "/",
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqual(@as(i32, 7), result.code);
    try testing.expectEqualStrings("a\x00b", result.stdout);
    try testing.expectEqualStrings("diagnostic\n", result.stderr);
    try testing.expect(!runner.hasPending());
}

test "selfupdate process: timeout cleanup permits reuse and unresolved cleanup blocks it" {
    const testing = std.testing;
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    try parent.put("PATH", "/usr/bin:/bin");
    var runner = Runner.init(testing.allocator, testing.io, &parent);
    try testing.expectError(error.Timeout, runner.run(testing.allocator, .{
        .argv = &.{ "sh", "-c", "sleep 5" },
        .cwd = "/",
        .timeout_ms = 10,
    }));
    try testing.expect(!runner.hasPending());
    const result = try runner.run(testing.allocator, .{ .argv = &.{"true"}, .cwd = "/" });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqual(@as(i32, 0), result.code);
    runner.pending = .{ .cause = error.Timeout, .cleanup_error = error.GroupStateFailed };
    try testing.expectError(error.CleanupUnconfirmed, runner.run(testing.allocator, .{ .argv = &.{"true"}, .cwd = "/" }));
    try testing.expectError(error.CleanupUnconfirmed, runner.cleanup());
    try testing.expect(runner.hasPending());
}
