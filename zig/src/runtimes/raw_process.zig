const builtin = @import("builtin");
const std = @import("std");

const Io = std.Io;
const pid_t = std.posix.pid_t;

comptime {
    if (builtin.os.tag == .windows) @compileError("raw process groups are unsupported on Windows");
}

extern "c" fn harness_raw_waitid(pid: pid_t, exited: *c_int, error_number: *c_int) c_int;
extern "c" fn harness_raw_signal_group(pgid: pid_t, signal_number: c_int, error_number: *c_int) c_int;
extern "c" fn harness_raw_group_state(pgid: pid_t, leader: pid_t, error_number: *c_int) c_int;
extern "c" const harness_raw_error_permission_denied: c_int;

pub const Options = struct {
    argv: []const []const u8,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    stdout_limit: usize,
    truncate_stdout: bool = false,
    stderr_limit: usize,
    timeout: Io.Clock.Duration,
    stdin: ?Io.File = null,
    abort: ?*Io.Event = null,
    reader_gate: ?*ReaderGate = null,
};

pub const ReaderGate = struct {
    release: Io.Event = .unset,
    leader_exit: Io.Event = .unset,
};

pub const Failure = struct {
    cause: anyerror,
    cleanup_error: ?anyerror = null,
    survivor: ?*Command = null,
    leader_pid: ?pid_t = null,

    pub fn retryCleanup(failure: *Failure) ?anyerror {
        const command = failure.survivor orelse return null;
        if (command.state == .wait_consumed) {
            command.deinit();
            failure.survivor = null;
            return failure.cleanup_error;
        }
        const already_reaped = command.state == .reaped;
        const result = command.cleanup();
        if (command.state == .wait_consumed) {
            command.deinit();
            failure.survivor = null;
            failure.cleanup_error = result.cleanup_error;
        } else if (result.reaped or command.state == .reaped) {
            command.deinit();
            failure.survivor = null;
            failure.cleanup_error = if (already_reaped) failure.cleanup_error else result.cleanup_error;
        }
        return result.cleanup_error;
    }
};

pub const Outcome = union(enum) {
    completed: std.process.RunResult,
    failed: Failure,
};

const State = enum { allocated, owned, signaling_finished, reaped, wait_consumed };

const Capture = struct {
    bytes: []u8,
    limit: usize,
    used: usize = 0,
    failure: ?anyerror = null,
    eof: bool = false,
};

