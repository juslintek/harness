const std = @import("std");
const control_db = @import("control_db.zig");
const update_wire = @import("update_wire.zig");
const config = @import("../config.zig");
const sqlite = @import("../db/sqlite.zig");
const home_lock = @import("../db/lock.zig");
const process = @import("../runtimes/process.zig");
const snapshot = @import("snapshot.zig");
const owned_directory = @import("owned_directory.zig");
const codes = @import("../auth/codes.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
extern "c" fn harness_raw_waitid(pid: std.c.pid_t, exited: *c_int, error_number: *c_int) c_int;
extern "c" fn dup(fd: c_int) c_int;
extern "c" fn dup2(old: c_int, new: c_int) c_int;

pub const Mode = enum { standalone, embedded, managed };
pub const Options = struct {
    home: []const u8,
    current: []const u8,
    previous: []const u8,
    candidate: []const u8,
    snapshot: []const u8,
    request: []const u8,
    commit: []const u8,
    old_pid: std.c.pid_t,
    port: u16,
    host: []const u8 = "127.0.0.1",
    origin: ?[]const u8 = null,
    trust_proxy: bool = false,
    fresh_linux_run: ?[]const u8 = null,
    version: []const u8,
    previous_version: []const u8 = @import("../health.zig").version,
    instance_id: []const u8,
    nonce: []const u8,
    mode: Mode = .standalone,
    old_exit_ms: i64 = 60_000,
    health_ms: i64 = 30_000,
};
pub const Outcome = enum { done, rolled_back };

pub fn requireWriteSafeHandoff() error{WriteSafeHandoffRequired}!void {
    return error.WriteSafeHandoffRequired;
}

fn token(value: []const u8, maximum: usize) bool {
    if (value.len == 0 or value.len > maximum) return false;
    for (value) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return false;
    return true;
}

fn requestValid(value: []const u8) bool {
    if (!token(value, 200)) return false;
    return std.mem.findScalar(u8, value, '.') == null;
}

fn uuidValid(value: []const u8) bool {
    if (value.len != 36) return false;
    for (value, 0..) |byte, position| {
        if (position == 8 or position == 13 or position == 18 or position == 23) {
            if (byte != '-') return false;
        } else if (!std.ascii.isHex(byte)) return false;
    }
    return true;
}

fn validatePaths(gpa: Allocator, io: std.Io, options: Options) !void {
    const bin = try std.fs.path.join(gpa, &.{ options.home, "bin" });
    defer gpa.free(bin);
    const snapshots = try std.fs.path.join(gpa, &.{ options.home, "snapshots" });
    defer gpa.free(snapshots);
    try trusted(gpa, io, options.candidate, bin);
    try trusted(gpa, io, options.previous, bin);
    try trusted(gpa, io, options.snapshot, snapshots);
}

fn pathValid(path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path) or path.len < 2 or path[path.len - 1] == '/' or std.mem.findScalar(u8, path, 0) != null) return false;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    return true;
}

fn beneath(path: []const u8, parent: []const u8) bool {
    return path.len > parent.len and std.mem.startsWith(u8, path, parent) and path[parent.len] == '/';
}

pub fn validateOptions(options: Options) !void {
    if (options.mode != .standalone) return error.UnsupportedLaunchMode;
    try validateValues(options);
}

