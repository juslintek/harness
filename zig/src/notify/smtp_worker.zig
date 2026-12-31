const std = @import("std");
const smtp = @import("smtp.zig");
const raw_process = @import("../runtimes/raw_process.zig");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const max_request = 16 * 1024;
const max_response = 1024;
const timeout_s = 10;

const FailureNode = struct {
    failure: raw_process.Failure,
    next: ?*FailureNode = null,
};

pub const Owner = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    closed: bool = false,
    active: usize = 0,
    abort: Io.Event = .unset,
    failures: ?*FailureNode = null,

    pub fn init(gpa: Allocator, io: Io) Owner {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn closeAdmission(self: *Owner) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.closed = true;
        self.abort.set(self.io);
    }

    pub fn shutdownChecked(self: *Owner) !void {
        self.closeAdmission();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.active != 0) return error.SmtpSendsActive;
        if (self.failures != null) return error.CleanupUnconfirmed;
    }

    pub fn send(self: *Owner, arena: Allocator, request: smtp.Request) !smtp.Result {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const payload = try std.json.Stringify.valueAlloc(scratch.allocator(), request, .{});
        defer std.crypto.secureZero(u8, payload);
        if (payload.len > max_request) return error.SmtpRequestTooLarge;
        const binary = try std.process.executablePathAlloc(self.io, scratch.allocator());
        return self.execute(arena, payload, &.{ binary, "__smtp-send" }, .{ .raw = .fromSeconds(timeout_s), .clock = .awake });
    }

    fn execute(self: *Owner, arena: Allocator, payload: []const u8, argv: []const []const u8, timeout: Io.Clock.Duration) !smtp.Result {
        const deadline = Io.Clock.Timestamp.now(self.io, .awake).addDuration(timeout);
        self.mutex.lockUncancelable(self.io);
        if (self.closed or self.failures != null) {
            self.mutex.unlock(self.io);
            return error.SmtpAdmissionClosed;
        }
        self.active += 1;
        self.mutex.unlock(self.io);
        defer {
            self.mutex.lockUncancelable(self.io);
            self.active -= 1;
            self.mutex.unlock(self.io);
        }
        const retained = try self.gpa.create(FailureNode);
        var keep_failure = false;
        defer if (!keep_failure) self.gpa.destroy(retained);
        const pipe = try inputPipe();
        defer pipe[0].close(self.io);
        defer pipe[1].close(self.io);
        var writer: InputWriter = .{ .file = pipe[1], .payload = payload };
        var writers: Io.Group = .init;
        defer writers.cancel(self.io);
        try writers.concurrent(self.io, InputWriter.run, .{ &writer, self.io });
        var env: std.process.Environ.Map = .init(self.gpa);
        defer env.deinit();
        const remaining = deadline.durationFromNow(self.io);
        if (remaining.raw.nanoseconds <= 0) return error.SmtpTimeout;
        const outcome = raw_process.run(self.gpa, self.io, .{
            .argv = argv,
            .cwd = "/",
            .env = &env,
            .stdin = pipe[0],
            .stdout_limit = max_response,
            .stderr_limit = max_response,
            .timeout = remaining,
            .abort = &self.abort,
        });
        writers.cancel(self.io);
        const captured = switch (outcome) {
            .failed => |failure| {
                if (failure.survivor != null or failure.cleanup_error != null) {
                    retained.* = .{ .failure = failure };
                    self.mutex.lockUncancelable(self.io);
                    retained.next = self.failures;
                    self.failures = retained;
                    self.closed = true;
                    self.abort.set(self.io);
                    self.mutex.unlock(self.io);
                    keep_failure = true;
                    return error.CleanupUnconfirmed;
                }
                return switch (failure.cause) {
                    error.Timeout => error.SmtpTimeout,
                    else => failure.cause,
                };
            },
            .completed => |captured| captured,
        };
        defer self.gpa.free(captured.stdout);
        defer self.gpa.free(captured.stderr);
        if (writer.failure) |failure| return failure;
        if (!writer.complete) return error.SmtpWorkerFailed;
        if (captured.term != .exited or captured.term.exited != 0) return error.SmtpWorkerFailed;
        try self.io.checkCancel();
        if (deadline.durationFromNow(self.io).raw.nanoseconds <= 0) return error.SmtpTimeout;
        return std.json.parseFromSliceLeaky(smtp.Result, arena, captured.stdout, .{ .allocate = .alloc_always });
    }
};