pub const Command = struct {
    gpa: std.mem.Allocator,
    io: Io,
    child: ?std.process.Child = null,
    pid: pid_t,
    pgid: pid_t,
    stdout: Capture,
    stderr: Capture,
    term: ?std.process.Child.Term = null,
    readers: Io.Group = .init,
    stdout_done: Io.Event = .unset,
    stderr_done: Io.Event = .unset,
    stop_readers: std.atomic.Value(bool) = .init(false),
    reader_gate: ?*ReaderGate = null,
    deadline: Io.Clock.Timestamp,
    state: State = .allocated,
    signal_attempts: usize = 0,
    test_wait_error_after_reap: bool = false,
    test_reader_retirement_gate: ?*Io.Event = null,
    test_reader_retirement_ready: ?*Io.Event = null,
    test_reader_data_ready: ?*Io.Event = null,
    test_reader_data_count: std.atomic.Value(u8) = .init(0),
    test_reader_retirement_count: std.atomic.Value(u8) = .init(0),
    test_reader_group_joined: ?*bool = null,
    test_reader_count_at_join: ?*u8 = null,
    test_reader_capture_complete: ?*bool = null,

    fn cleanup(command: *Command) CleanupResult {
        var result: CleanupResult = .{};
        const old_protection = command.io.swapCancelProtection(.blocked);
        defer _ = command.io.swapCancelProtection(old_protection);

        if (command.state == .reaped) {
            return .{ .reaped = true };
        }

        if (command.state == .owned) {
            if (builtin.os.tag == .linux) {
                command.signal(.TERM) catch |err| {
                    result.cleanup_error = err;
                };
                command.sleep(term_grace_ms) catch |err| {
                    result.cleanup_error = result.cleanup_error orelse err;
                };
                command.signal(.KILL) catch |err| {
                    result.cleanup_error = result.cleanup_error orelse err;
                };
            } else {
                const before = command.groupState();
                switch (before) {
                    .sole_zombie => {},
                    .has_other_members => {
                        command.signal(.TERM) catch |err| {
                            result.cleanup_error = err;
                        };
                        var elapsed: i64 = 0;
                        while (elapsed < term_grace_ms) : (elapsed += group_poll_ms) {
                            switch (command.groupState()) {
                                .sole_zombie => {
                                    result.clearPermissionDenied();
                                    break;
                                },
                                .has_other_members => command.sleep(group_poll_ms) catch |err| {
                                    result.cleanup_error = result.cleanup_error orelse err;
                                    break;
                                },
                                .failed => |err| {
                                    result.cleanup_error = result.cleanup_error orelse err;
                                    break;
                                },
                                .needs_signaling => unreachable,
                            }
                        }
                        switch (command.groupState()) {
                            .sole_zombie => result.clearPermissionDenied(),
                            .has_other_members => {
                                command.signal(.KILL) catch |err| {
                                    result.cleanup_error = result.cleanup_error orelse err;
                                };
                                var waited: i64 = 0;
                                while (waited < kill_wait_ms) : (waited += group_poll_ms) {
                                    switch (command.groupState()) {
                                        .sole_zombie => {
                                            result.clearPermissionDenied();
                                            break;
                                        },
                                        .has_other_members => command.sleep(group_poll_ms) catch |err| {
                                            result.cleanup_error = result.cleanup_error orelse err;
                                            break;
                                        },
                                        .failed => |err| {
                                            result.cleanup_error = result.cleanup_error orelse err;
                                            break;
                                        },
                                        .needs_signaling => unreachable,
                                    }
                                }
                            },
                            .failed => |err| result.cleanup_error = result.cleanup_error orelse err,
                            .needs_signaling => unreachable,
                        }
                    },
                    .failed => |err| {
                        result.cleanup_error = err;
                        command.signal(.TERM) catch |signal_err| {
                            result.cleanup_error = result.cleanup_error orelse signal_err;
                        };
                        command.signal(.KILL) catch |signal_err| {
                            result.cleanup_error = result.cleanup_error orelse signal_err;
                        };
                    },
                    .needs_signaling => unreachable,
                }
                switch (command.groupState()) {
                    .sole_zombie => result.clearPermissionDenied(),
                    .has_other_members => result.cleanup_error = result.cleanup_error orelse error.GroupSurvivedKill,
                    .failed => |err| result.cleanup_error = result.cleanup_error orelse err,
                    .needs_signaling => unreachable,
                }
            }
        }

        if (result.cleanup_error) |err| {
            command.stop_readers.store(true, .release);
            command.readers.cancel(command.io);
            return .{ .cleanup_error = err };
        }

        if (command.state == .owned) {
            if (!command.waitLeaderExit()) {
                command.stop_readers.store(true, .release);
                command.readers.cancel(command.io);
                command.readers.await(command.io) catch {};
                return .{ .cleanup_error = error.LeaderExitNotObserved };
            }
            if (!command.drainReaders()) result.cleanup_error = error.CaptureIncomplete;
            command.state = .signaling_finished;
            if (result.cleanup_error != null) {
                command.stop_readers.store(true, .release);
                command.readers.cancel(command.io);
            }
            command.term = command.waitChild() catch |err| {
                result.cleanup_error = err;
                const child = &(command.child orelse unreachable);
                command.state = if (child.id == null) .wait_consumed else .owned;
                command.readers.cancel(command.io);
                if (command.test_reader_group_joined) |joined| joined.* = true;
                if (command.test_reader_count_at_join) |count| count.* = command.test_reader_retirement_count.load(.acquire);
                if (command.test_reader_capture_complete) |complete| {
                    complete.* = command.stdout.eof and command.stderr.eof and
                        std.mem.eql(u8, command.stdout.bytes[0..command.stdout.used], "stdout") and
                        std.mem.eql(u8, command.stderr.bytes[0..command.stderr.used], "stderr");
                }
                return result;
            };
            command.state = .reaped;
            command.readers.await(command.io) catch |err| {
                result.cleanup_error = result.cleanup_error orelse err;
            };
            result.reaped = true;
            var waited: i64 = 0;
            while (waited < kill_wait_ms) : (waited += group_poll_ms) {
                var error_number: c_int = 0;
                const state = harness_raw_group_state(command.pgid, 0, &error_number);
                if (state == 0) break;
                if (state < 0) {
                    result.cleanup_error = if (error_number == harness_raw_error_permission_denied) error.PermissionDenied else error.GroupStateFailed;
                    break;
                }
                command.sleep(group_poll_ms) catch |err| {
                    result.cleanup_error = err;
                    break;
                };
            }
            if (waited >= kill_wait_ms and result.cleanup_error == null) result.cleanup_error = error.GroupSurvivedKill;
        }
        return result;
    }

    fn waitChild(command: *Command) !std.process.Child.Term {
        const child = &(command.child orelse unreachable);
        const term = try child.wait(command.io);
        if (command.test_wait_error_after_reap) {
            if (command.test_reader_retirement_ready) |ready| try ready.wait(command.io);
            command.test_wait_error_after_reap = false;
            return error.InjectedWaitErrorAfterReap;
        }
        return term;
    }

    fn waitLeaderExit(command: *Command) bool {
        const deadline = Io.Clock.Timestamp.now(command.io, .awake).addDuration(.{ .raw = .fromMilliseconds(kill_wait_ms), .clock = .awake });
        while (true) {
            var exited: c_int = 0;
            var error_number: c_int = 0;
            if (harness_raw_waitid(command.pid, &exited, &error_number) != 0) return false;
            if (exited != 0) return true;
            const now = Io.Clock.Timestamp.now(command.io, .awake);
            const remaining = deadline.raw.nanoseconds - now.raw.nanoseconds;
            if (remaining <= 0) return false;
            command.io.sleep(.fromNanoseconds(@min(remaining, @as(i96, group_poll_ms * std.time.ns_per_ms))), .awake) catch return false;
        }
    }

    fn drainReaders(command: *Command) bool {
        const deadline = Io.Clock.Timestamp.now(command.io, .awake).addDuration(.{ .raw = .fromMilliseconds(kill_wait_ms), .clock = .awake });
        while (!command.stdout_done.isSet() or !command.stderr_done.isSet()) {
            const now = Io.Clock.Timestamp.now(command.io, .awake);
            const remaining = deadline.raw.nanoseconds - now.raw.nanoseconds;
            if (remaining <= 0) return false;
            command.io.sleep(.fromNanoseconds(@min(remaining, @as(i96, group_poll_ms * std.time.ns_per_ms))), .awake) catch return false;
        }
        return (command.stdout.eof or command.stdout.failure != null) and (command.stderr.eof or command.stderr.failure != null);
    }

    fn groupState(command: *Command) GroupState {
        var error_number: c_int = 0;
        const state = harness_raw_group_state(command.pgid, command.pid, &error_number);
        if (state < 0) return .{ .failed = if (error_number == harness_raw_error_permission_denied) error.PermissionDenied else error.GroupStateFailed };
        if (state == 2) return .needs_signaling;
        if (state != 0) return .has_other_members;
        var exited: c_int = 0;
        error_number = 0;
        if (harness_raw_waitid(command.pid, &exited, &error_number) != 0) return .{ .failed = if (error_number == harness_raw_error_permission_denied) error.PermissionDenied else error.LeaderObservationFailed };
        return if (exited != 0) .sole_zombie else .has_other_members;
    }

    fn signal(command: *Command, sig: std.posix.SIG) !void {
        if (command.state != .owned) return error.SignalAfterReap;
        command.signal_attempts += 1;
        var error_number: c_int = 0;
        const signal_result = harness_raw_signal_group(command.pgid, @intCast(@backingInt(sig)), &error_number);
        if (signal_result > 0) return;
        if (signal_result < 0) {
            if (error_number == harness_raw_error_permission_denied) return error.PermissionDenied;
            return error.GroupSignalFailed;
        }
    }

    fn sleep(command: *Command, milliseconds: i64) Io.Cancelable!void {
        try command.io.sleep(.fromMilliseconds(milliseconds), .awake);
    }

    fn deinit(command: *Command) void {
        std.debug.assert(command.state == .reaped or command.state == .wait_consumed or command.state == .allocated);
        command.gpa.free(command.stdout.bytes);
        command.gpa.free(command.stderr.bytes);
        command.gpa.destroy(command);
    }
};