fn validateValues(options: Options) !void {
    if (options.commit.len != 40 and options.commit.len != 64) return error.InvalidCommit;
    for (options.commit) |byte| if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return error.InvalidCommit;
    if (options.old_pid <= 1 or options.port == 0) return error.InvalidSwapOptions;
    if (options.old_exit_ms <= 0 or options.old_exit_ms > 300_000 or options.health_ms <= 0 or options.health_ms > 300_000) return error.InvalidTimeout;
    if (!requestValid(options.request) or !token(options.nonce, 128) or !token(options.version, 128) or !token(options.previous_version, 128) or !uuidValid(options.instance_id)) return error.InvalidSwapOptions;
    if (options.fresh_linux_run) |admission| {
        if (admission.len == 0 or admission.len > 64 * 1024) return error.InvalidFreshLinuxConfig;
        const parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, admission, .{}) catch return error.InvalidFreshLinuxConfig;
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidFreshLinuxConfig;
    }
    inline for (.{ "home", "current", "previous", "candidate", "snapshot" }) |field| if (!pathValid(@field(options, field))) return error.InvalidPath;
    var path_buffer: [Dir.max_path_bytes]u8 = undefined;
    const bin = try std.fmt.bufPrint(&path_buffer, "{s}/bin", .{options.home});
    if (!beneath(options.previous, bin) or !beneath(options.candidate, bin)) return error.UntrustedPath;
    var current_buffer: [Dir.max_path_bytes]u8 = undefined;
    if (!std.mem.eql(u8, options.current, try std.fmt.bufPrint(&current_buffer, "{s}/bin/current", .{options.home}))) return error.UntrustedPath;
    var snapshots_buffer: [Dir.max_path_bytes]u8 = undefined;
    if (!beneath(options.snapshot, try std.fmt.bufPrint(&snapshots_buffer, "{s}/snapshots", .{options.home}))) return error.UntrustedPath;
    if (std.mem.eql(u8, options.candidate, options.previous) or std.mem.eql(u8, options.candidate, options.current) or std.mem.eql(u8, options.previous, options.current)) return error.InvalidSwapOptions;
    if (options.host.len == 0 or options.host.len > 255) return error.InvalidHost;
    for (options.host) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '-' and byte != ':') return error.InvalidHost;
    var env = std.process.Environ.Map.init(std.heap.page_allocator);
    defer env.deinit();
    try env.put("HARNESS_HOME", options.home);
    try env.put("HARNESS_HOST", options.host);
    if (options.origin) |origin| try env.put("HARNESS_ORIGIN", origin);
    const loaded = try config.load(std.heap.page_allocator, &env);
    loaded.deinit(std.heap.page_allocator);
}

pub fn parseArgs(args: []const []const u8) !Options {
    const names = [_][]const u8{ "home", "current", "previous", "candidate", "snapshot", "request", "old-pid", "port", "host", "origin", "trust-proxy", "version", "instance-id", "nonce", "mode", "old-exit-ms", "health-ms", "fresh-linux-run", "previous-version", "commit" };
    var values: [names.len]?[]const u8 = @splat(null);
    if (args.len % 2 != 0) return error.InvalidArguments;
    var index: usize = 0;
    while (index < args.len) : (index += 2) {
        if (!std.mem.startsWith(u8, args[index], "--")) return error.InvalidArguments;
        const name = args[index][2..];
        var matched = false;
        for (names, 0..) |expected, slot| {
            if (!std.mem.eql(u8, name, expected)) continue;
            if (values[slot] != null) return error.DuplicateArgument;
            if (args[index + 1].len == 0 or std.mem.startsWith(u8, args[index + 1], "--")) return error.InvalidArguments;
            values[slot] = args[index + 1];
            matched = true;
            break;
        }
        if (!matched) return error.UnknownArgument;
    }
    const options: Options = .{
        .home = values[0] orelse return error.MissingArgument,
        .current = values[1] orelse return error.MissingArgument,
        .previous = values[2] orelse return error.MissingArgument,
        .candidate = values[3] orelse return error.MissingArgument,
        .snapshot = values[4] orelse return error.MissingArgument,
        .request = values[5] orelse return error.MissingArgument,
        .old_pid = try positive(std.c.pid_t, values[6] orelse return error.MissingArgument),
        .port = try positive(u16, values[7] orelse return error.MissingArgument),
        .host = values[8] orelse "127.0.0.1",
        .origin = values[9],
        .trust_proxy = try boolean(values[10] orelse "false"),
        .version = values[11] orelse return error.MissingArgument,
        .instance_id = values[12] orelse return error.MissingArgument,
        .nonce = values[13] orelse return error.MissingArgument,
        .mode = std.meta.stringToEnum(Mode, values[14] orelse "standalone") orelse return error.InvalidArguments,
        .old_exit_ms = try positive(i64, values[15] orelse "60000"),
        .health_ms = try positive(i64, values[16] orelse "30000"),
        .fresh_linux_run = values[17],
        .previous_version = values[18] orelse @import("../health.zig").version,
        .commit = values[19] orelse return error.MissingArgument,
    };
    try validateOptions(options);
    return options;
}

fn positive(comptime T: type, text: []const u8) !T {
    if (text.len == 0) return error.InvalidNumber;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidNumber;
    const number = std.fmt.parseInt(T, text, 10) catch return error.InvalidNumber;
    if (number <= 0) return error.InvalidNumber;
    return number;
}