const InputWriter = struct {
    file: Io.File,
    payload: []const u8,
    failure: ?anyerror = null,
    complete: bool = false,

    fn run(self: *InputWriter, io: Io) Io.Cancelable!void {
        var buffer: [512]u8 = undefined;
        defer std.crypto.secureZero(u8, &buffer);
        var input = self.file.writerStreaming(io, &buffer);
        input.interface.writeInt(u16, @intCast(self.payload.len), .big) catch |err| {
            self.failure = err;
            return;
        };
        input.interface.writeAll(self.payload) catch |err| {
            self.failure = err;
            return;
        };
        input.interface.flush() catch |err| {
            self.failure = err;
            return;
        };
        self.complete = true;
    }
};

fn inputPipe() ![2]Io.File {
    const handles = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    return .{
        .{ .handle = handles[0], .flags = .{ .nonblocking = false } },
        .{ .handle = handles[1], .flags = .{ .nonblocking = false } },
    };
}

pub const Test = if (builtin.is_test) struct {
    pub fn execute(owner: *Owner, arena: Allocator, payload: []const u8, argv: []const []const u8, timeout_ms: i64) !smtp.Result {
        return owner.execute(arena, payload, argv, .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake });
    }

    pub fn retain(owner: *Owner, failure: raw_process.Failure) !void {
        const retained = try owner.gpa.create(FailureNode);
        retained.* = .{ .failure = failure, .next = owner.failures };
        owner.failures = retained;
    }

    pub fn releaseFixture(owner: *Owner) void {
        while (owner.failures) |failure| {
            std.debug.assert(failure.failure.survivor == null);
            owner.failures = failure.next;
            owner.gpa.destroy(failure);
        }
    }
} else struct {};

const Event = union(enum) {
    reply: anyerror!smtp.Result,
    timeout: Io.Cancelable!void,
};

pub fn send(gpa: Allocator, arena: Allocator, io: Io, request: smtp.Request) !smtp.Result {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const allocator = scratch.allocator();
    const payload = try std.json.Stringify.valueAlloc(allocator, request, .{});
    if (payload.len > max_request) return error.SmtpRequestTooLarge;

    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_s), .clock = .awake } };
    const deadline = timeout.toDeadline(io);
    var events: [2]Event = undefined;
    var pending: Io.Select(Event) = .init(io, &events);
    defer pending.cancelDiscard();
    try pending.concurrent(.timeout, Io.Timeout.sleep, .{ deadline, io });
    try pending.concurrent(.reply, sendWorker, .{ allocator, io, payload });
    const reply = switch (try pending.await()) {
        .reply => |result| try result,
        .timeout => |result| {
            try result;
            return error.SmtpTimeout;
        },
    };
    try io.checkCancel();
    if (deadline.deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.SmtpTimeout;
    return .{
        .ok = reply.ok,
        .retry = reply.retry,
        .reason = if (reply.reason) |reason| try arena.dupe(u8, reason) else null,
    };
}

fn sendWorker(allocator: Allocator, io: Io, payload: []const u8) !smtp.Result {
    const binary = try std.process.executablePathAlloc(io, allocator);
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    var child = try std.process.spawn(io, .{
        .argv = &.{ binary, "__smtp-send" },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    defer child.kill(io);
    var input_buffer: [512]u8 = undefined;
    var input = child.stdin.?.writerStreaming(io, &input_buffer);
    try input.interface.writeInt(u16, @intCast(payload.len), .big);
    try input.interface.writeAll(payload);
    try input.interface.flush();

    var output_buffer: [512]u8 = undefined;
    var output = child.stdout.?.readerStreaming(io, &output_buffer);
    const bytes = try output.interface.allocRemaining(allocator, .limited(max_response));
    const result = try child.wait(io);
    if (result != .exited or result.exited != 0) return error.SmtpWorkerFailed;
    return std.json.parseFromSliceLeaky(smtp.Result, allocator, bytes, .{});
}

fn readRequest(allocator: Allocator, io: Io) !smtp.Request {
    var input_buffer: [512]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &input_buffer);
    const length = try input.interface.takeInt(u16, .big);
    if (length == 0 or length > max_request) return error.SmtpRequestTooLarge;
    const bytes = try allocator.alloc(u8, length);
    try input.interface.readSliceAll(bytes);
    return std.json.parseFromSliceLeaky(smtp.Request, allocator, bytes, .{});
}

pub fn sendCommand(init: std.process.Init) u8 {
    _ = std.c.alarm(timeout_s + 2);
    const allocator = init.arena.allocator();
    const request = readRequest(allocator, init.io) catch return 1;
    const reply = smtp.send(allocator, init.io, request) catch return 1;
    const bytes = std.json.Stringify.valueAlloc(allocator, reply, .{}) catch return 1;
    if (bytes.len > max_response) return 1;
    Io.File.stdout().writeStreamingAll(init.io, bytes) catch return 1;
    return 0;
}

test {
    _ = @import("smtp_worker_test.zig");
}