const GroupState = union(enum) { sole_zombie, has_other_members, needs_signaling, failed: anyerror };
const CleanupResult = struct {
    cleanup_error: ?anyerror = null,
    reaped: bool = false,

    fn clearPermissionDenied(result: *CleanupResult) void {
        if (result.cleanup_error) |err| {
            if (err == error.PermissionDenied) result.cleanup_error = null;
        }
    }
};

const group_poll_ms: i64 = 10;
const term_grace_ms: i64 = 100;
const kill_wait_ms: i64 = 2000;

pub fn run(gpa: std.mem.Allocator, io: Io, options: Options) Outcome {
    if (options.timeout.clock != .awake or options.timeout.raw.nanoseconds <= 0) return .{ .failed = .{ .cause = error.InvalidTimeout } };
    var stdin = options.stdin;
    var owned_stdin: ?Io.File = null;
    defer if (owned_stdin) |file| file.close(io);
    if (stdin) |file| {
        // dup2(fd, fd) leaves CLOEXEC set, and child setup can overwrite the stdio slots.
        if (file.handle <= std.posix.STDERR_FILENO) {
            var handle: std.posix.fd_t = undefined;
            while (true) {
                handle = std.c.fcntl(file.handle, std.c.F.DUPFD_CLOEXEC, @as(c_int, 3));
                switch (std.posix.errno(handle)) {
                    .SUCCESS => break,
                    .INTR => continue,
                    else => return .{ .failed = .{ .cause = error.StdinDuplicateFailed } },
                }
            }
            owned_stdin = .{ .handle = handle, .flags = file.flags };
            stdin = owned_stdin;
        }
    }
    const stdout_overflow_probe: usize = if (options.truncate_stdout) 0 else 1;
    const stdout_size = std.math.add(usize, options.stdout_limit, stdout_overflow_probe) catch return .{ .failed = .{ .cause = error.OutputLimitTooLarge } };
    const stderr_size = std.math.add(usize, options.stderr_limit, 1) catch return .{ .failed = .{ .cause = error.OutputLimitTooLarge } };
    const start = Io.Clock.Timestamp.now(io, .awake);
    const deadline_ns = std.math.add(i96, start.raw.nanoseconds, options.timeout.raw.nanoseconds) catch return .{ .failed = .{ .cause = error.InvalidTimeout } };
    const deadline = Io.Clock.Timestamp{ .raw = .fromNanoseconds(deadline_ns), .clock = .awake };
    const stdout_bytes = gpa.alloc(u8, stdout_size) catch return .{ .failed = .{ .cause = error.OutOfMemory } };
    const stderr_bytes = gpa.alloc(u8, stderr_size) catch {
        gpa.free(stdout_bytes);
        return .{ .failed = .{ .cause = error.OutOfMemory } };
    };
    const command = gpa.create(Command) catch {
        gpa.free(stdout_bytes);
        gpa.free(stderr_bytes);
        return .{ .failed = .{ .cause = error.OutOfMemory } };
    };
    command.* = .{
        .gpa = gpa,
        .io = io,
        .pid = 0,
        .pgid = 0,
        .stdout = .{ .bytes = stdout_bytes, .limit = options.stdout_limit },
        .stderr = .{ .bytes = stderr_bytes, .limit = options.stderr_limit },
        .deadline = deadline,
        .reader_gate = options.reader_gate,
    };

    var child = std.process.spawn(io, .{
        .argv = options.argv,
        .cwd = .{ .path = options.cwd },
        .environ_map = options.env,
        .stdin = if (stdin) |file| .{ .file = file } else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }) catch |err| {
        command.state = .allocated;
        command.deinit();
        return .{ .failed = .{ .cause = err } };
    };
    command.child = child;
    command.pid = child.id orelse {
        child.kill(io);
        command.state = .allocated;
        command.deinit();
        return .{ .failed = .{ .cause = error.MissingChildId } };
    };
    command.pgid = command.pid;
    command.state = .owned;

    command.readers.concurrent(io, stdoutPump, .{command}) catch |err| return fail(command, err);
    command.readers.concurrent(io, stderrPump, .{command}) catch |err| return fail(command, err);

    var cause: ?anyerror = null;
    var leader_exited = false;
    while (true) {
        if (options.abort) |abort| {
            if (abort.isSet()) {
                cause = error.Canceled;
                break;
            }
        }
        if (command.stdout_done.isSet() and command.stdout.failure != null) {
            cause = command.stdout.failure;
            break;
        }
        if (command.stderr_done.isSet() and command.stderr.failure != null) {
            cause = command.stderr.failure;
            break;
        }
        const now = Io.Clock.Timestamp.now(io, .awake);
        const remaining = command.deadline.raw.nanoseconds - now.raw.nanoseconds;
        if (remaining <= 0) {
            cause = error.Timeout;
            break;
        }
        var exited: c_int = 0;
        var error_number: c_int = 0;
        if (harness_raw_waitid(command.pid, &exited, &error_number) != 0) {
            cause = if (error_number == harness_raw_error_permission_denied) error.PermissionDenied else error.LeaderObservationFailed;
            break;
        }
        if (exited != 0) {
            leader_exited = true;
            if (command.reader_gate) |gate| gate.leader_exit.set(io);
            break;
        }
        const sleep_ns = @min(remaining, @as(i96, group_poll_ms * std.time.ns_per_ms));
        io.sleep(.fromNanoseconds(sleep_ns), .awake) catch |err| {
            cause = err;
            break;
        };
    }

    const cleanup_result = command.cleanup();
    if (cleanup_result.cleanup_error) |cleanup_error| return failureAfterCleanup(command, cause orelse error.CleanupFailed, cleanup_error, cleanup_result.reaped);
    if (command.state != .reaped) {
        return .{ .failed = .{ .cause = cause orelse error.CleanupFailed, .cleanup_error = error.ChildNotReaped, .survivor = command, .leader_pid = command.pid } };
    }
    if (cause == null) {
        if (command.stdout.failure) |err| cause = err;
        if (cause == null) {
            if (command.stderr.failure) |err| cause = err;
        }
    }
    if (cause) |err| {
        return failureAfterReap(command, err, null);
    }
    if (!leader_exited) {
        return failureAfterReap(command, error.LeaderNotObserved, null);
    }
    const child_term = command.term orelse {
        return failureAfterReap(command, error.MissingChildTerm, null);
    };
    const stdout = gpa.dupe(u8, command.stdout.bytes[0..command.stdout.used]) catch {
        return failureAfterReap(command, error.OutOfMemory, null);
    };
    const stderr = gpa.dupe(u8, command.stderr.bytes[0..command.stderr.used]) catch {
        gpa.free(stdout);
        return failureAfterReap(command, error.OutOfMemory, null);
    };
    command.deinit();
    return .{ .completed = .{ .term = child_term, .stdout = stdout, .stderr = stderr } };
}