fn boolean(text: []const u8) !bool {
    if (std.mem.eql(u8, text, "true")) return true;
    if (std.mem.eql(u8, text, "false")) return false;
    return error.InvalidBoolean;
}

fn trusted(gpa: Allocator, io: std.Io, path: []const u8, parent: []const u8) !void {
    const real = try Dir.cwd().realPathFileAlloc(io, path, gpa);
    defer gpa.free(real);
    if (!beneath(real, parent) or !std.mem.eql(u8, real, path)) return error.UntrustedPath;
}

pub fn flipCurrent(gpa: Allocator, io: std.Io, current: []const u8, target: []const u8) !void {
    const parent_path = std.fs.path.dirname(current) orelse return error.InvalidPath;
    const parent = try Dir.openDirAbsolute(io, parent_path, .{ .follow_symlinks = false });
    defer parent.close(io);
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const temporary = try std.fmt.allocPrint(gpa, ".swap-{s}", .{std.fmt.bytesToHex(random, .lower)});
    defer gpa.free(temporary);
    try parent.symLink(io, target, temporary, .{});
    defer parent.deleteFile(io, temporary) catch |err| if (err != error.FileNotFound) std.log.warn("swap link cleanup: {t}", .{err});
    try parent.rename(temporary, parent, std.fs.path.basename(current), io);
}

pub fn markerName(buffer: []u8, request: []const u8) ![]const u8 {
    if (!requestValid(request)) return error.InvalidSwapOptions;
    return std.fmt.bufPrint(buffer, "{s}-swap.pid", .{request});
}

pub fn environment(gpa: Allocator, parent: *const std.process.Environ.Map, options: Options) !std.process.Environ.Map {
    if (parent.get("HARNESS_EMBEDDED_PARENT_PID") != null) return error.UnsupportedLaunchMode;
    var env = try snapshot.environment(gpa, parent, options.home);
    errdefer env.deinit();
    var port: [8]u8 = undefined;
    try env.put("HARNESS_PORT", try std.fmt.bufPrint(&port, "{d}", .{options.port}));
    try env.put("HARNESS_HOST", options.host);
    try env.put("HARNESS_TRUST_PROXY", if (options.trust_proxy) "true" else "false");
    if (options.fresh_linux_run) |admission| try env.put("HARNESS_FRESH_LINUX_RUN", admission);
    if (options.origin) |origin| try env.put("HARNESS_ORIGIN", origin);
    return env;
}

