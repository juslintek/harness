const std = @import("std");
const sqlite = @import("../db/sqlite.zig");
const raw_process = @import("../runtimes/raw_process.zig");
const proc = @import("proc.zig");
const directory_owner = @import("owned_directory.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub fn copy(gpa: Allocator, io: std.Io, source: []const u8, destination: []const u8) !void {
    try absolutePath(source);
    try absolutePath(destination);
    const db = try sqlite.Db.openReadOnly(gpa, source);
    defer db.close();
    const output = try Dir.cwd().createFile(io, destination, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer output.close(io);
    const statement = try db.prepare("VACUUM INTO ?1");
    defer statement.finalize();
    try statement.bindText(1, destination);
    if (try statement.step()) return error.UnexpectedSnapshotRow;
    try output.sync(io);
}

fn absolutePath(path: []const u8) !void {
    if (!std.fs.path.isAbsolute(path) or std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
}

pub const Options = struct {
    candidate: []const u8,
    source_db: []const u8,
    scratch_parent: []const u8,
    timeout_ms: i64 = 30_000,
    abort: ?*std.Io.Event = null,
};

pub const Diagnostic = struct {
    code: ?i32 = null,
    cause: ?anyerror = null,
    stdout: [2048]u8 = undefined,
    stdout_len: usize = 0,
    stderr: [4096]u8 = undefined,
    stderr_len: usize = 0,
    stdout_truncated: bool = false,
    stderr_truncated: bool = false,

    pub fn stdoutText(diagnostic: *const Diagnostic) []const u8 {
        return diagnostic.stdout[0..diagnostic.stdout_len];
    }

    pub fn stderrText(diagnostic: *const Diagnostic) []const u8 {
        return diagnostic.stderr[0..diagnostic.stderr_len];
    }

    fn record(diagnostic: *Diagnostic, code: ?i32, cause: anyerror, stdout: []const u8, stderr: []const u8) void {
        diagnostic.* = .{ .code = code, .cause = cause };
        diagnostic.stdout_len = @min(stdout.len, diagnostic.stdout.len);
        diagnostic.stderr_len = @min(stderr.len, diagnostic.stderr.len);
        @memcpy(diagnostic.stdout[0..diagnostic.stdout_len], stdout[0..diagnostic.stdout_len]);
        @memcpy(diagnostic.stderr[0..diagnostic.stderr_len], stderr[0..diagnostic.stderr_len]);
        diagnostic.stdout_truncated = stdout.len > diagnostic.stdout_len;
        diagnostic.stderr_truncated = stderr.len > diagnostic.stderr_len;
    }
};

pub const Verifier = struct {
    gpa: Allocator,
    io: std.Io,
    parent_env: *const std.process.Environ.Map,
    scratch_home: ?[]u8 = null,
    pending: ?raw_process.Failure = null,
    owner: ?directory_owner.OwnedDirectory = null,
    failure: Diagnostic = .{},

    pub fn init(gpa: Allocator, io: std.Io, parent_env: *const std.process.Environ.Map) Verifier {
        return .{ .gpa = gpa, .io = io, .parent_env = parent_env };
    }

    pub fn hasPending(self: *const Verifier) bool {
        return self.pending != null or self.scratch_home != null;
    }

    pub fn cleanup(self: *Verifier) !void {
        const previous = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(previous);
        if (self.pending) |*failure| {
            if (failure.survivor != null) _ = failure.retryCleanup();
            if (failure.survivor != null or failure.cleanup_error != null) return error.CleanupUnconfirmed;
            self.pending = null;
        }
        if (self.scratch_home) |home| {
            const owner = if (self.owner) |*owned| owned else return error.CleanupUnconfirmed;
            try directory_owner.removeOwned(self.gpa, self.io, owner);
            owner.deinit(self.gpa, self.io);
            self.owner = null;
            self.gpa.free(home);
            self.scratch_home = null;
        }
    }

    pub fn verify(self: *Verifier, options: Options) !void {
        if (self.hasPending()) return error.CleanupUnconfirmed;
        self.failure = .{};
        self.execute(options) catch |err| {
            if (self.failure.cause == null) self.failure.cause = err;
            self.cleanup() catch return error.CleanupUnconfirmed;
            return err;
        };
        self.cleanup() catch |err| {
            self.failure.cause = err;
            return err;
        };
    }

    fn execute(self: *Verifier, options: Options) !void {
        try absolutePath(options.candidate);
        try absolutePath(options.source_db);
        try absolutePath(options.scratch_parent);
        if (options.timeout_ms <= 0) return error.InvalidTimeout;
        var random: [16]u8 = undefined;
        try self.io.randomSecure(&random);
        const parent = try Dir.cwd().realPathFileAlloc(self.io, options.scratch_parent, self.gpa);
        defer self.gpa.free(parent);
        const home = try std.fmt.allocPrint(self.gpa, "{s}/selfupdate-verify-{s}", .{ parent, std.fmt.bytesToHex(random, .lower) });
        var owned = false;
        defer if (!owned) self.gpa.free(home);
        try Dir.cwd().createDir(self.io, home, .fromMode(0o700));
        self.scratch_home = home;
        owned = true;
        self.owner = try directory_owner.openOwned(self.gpa, self.io, home);
        const database = try std.fs.path.join(self.gpa, &.{ home, "harness.db" });
        defer self.gpa.free(database);
        try copy(self.gpa, self.io, options.source_db, database);
        var env = try environment(self.gpa, self.parent_env, home);
        defer env.deinit();
        const outcome = raw_process.run(self.gpa, self.io, .{
            .argv = &.{ options.candidate, "selfupdate-verify", "--home", home },
            .cwd = home,
            .env = &env,
            .stdout_limit = 64 * 1024,
            .stderr_limit = 64 * 1024,
            .timeout = .{ .raw = .fromMilliseconds(options.timeout_ms), .clock = .awake },
            .abort = options.abort,
        });
        switch (outcome) {
            .completed => |captured| {
                defer self.gpa.free(captured.stdout);
                defer self.gpa.free(captured.stderr);
                const code: i32 = switch (captured.term) {
                    .exited => |code| code,
                    .signal, .stopped => |signal| 128 + @as(i32, @intCast(@backingInt(signal))),
                    .unknown => 255,
                };
                if (code != 0) {
                    self.failure.record(code, error.CandidateVerificationFailed, captured.stdout, captured.stderr);
                    return error.CandidateVerificationFailed;
                }
            },
            .failed => |failure| {
                self.failure.record(null, failure.cause, "", "");
                if (failure.survivor != null or failure.cleanup_error != null) self.pending = failure;
                return failure.cause;
            },
        }
    }
};

pub fn environment(gpa: Allocator, parent: *const std.process.Environ.Map, home: []const u8) !std.process.Environ.Map {
    var env = try proc.environment(gpa, parent);
    errdefer env.deinit();
    inline for (.{ "HOME", "HARNESS_HOME", "TMPDIR", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME" }) |key| try env.put(key, home);
    return env;
}