fn fail(command: *Command, cause: anyerror) Outcome {
    const cleanup_result = command.cleanup();
    if (cleanup_result.cleanup_error) |cleanup_error| return failureAfterCleanup(command, cause, cleanup_error, cleanup_result.reaped);
    const reaped = cleanup_result.reaped or command.state == .reaped;
    const leader_pid = command.pid;
    if (reaped) command.deinit();
    return .{ .failed = .{
        .cause = cause,
        .cleanup_error = if (reaped) null else error.ChildNotReaped,
        .survivor = if (reaped) null else command,
        .leader_pid = leader_pid,
    } };
}

fn failureAfterCleanup(command: *Command, cause: anyerror, cleanup_error: anyerror, reaped: bool) Outcome {
    const consumed = reaped or command.state == .reaped or command.state == .wait_consumed;
    if (consumed) return failureAfterReap(command, cause, cleanup_error);
    return .{ .failed = .{ .cause = cause, .cleanup_error = cleanup_error, .survivor = command, .leader_pid = command.pid } };
}

fn failureAfterReap(command: *Command, cause: anyerror, cleanup_error: ?anyerror) Outcome {
    const leader_pid = command.pid;
    command.deinit();
    return .{ .failed = .{ .cause = cause, .cleanup_error = cleanup_error, .survivor = null, .leader_pid = leader_pid } };
}