pub const Helper = struct {
    gpa: Allocator,
    io: std.Io,
    parent_env: *const std.process.Environ.Map,
    active: ?*process.Process = null,
    drain: std.Io.Group = .init,

    pub fn init(gpa: Allocator, io: std.Io, parent_env: *const std.process.Environ.Map) Helper {
        return .{ .gpa = gpa, .io = io, .parent_env = parent_env };
    }

    pub fn cleanup(self: *Helper) !void {
        const child = self.active orelse return;
        _ = child.terminate(2000) catch return error.CleanupUnconfirmed;
        self.drain.cancel(self.io);
        if (child.stderrTail(self.gpa)) |tail| {
            defer self.gpa.free(tail);
            if (tail.len > 0) std.log.info("selfupdate child stderr: {s}", .{tail});
        } else |err| std.log.warn("selfupdate stderr unavailable: {t}", .{err});
        child.destroy();
        self.active = null;
    }

    pub fn waitForCleanup(self: *Helper) !void {
        while (self.active) |child| {
            const ready = if (child.child.id != null)
                exited(child) catch false
            else
                child.leader_term != null and !process.groupExists(child.pgid);
            if (ready) {
                self.cleanup() catch {
                    try self.io.sleep(.fromMilliseconds(1000), .awake);
                    continue;
                };
                return;
            }
            try self.io.sleep(.fromMilliseconds(1000), .awake);
        }
    }

    fn launch(self: *Helper, executable: []const u8, options: Options) !void {
        if (self.active != null) return error.CleanupUnconfirmed;
        var env = try environment(self.gpa, self.parent_env, options);
        defer env.deinit();
        const log = try std.fmt.allocPrint(self.gpa, "{s}/selfupdate-{s}.log", .{ options.home, options.request });
        defer self.gpa.free(log);
        self.active = try process.Process.spawn(self.gpa, self.io, .{ .argv = &.{ executable, "serve" }, .cwd = options.home, .env = &env, .tee_path = log });
        self.drain.concurrent(self.io, drainLines, .{self.active.?}) catch |err| {
            try self.cleanup();
            return err;
        };
    }

    pub fn run(self: *Helper, options: Options) !Outcome {
        return self.execute(options, true);
    }

    pub fn execute(self: *Helper, options: Options, send_acknowledgement: bool) !Outcome {
        if (self.active != null) return error.CleanupUnconfirmed;
        try validateOptions(options);
        if (self.parent_env.get("HARNESS_EMBEDDED_PARENT_PID") != null) return error.UnsupportedLaunchMode;
        const home_real = try Dir.cwd().realPathFileAlloc(self.io, options.home, self.gpa);
        defer self.gpa.free(home_real);
        if (!std.mem.eql(u8, home_real, options.home)) return error.UntrustedPath;
        try validatePaths(self.gpa, self.io, options);
        const current_real = try Dir.cwd().realPathFileAlloc(self.io, options.current, self.gpa);
        defer self.gpa.free(current_real);
        if (!std.mem.eql(u8, current_real, options.candidate)) return error.CurrentChanged;
        const home = try Dir.openDirAbsolute(self.io, options.home, .{ .follow_symlinks = false });
        defer home.close(self.io);
        const snapshots = try home.openDir(self.io, "snapshots", .{ .follow_symlinks = false });
        defer snapshots.close(self.io);
        var marker_buffer: [220]u8 = undefined;
        const marker = try markerName(&marker_buffer, options.request);
        const marker_file = try snapshots.createFile(self.io, marker, .{ .exclusive = true, .permissions = .fromMode(0o600) });
        {
            defer marker_file.close(self.io);
            var pid_buffer: [32]u8 = undefined;
            try marker_file.writeStreamingAll(self.io, try std.fmt.bufPrint(&pid_buffer, "{d}\n", .{std.c.getpid()}));
            try marker_file.sync(self.io);
        }
        defer if (self.active == null) snapshots.deleteFile(self.io, marker) catch |err| std.log.warn("swap marker retained: {t}", .{err});
        if (send_acknowledgement) try self.acknowledge(options);
        return self.performSwap(options) catch |err| {
            self.record(options, "failed", @errorName(err)) catch |record_error| {
                if (record_error != error.SwapStateChanged) return record_error;
            };
            return err;
        };
    }

    fn performSwap(self: *Helper, options: Options) !Outcome {
        try self.waitOld(options);
        const live_path = try std.fs.path.join(self.gpa, &.{ options.home, "harness.db" });
        defer self.gpa.free(live_path);
        try requireSwapping(self.gpa, live_path, options);
        self.launch(options.candidate, options) catch |err| return self.rollback(options, @errorName(err));
        self.waitHealthy(options, options.version) catch |err| {
            try self.cleanup();
            return self.rollback(options, @errorName(err));
        };
        try self.record(options, "done", null);
        try self.supervise();
        return .done;
    }

    fn acknowledge(self: *Helper, options: Options) !void {
        const acknowledgement = dup(1);
        if (acknowledgement < 0) return error.AcknowledgementFailed;
        const ack: std.Io.File = .{ .handle = acknowledgement, .flags = .{ .nonblocking = false } };
        defer ack.close(self.io);
        const log_path = try std.fmt.allocPrint(self.gpa, "{s}/selfupdate-{s}.log", .{ options.home, options.request });
        defer self.gpa.free(log_path);
        const fd = try std.posix.openat(std.posix.AT.FDCWD, log_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
        const log: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        defer log.close(self.io);
        if ((try log.stat(self.io)).kind != .file) return error.InvalidLogFile;
        if (dup2(log.handle, 1) < 0 or dup2(log.handle, 2) < 0) return error.AcknowledgementFailed;
        var line: [512]u8 = undefined;
        try ack.writeStreamingAll(self.io, try std.fmt.bufPrint(&line, "ready:{s}:{d}:{s}\n", .{ options.request, std.c.getpid(), options.nonce }));
    }

    fn waitOld(self: *Helper, options: Options) !void {
        const started = std.Io.Clock.Timestamp.now(self.io, .awake);
        while (try alive(options.old_pid)) {
            if (elapsed(self.io, started) >= options.old_exit_ms) return error.OldProcessStillRunning;
            try self.io.sleep(.fromMilliseconds(20), .awake);
        }
    }

    fn supervise(self: *Helper) !void {
        while (!(try exited(self.active.?))) try self.io.sleep(.fromMilliseconds(100), .awake);
        try self.cleanup();
    }

    fn waitHealthy(self: *Helper, options: Options, version: ?[]const u8) !void {
        const Race = union(enum) { probe: anyerror!void, timeout: std.Io.Cancelable!void };
        var select: std.Io.Select(Race) = .init(self.io, &.{});
        defer select.cancelDiscard();
        try select.concurrent(.probe, healthLoop, .{ self, options, version });
        try select.concurrent(.timeout, sleep, .{ self.io, options.health_ms });
        switch (try select.await()) {
            .probe => |outcome| try outcome,
            .timeout => return error.HealthTimeout,
        }
    }

    fn rollback(self: *Helper, options: Options, reason: []const u8) !Outcome {
        if (self.active != null) return error.CleanupUnconfirmed;
        try restore(self.gpa, self.io, options);
        try flipCurrent(self.gpa, self.io, options.current, options.previous);
        try self.launch(options.previous, options);
        self.waitHealthy(options, options.previous_version) catch |err| {
            try self.cleanup();
            return err;
        };
        try self.record(options, "rolled_back", reason);
        try self.supervise();
        return .rolled_back;
    }

    fn record(self: *Helper, options: Options, status: []const u8, reason: ?[]const u8) !void {
        const path = try std.fs.path.join(self.gpa, &.{ options.home, "harness.db" });
        defer self.gpa.free(path);
        const db = try sqlite.Db.openExisting(self.gpa, path);
        defer db.close();
        const changed = try codes.touched(db, "UPDATE update_requests SET status = ?, reason = COALESCE(?, reason) WHERE id = ? AND status = 'swapping' AND commit_sha = ? RETURNING id", &.{ .{ .text = status }, codes.Param.opt(reason), .{ .text = options.request }, .{ .text = options.commit } });
        if (changed != 1) return error.SwapStateChanged;
    }
};

fn sleep(io: std.Io, milliseconds: i64) std.Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(milliseconds), .awake);
}