fn stdoutPump(command: *Command) Io.Cancelable!void {
    if (command.reader_gate) |gate| gate.release.wait(command.io) catch |err| {
        command.stdout_done.set(command.io);
        return err;
    };
    pump(command, &command.stdout, command.child.?.stdout.?) catch |err| {
        if (err != error.Canceled) command.stdout.failure = err;
    };
    readerFinished(command, &command.stdout_done) catch |err| switch (err) {
        error.Canceled => {},
    };
}

fn stderrPump(command: *Command) Io.Cancelable!void {
    pump(command, &command.stderr, command.child.?.stderr.?) catch |err| {
        if (err != error.Canceled) command.stderr.failure = err;
    };
    readerFinished(command, &command.stderr_done) catch |err| switch (err) {
        error.Canceled => {},
    };
}

fn readerFinished(command: *Command, done: *Io.Event) Io.Cancelable!void {
    done.set(command.io);
    if (command.test_wait_error_after_reap) {
        if (command.test_reader_retirement_gate) |gate| {
            const previous = command.test_reader_retirement_count.fetchAdd(1, .acq_rel);
            if (previous == 1) {
                if (command.test_reader_retirement_ready) |ready| ready.set(command.io);
            }
            try gate.wait(command.io);
        }
    }
}

fn pump(command: *Command, capture: *Capture, file: Io.File) anyerror!void {
    var read_buffer: [8192]u8 = undefined;
    var reader = file.reader(command.io, &read_buffer);
    while (true) {
        const bytes = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => {
                capture.eof = true;
                return;
            },
            else => return err,
        };
        if (bytes.len == 0) {
            capture.eof = true;
            return;
        }
        const available = capture.bytes.len - capture.used;
        const amount = @min(available, bytes.len);
        const first_bytes = capture.used == 0 and amount != 0;
        @memcpy(capture.bytes[capture.used..][0..amount], bytes[0..amount]);
        capture.used += amount;
        if (first_bytes) {
            const previous = command.test_reader_data_count.fetchAdd(1, .acq_rel);
            if (previous == 1) {
                if (command.test_reader_data_ready) |ready| ready.set(command.io);
            }
        }
        reader.interface.toss(bytes.len);
        if (capture.used > capture.limit) {
            capture.failure = if (capture.bytes.ptr == command.stdout.bytes.ptr) error.StdoutTooLong else error.StderrTooLong;
            return;
        }
    }
}

test "raw process: passes borrowed fd zero through exec" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    const marker = "HARNESS_RAW_PROCESS_CLOSED_STDIN_TEST";
    const payload = "descriptor zero reached the child";
    if (std.c.getenv(marker) != null) {
        try tmp.dir.writeFile(io, .{ .sub_path = "stdin", .data = payload });
        const runner_stdin = Io.File.stdin();
        const backup_handle = std.c.fcntl(runner_stdin.handle, std.c.F.DUPFD_CLOEXEC, @as(c_int, 3));
        if (backup_handle < 0) return error.TestStdinBackupFailed;
        const backup = Io.File{ .handle = backup_handle, .flags = runner_stdin.flags };
        defer backup.close(io);
        defer if (std.c.dup2(backup.handle, runner_stdin.handle) < 0) {
            std.process.exit(1);
        };
        runner_stdin.close(io);
        const input = try tmp.dir.openFile(io, "stdin", .{});
        defer input.close(io);
        try std.testing.expectEqual(std.posix.STDIN_FILENO, input.handle);
        try std.testing.expectEqual(@as(c_int, std.posix.FD_CLOEXEC), std.c.fcntl(input.handle, std.c.F.GETFD));
        const outcome = run(allocator, io, .{
            .argv = &.{"/bin/cat"},
            .cwd = "/",
            .env = &env,
            .stdin = input,
            .stdout_limit = payload.len,
            .stderr_limit = 512,
            .timeout = .{ .raw = .fromSeconds(2), .clock = .awake },
        });
        switch (outcome) {
            .completed => |child| {
                defer allocator.free(child.stdout);
                defer allocator.free(child.stderr);
                try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, child.term);
                try std.testing.expectEqualStrings(payload, child.stdout);
            },
            .failed => |failure| return failure.cause,
        }
        try std.testing.expectEqual(@as(c_int, std.posix.FD_CLOEXEC), std.c.fcntl(input.handle, std.c.F.GETFD));
        try Io.File.stdout().writeStreamingAll(io, payload);
        return;
    }

    // Run only this test in a disposable copy of the test runner before closing fd zero.
    const index = for (builtin.test_functions, 0..) |test_function, index| {
        if (std.mem.endsWith(u8, test_function.name, "raw process: passes borrowed fd zero through exec")) break index;
    } else return error.MissingTestEntrypoint;
    {
        const input = try tmp.dir.createFile(io, "request", .{});
        defer input.close(io);
        var buffer: [64]u8 = undefined;
        var writer = input.writerStreaming(io, &buffer);
        const client = std.zig.Client{ .in = Io.Reader.ending, .out = &writer.interface };
        try client.serveRunTest(@intCast(index));
        try client.serveBodylessMessage(.exit);
    }
    const input = try tmp.dir.openFile(io, "request", .{});
    defer input.close(io);
    const executable = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(executable);
    try env.put(marker, "1");
    switch (run(allocator, io, .{
        .argv = &.{ executable, "--listen=-" },
        .cwd = ".",
        .env = &env,
        .stdin = input,
        .stdout_limit = 1024,
        .stderr_limit = 4096,
        .timeout = .{ .raw = .fromSeconds(5), .clock = .awake },
    })) {
        .completed => |child| {
            defer allocator.free(child.stdout);
            defer allocator.free(child.stderr);
            try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, child.term);
            try std.testing.expectEqualStrings("", child.stderr);
            try std.testing.expect(std.mem.find(u8, child.stdout, payload) != null);
        },
        .failed => |failure| return failure.cause,
    }
}

test "raw process: captures exact binary bytes without line framing" {
    const testing = std.testing;
    const outcome = runShell("printf '\\000a\\r\\nb'", 5, 4, .fromSeconds(2), null);
    switch (outcome) {
        .completed => |result| {
            defer testing.allocator.free(result.stdout);
            defer testing.allocator.free(result.stderr);
            try testing.expectEqualSlices(u8, &.{ 0, 'a', '\r', '\n', 'b' }, result.stdout);
            try testing.expectEqual(@as(usize, 0), result.stderr.len);
        },
        .failed => |failure| return failure.cause,
    }
}

test "raw process: rejects one byte beyond each stream limit" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base: [Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &base);
    const pid_path = try std.fmt.allocPrint(allocator, "{s}/descendant.pid", .{base[0..base_len]});
    defer allocator.free(pid_path);
    const stdout_script = try std.fmt.allocPrint(allocator, "sleep 30 >/dev/null 2>&1 & echo $! > '{s}'; printf abc", .{pid_path});
    defer allocator.free(stdout_script);
    try expectFailure(runShell(stdout_script, 2, 2, .fromSeconds(2), null), error.StdoutTooLong);
    try expectPidFileGone(tmp.dir, "descendant.pid");
    try tmp.dir.deleteFile(std.testing.io, "descendant.pid");
    const stderr_script = try std.fmt.allocPrint(allocator, "sleep 30 >/dev/null 2>&1 & echo $! > '{s}'; printf abc >&2", .{pid_path});
    defer allocator.free(stderr_script);
    try expectFailure(runShell(stderr_script, 2, 2, .fromSeconds(2), null), error.StderrTooLong);
    try expectPidFileGone(tmp.dir, "descendant.pid");
}

test "raw process: bounded stdout prefix drains excess and preserves exit status" {
    const allocator = std.testing.allocator;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    const outcome = run(allocator, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "printf abc; /bin/dd if=/dev/zero bs=16384 count=16 2>/dev/null; printf done >&2; exit 7" },
        .cwd = "/",
        .env = &env,
        .stdout_limit = 2,
        .truncate_stdout = true,
        .stderr_limit = 4,
        .timeout = .{ .raw = .fromSeconds(2), .clock = .awake },
    });
    switch (outcome) {
        .completed => |result| {
            defer allocator.free(result.stdout);
            defer allocator.free(result.stderr);
            try std.testing.expectEqualStrings("ab", result.stdout);
            try std.testing.expectEqualStrings("done", result.stderr);
            try std.testing.expectEqual(std.process.Child.Term{ .exited = 7 }, result.term);
        },
        .failed => |failure| return failure.cause,
    }
}

test "raw process: natural exit drains delayed stdout through the overflow byte" {
    var gate: ReaderGate = .{};
    var release: Io.Group = .init;
    try release.concurrent(std.testing.io, releaseReader, .{ &gate, std.testing.io });
    try expectFailure(runShellWithGate("printf abc", 2, 2, .fromSeconds(2), null, &gate), error.StdoutTooLong);
    try release.await(std.testing.io);
}

test "raw process: preserves nonzero exit terms" {
    const testing = std.testing;
    const outcome = runShell("printf ok; exit 7", 2, 2, .fromSeconds(2), null);
    switch (outcome) {
        .completed => |result| {
            defer testing.allocator.free(result.stdout);
            defer testing.allocator.free(result.stderr);
            try testing.expectEqual(@as(u8, 7), result.term.exited);
            try testing.expectEqualStrings("ok", result.stdout);
        },
        .failed => |failure| return failure.cause,
    }
}

test "raw process: one absolute deadline covers sustained dual stream output" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base: [Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &base);
    const pid_path = try std.fmt.allocPrint(allocator, "{s}/descendant.pid", .{base[0..base_len]});
    defer allocator.free(pid_path);
    const script = try std.fmt.allocPrint(allocator, "sleep 30 >/dev/null 2>&1 & echo $! > '{s}'; while :; do printf x; printf y >&2; sleep 0.01; done", .{pid_path});
    defer allocator.free(script);
    try expectFailure(runShell(script, 4096, 4096, .fromMilliseconds(120), null), error.Timeout);
    try expectPidFileGone(tmp.dir, "descendant.pid");
}

test "raw process: abort cancels the owned process group" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base: [Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &base);
    const pid_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/descendant.pid", .{base[0..base_len]});
    defer std.testing.allocator.free(pid_path);
    const script = try std.fmt.allocPrint(std.testing.allocator, "sleep 30 >/dev/null 2>&1 & echo $! > '{s}'; sleep 30", .{pid_path});
    defer std.testing.allocator.free(script);
    var abort: Io.Event = .unset;
    var setter: Io.Group = .init;
    try setter.concurrent(std.testing.io, abortAfterPidFile, .{ &abort, tmp.dir, std.testing.io });
    try expectFailure(runShell(script, 128, 128, .fromSeconds(3), &abort), error.Canceled);
    try setter.await(std.testing.io);
    try expectPidFileGone(tmp.dir, "descendant.pid");
}