fn elapsed(io: std.Io, start: std.Io.Clock.Timestamp) i64 {
    return @intCast(@divTrunc(start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds, std.time.ns_per_ms));
}

fn alive(pid: std.c.pid_t) !bool {
    std.posix.kill(pid, @fromBackingInt(0)) catch |err| switch (err) {
        error.ProcessNotFound => return false,
        else => return error.ProcessLivenessUnknown,
    };
    return true;
}

fn exited(child: *process.Process) !bool {
    var stopped: c_int = 0;
    var number: c_int = 0;
    if (harness_raw_waitid(child.pgid, &stopped, &number) != 0) return error.ChildStateUnknown;
    return stopped != 0;
}

fn drainLines(child: *process.Process) void {
    while (child.lines.getOne(child.io)) |line| {
        switch (line) {
            .text => |text| child.gpa.free(text),
            .eof, .failed => return,
        }
    } else |_| return;
}

fn lockMatches(gpa: Allocator, io: std.Io, home: []const u8, pid: std.c.pid_t) !bool {
    const directory = try Dir.openDirAbsolute(io, home, .{ .follow_symlinks = false });
    defer directory.close(io);
    const stat = directory.statFile(io, "harness.lock", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (stat.kind != .file or stat.size > 64) return error.UnreadableHomeLock;
    const fd = try std.posix.openat(directory.handle, "harness.lock", .{ .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true, .NOCTTY = true }, 0);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const opened = try file.stat(io);
    if (opened.kind != .file or opened.inode != stat.inode) return error.UnreadableHomeLock;
    var buffer: [65]u8 = undefined;
    const length = try file.readPositionalAll(io, &buffer, 0);
    _ = gpa;
    return (positive(std.c.pid_t, std.mem.trimEnd(u8, buffer[0..length], "\r\n \t")) catch return error.UnreadableHomeLock) == pid;
}

fn healthLoop(self: *Helper, options: Options, version: ?[]const u8) !void {
    while (true) {
        if (try exited(self.active.?)) return error.CandidateExited;
        if (try lockMatches(self.gpa, self.io, options.home, self.active.?.pgid)) {
            healthRequest(self, options, version) catch |err| {
                if (err == error.Canceled) return err;
                try self.io.sleep(.fromMilliseconds(50), .awake);
                continue;
            };
            if (!(try exited(self.active.?)) and try lockMatches(self.gpa, self.io, options.home, self.active.?.pgid)) return;
        }
        try self.io.sleep(.fromMilliseconds(50), .awake);
    }
}

fn healthRequest(self: *Helper, options: Options, version: ?[]const u8) !void {
    const host = if (std.mem.eql(u8, options.host, "0.0.0.0")) "127.0.0.1" else if (std.mem.eql(u8, options.host, "::")) "[::1]" else options.host;
    const url = if (std.mem.findScalar(u8, host, ':') != null and !std.mem.startsWith(u8, host, "["))
        try std.fmt.allocPrint(self.gpa, "http://[{s}]:{d}/api/health", .{ host, options.port })
    else
        try std.fmt.allocPrint(self.gpa, "http://{s}:{d}/api/health", .{ host, options.port });
    defer self.gpa.free(url);
    var client: std.http.Client = .{ .allocator = self.gpa, .io = self.io };
    defer client.deinit();
    var body: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&body);
    const response = try client.fetch(.{ .location = .{ .url = url }, .response_writer = &writer, .redirect_behavior = .unhandled });
    if (response.status != .ok) return error.InvalidHealth;
    const parsed = try std.json.parseFromSlice(std.json.Value, self.gpa, writer.buffered(), .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidHealth;
    const ok = parsed.value.object.get("ok") orelse return error.InvalidHealth;
    const instance = parsed.value.object.get("instanceId") orelse return error.InvalidHealth;
    const actual_version = parsed.value.object.get("version") orelse return error.InvalidHealth;
    if (ok != .bool or !ok.bool or instance != .string or !std.mem.eql(u8, instance.string, options.instance_id) or actual_version != .string) return error.InvalidHealth;
    if (version) |expected| if (!std.mem.eql(u8, actual_version.string, expected)) return error.InvalidHealth;
}

fn requireSwapping(gpa: Allocator, path: []const u8, options: Options) !void {
    const db = try sqlite.Db.openReadOnly(gpa, path);
    defer db.close();
    if (!try codes.exists(db, "SELECT 1 FROM update_requests WHERE id = ? AND status = 'swapping' AND commit_sha = ?", &.{ .{ .text = options.request }, .{ .text = options.commit } })) return error.SwapStateChanged;
}

pub fn restore(gpa: Allocator, io: std.Io, options: Options) !void {
    try validateOptions(options);
    try validatePaths(gpa, io, options);
    const home = try Dir.openDirAbsolute(io, options.home, .{ .follow_symlinks = false });
    defer home.close(io);
    var held: home_lock.Held = .{};
    var lock = try home_lock.acquire(io, home, &held);
    defer lock.release();
    try restoreWithHeld(gpa, io, options, &lock);
}

pub fn restoreWithHeld(gpa: Allocator, io: std.Io, options: Options, lock: *const home_lock.HomeLock) !void {
    return restoreHeld(gpa, io, options, lock, null);
}

const Frozen = struct { pin: update_wire.Pin, swapping_at: u64 };
const RestoreConstraint = union(enum) { legacy: struct { id: []const u8, commit: []const u8 }, pinned: Frozen };

pub fn restorePinnedWithHeld(gpa: Allocator, io: std.Io, options: Options, lock: *const home_lock.HomeLock, pin: update_wire.Pin, swapping_at: u64) !void {
    if (!std.mem.eql(u8, options.request, pin.id) or !std.mem.eql(u8, options.commit, pin.commitSha)) return error.PinChanged;
    return restoreHeld(gpa, io, options, lock, .{ .pin = pin, .swapping_at = swapping_at });
}

pub fn restorePinnedSnapshotWithHeld(gpa: Allocator, io: std.Io, home_path: []const u8, transaction: []const u8, lock: *const home_lock.HomeLock, pin: update_wire.Pin, swapping_at: u64) !void {
    if (!pathValid(home_path)) return error.InvalidPath;
    try @import("control_startup.zig").validateEpoch(transaction);
    const home = try Dir.openDirAbsolute(io, home_path, .{ .follow_symlinks = false });
    defer home.close(io);
    try lock.assertDirectory(home);
    const parent = try home.openDir(io, ".embedded-update", .{ .follow_symlinks = false });
    defer parent.close(io);
    const directory = try parent.openDir(io, transaction, .{ .follow_symlinks = false });
    defer directory.close(io);
    const stat = try directory.statFile(io, "rollback.db", .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.InvalidSnapshot;
    const snapshot_path = try std.fs.path.join(gpa, &.{ home_path, ".embedded-update", transaction, "rollback.db" });
    defer gpa.free(snapshot_path);
    try restoreDatabase(gpa, io, home_path, snapshot_path, .{ .pinned = .{ .pin = pin, .swapping_at = swapping_at } });
    try lock.assertDirectory(home);
}

fn requirePinned(db: sqlite.Db, gpa: Allocator, frozen: Frozen) !void {
    try control_db.requirePin(db, gpa, frozen.pin, "swapping", frozen.swapping_at);
    try control_db.probeABI(db, gpa, frozen.pin, frozen.swapping_at);
}

fn restoreHeld(gpa: Allocator, io: std.Io, options: Options, lock: *const home_lock.HomeLock, frozen: ?Frozen) !void {
    try validateValues(options);
    const home = try Dir.openDirAbsolute(io, options.home, .{ .follow_symlinks = false });
    defer home.close(io);
    try lock.assertDirectory(home);
    try validatePaths(gpa, io, options);
    try restoreDatabase(gpa, io, options.home, options.snapshot, if (frozen) |expected| .{ .pinned = expected } else .{ .legacy = .{ .id = options.request, .commit = options.commit } });
}

fn requireRestoreState(gpa: Allocator, path: []const u8, constraint: RestoreConstraint) !void {
    const db = if (constraint == .pinned) try sqlite.Db.openExisting(gpa, path) else try sqlite.Db.openReadOnly(gpa, path);
    defer db.close();
    switch (constraint) {
        .pinned => |expected| try requirePinned(db, gpa, expected),
        .legacy => |expected| if (!try codes.exists(db, "SELECT 1 FROM update_requests WHERE id = ? AND status = 'swapping' AND commit_sha = ?", &.{ .{ .text = expected.id }, .{ .text = expected.commit } })) return error.SwapStateChanged,
    }
}

fn restoreDatabase(gpa: Allocator, io: std.Io, home_path: []const u8, snapshot_path: []const u8, constraint: RestoreConstraint) !void {
    const live_path = try std.fs.path.join(gpa, &.{ home_path, "harness.db" });
    defer gpa.free(live_path);
    try requireRestoreState(gpa, live_path, constraint);
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const stage = try std.fmt.allocPrint(gpa, "{s}/.selfupdate-restore-{s}", .{ home_path, std.fmt.bytesToHex(random, .lower) });
    defer gpa.free(stage);
    try Dir.cwd().createDir(io, stage, .fromMode(0o700));
    var owner = try owned_directory.openOwned(gpa, io, stage);
    defer owner.deinit(gpa, io);
    defer owned_directory.removeOwned(gpa, io, &owner) catch |err| std.log.warn("restore staging retained: {t}", .{err});
    const staged = try std.fs.path.join(gpa, &.{ stage, "harness.db" });
    defer gpa.free(staged);
    try snapshot.copy(gpa, io, snapshot_path, staged);
    try requireRestoreState(gpa, staged, constraint);
    const staged_db = try sqlite.Db.openReadOnly(gpa, staged);
    defer staged_db.close();
    const live_db = try sqlite.Db.openExisting(gpa, live_path);
    defer live_db.close();
    if (constraint == .pinned) try requirePinned(live_db, gpa, constraint.pinned);
    try live_db.copyFrom(staged_db);
    if (constraint == .pinned) try requirePinned(live_db, gpa, constraint.pinned);
}

pub fn run(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 2;
    const options = parseArgs(args[2..]) catch |err| {
        std.debug.print("harness swap: {t}\n", .{err});
        return 2;
    };
    requireWriteSafeHandoff() catch |err| {
        std.debug.print("harness swap: {t}\n", .{err});
        return 2;
    };
    var helper = Helper.init(init.gpa, init.io, init.environ_map);
    _ = helper.run(options) catch |err| {
        std.log.err("swap failed: {t}", .{err});
        helper.cleanup() catch {
            while (true) {
                helper.waitForCleanup() catch continue;
                return 1;
            }
        };
        return 1;
    };
    return 0;
}

test {
    _ = @import("swap_test.zig");
}