test "raw process: closed pipes do not hide a live leader" {
    try expectFailure(runShell("exec >/dev/null 2>&1; sleep 30", 128, 128, .fromMilliseconds(100), null), error.Timeout);
}

test "raw process: natural leader exit kills a descendant holding its pipes" {
    const output = try runShellOutput("sleep 30 & printf '%s\\n' \"$!\"; exit 0", 64, 64, .fromSeconds(3));
    defer std.testing.allocator.free(output.stderr);
    try expectPidGone(output.stdout);
}

test "raw process: natural leader exit kills a silent descendant" {
    const output = try runShellOutput("sleep 30 >/dev/null 2>&1 & printf '%s\\n' \"$!\"; exit 0", 64, 64, .fromSeconds(3));
    defer std.testing.allocator.free(output.stderr);
    try expectPidGone(output.stdout);
}

test "raw process: final group kill ends a silent TERM-ignoring descendant" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base: [Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &base);
    const ready_path = try std.fmt.allocPrint(allocator, "{s}/term-ready", .{base[0..base_len]});
    defer allocator.free(ready_path);
    const script = try std.fmt.allocPrint(allocator, "(trap '' TERM; : > '{s}'; exec sleep 30) >/dev/null 2>&1 & while [ ! -f '{s}' ]; do sleep 0.01; done; printf '%s\\n' \"$!\"; exit 0", .{ ready_path, ready_path });
    defer allocator.free(script);
    const output = try runShellOutput(script, 64, 64, .fromSeconds(4));
    defer std.testing.allocator.free(output.stderr);
    try expectPidGone(output.stdout);
}

test "raw process: group signals are rejected after reap" {
    const io = std.testing.io;
    var command = Command{
        .gpa = std.testing.allocator,
        .io = io,
        .pid = 1,
        .pgid = 1,
        .stdout = .{ .bytes = &.{}, .limit = 0 },
        .stderr = .{ .bytes = &.{}, .limit = 0 },
        .deadline = Io.Clock.Timestamp.now(io, .awake),
        .state = .reaped,
    };
    try std.testing.expectError(error.SignalAfterReap, command.signal(.KILL));
    try std.testing.expectEqual(@as(usize, 0), command.signal_attempts);
}

test "raw process: retry drops child owner after wait consumes it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    env.put("PATH", "/usr/bin:/bin") catch return error.OutOfMemory;
    const stdout = try allocator.alloc(u8, 16);
    var command_owns_stdout = false;
    errdefer if (!command_owns_stdout) allocator.free(stdout);
    const stderr = try allocator.alloc(u8, 16);
    var command_owns_stderr = false;
    errdefer if (!command_owns_stderr) allocator.free(stderr);
    const command = try allocator.create(Command);
    var command_owns_allocations = false;
    errdefer if (!command_owns_allocations) allocator.destroy(command);
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "printf stdout; printf stderr >&2; exec sleep 30" },
        .cwd = .{ .path = "/" },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    var command_owns_child = false;
    errdefer if (!command_owns_child) child.kill(io);
    const child_pid = child.id orelse return error.MissingChildId;
    command.* = .{
        .gpa = allocator,
        .io = io,
        .child = child,
        .pid = child_pid,
        .pgid = child_pid,
        .stdout = .{ .bytes = stdout, .limit = 15 },
        .stderr = .{ .bytes = stderr, .limit = 15 },
        .deadline = Io.Clock.Timestamp.now(io, .awake),
        .state = .owned,
    };
    command_owns_stdout = true;
    command_owns_stderr = true;
    command_owns_allocations = true;
    command_owns_child = true;
    var retirement_gate: Io.Event = .unset;
    var retirement_ready: Io.Event = .unset;
    var data_ready: Io.Event = .unset;
    var group_joined = false;
    var joined_reader_count: u8 = 0;
    var captures_complete = false;
    command.test_reader_retirement_gate = &retirement_gate;
    command.test_reader_retirement_ready = &retirement_ready;
    command.test_reader_data_ready = &data_ready;
    command.test_reader_group_joined = &group_joined;
    command.test_reader_count_at_join = &joined_reader_count;
    command.test_reader_capture_complete = &captures_complete;
    var failure = Failure{ .cause = error.Timeout, .survivor = command, .leader_pid = command.pid };
    var owner_active = true;
    errdefer {
        if (owner_active) _ = failure.retryCleanup();
    }
    try command.readers.concurrent(io, stdoutPump, .{command});
    try command.readers.concurrent(io, stderrPump, .{command});
    try data_ready.wait(io);
    command.test_wait_error_after_reap = true;
    const retry_error = failure.retryCleanup() orelse return error.ExpectedWaitFailure;
    owner_active = false;
    try std.testing.expect(retry_error == error.InjectedWaitErrorAfterReap);
    try std.testing.expect(failure.survivor == null);
    try std.testing.expect(failure.cleanup_error.? == error.InjectedWaitErrorAfterReap);
    try std.testing.expect(group_joined);
    try std.testing.expectEqual(@as(u8, 2), joined_reader_count);
    try std.testing.expect(captures_complete);
    try std.testing.expect(failure.retryCleanup() == null);
}

test "raw process: post-reap cleanup failure consumes the command owner" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const stdout = try allocator.alloc(u8, 1);
    errdefer allocator.free(stdout);
    const stderr = try allocator.alloc(u8, 1);
    errdefer allocator.free(stderr);
    const command = try allocator.create(Command);
    errdefer allocator.destroy(command);
    command.* = .{
        .gpa = allocator,
        .io = io,
        .pid = 42,
        .pgid = 42,
        .stdout = .{ .bytes = stdout, .limit = 0 },
        .stderr = .{ .bytes = stderr, .limit = 0 },
        .deadline = Io.Clock.Timestamp.now(io, .awake),
        .state = .reaped,
    };
    const outcome = failureAfterCleanup(command, error.Timeout, error.GroupStateFailed, true);
    switch (outcome) {
        .completed => return error.ExpectedFailure,
        .failed => |failure| {
            try std.testing.expect(failure.cause == error.Timeout);
            try std.testing.expect(failure.cleanup_error.? == error.GroupStateFailed);
            try std.testing.expect(failure.survivor == null);
            try std.testing.expectEqual(@as(?pid_t, 42), failure.leader_pid);
        },
    }
}

fn runShell(script: []const u8, stdout_limit: usize, stderr_limit: usize, timeout: Io.Duration, abort: ?*Io.Event) Outcome {
    return runShellWithGate(script, stdout_limit, stderr_limit, timeout, abort, null);
}

fn runShellWithGate(script: []const u8, stdout_limit: usize, stderr_limit: usize, timeout: Io.Duration, abort: ?*Io.Event, reader_gate: ?*ReaderGate) Outcome {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    env.put("PATH", "/usr/bin:/bin") catch return .{ .failed = .{ .cause = error.OutOfMemory } };
    return run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", script },
        .cwd = "/",
        .env = &env,
        .stdout_limit = stdout_limit,
        .stderr_limit = stderr_limit,
        .timeout = .{ .raw = timeout, .clock = .awake },
        .abort = abort,
        .reader_gate = reader_gate,
    });
}

fn releaseReader(gate: *ReaderGate, io: Io) Io.Cancelable!void {
    try gate.leader_exit.wait(io);
    gate.release.set(io);
}

fn runShellOutput(script: []const u8, stdout_limit: usize, stderr_limit: usize, timeout: Io.Duration) !std.process.RunResult {
    return switch (runShell(script, stdout_limit, stderr_limit, timeout, null)) {
        .completed => |result| result,
        .failed => |failure| {
            var owned_failure = failure;
            if (owned_failure.survivor != null) _ = owned_failure.retryCleanup();
            return owned_failure.cleanup_error orelse owned_failure.cause;
        },
    };
}

fn expectFailure(outcome: Outcome, expected: anyerror) !void {
    switch (outcome) {
        .completed => |result| {
            std.testing.allocator.free(result.stdout);
            std.testing.allocator.free(result.stderr);
            return error.ExpectedFailure;
        },
        .failed => |failure| {
            try std.testing.expect(failure.cause == expected);
            var owned_failure = failure;
            if (owned_failure.survivor != null) {
                if (owned_failure.retryCleanup()) |err| return err;
                return error.UnexpectedSurvivor;
            }
            try std.testing.expect(failure.cleanup_error == null);
            if (failure.leader_pid) |pid| try expectPidGoneValue(pid);
        },
    }
}

fn expectPidGoneValue(pid: pid_t) !void {
    var attempts: usize = 0;
    while (pidExists(pid) and attempts < 200) : (attempts += 1) try std.testing.io.sleep(.fromMilliseconds(10), .awake);
    try std.testing.expect(!pidExists(pid));
}

fn expectPidGone(output: []u8) !void {
    defer std.testing.allocator.free(output);
    const pid = try std.fmt.parseInt(pid_t, std.mem.trim(u8, output, "\n"), 10);
    var attempts: usize = 0;
    while (pidExists(pid) and attempts < 200) : (attempts += 1) try std.testing.io.sleep(.fromMilliseconds(10), .awake);
    try std.testing.expect(!pidExists(pid));
}

fn pidExists(pid: pid_t) bool {
    std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| return err != error.ProcessNotFound;
    return true;
}

fn abortAfterPidFile(abort: *Io.Event, dir: Io.Dir, io: Io) Io.Cancelable!void {
    for (0..600) |_| {
        const file = dir.openFile(io, "descendant.pid", .{}) catch |err| switch (err) {
            error.FileNotFound => {
                try io.sleep(.fromMilliseconds(5), .awake);
                continue;
            },
            else => std.debug.panic("opening descendant PID marker failed: {s}", .{@errorName(err)}),
        };
        file.close(io);
        abort.set(io);
        return;
    }
    std.debug.panic("descendant PID marker was not created", .{});
}

fn expectPidFileGone(dir: Io.Dir, path: []const u8) !void {
    const bytes = try dir.readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(32));
    defer std.testing.allocator.free(bytes);
    const pid = try std.fmt.parseInt(pid_t, std.mem.trim(u8, bytes, "\n"), 10);
    try expectPidGoneValue(pid);
}
