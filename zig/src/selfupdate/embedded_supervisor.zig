const std = @import("std");
const builtin = @import("builtin");
const config = @import("../config.zig");
const boot = @import("../http/boot.zig");
const server = @import("../http/server.zig");
const agents = @import("../agents/routes.zig");
const health = @import("../health.zig");
const build_options = @import("build_options");
const roles = @import("embedded_roles.zig");
const source_module = @import("embedded_source.zig");
const request_run = @import("request_run.zig");
const transport_module = @import("update_transport.zig");
const startup = @import("control_startup.zig");
extern "c" fn recv(c_int, [*]u8, usize, c_int) isize;
extern "c" fn getpgid(std.posix.pid_t) std.posix.pid_t;
extern "c" fn setpgid(std.posix.pid_t, std.posix.pid_t) c_int;

pub const Mode = transport_module.Mode;

pub fn parseMode(arguments: []const []const u8) !Mode {
    if (arguments.len != 1) return error.InvalidArguments;
    if (std.mem.eql(u8, arguments[0], "serve")) return .initial_previous;
    if (std.mem.eql(u8, arguments[0], "coordinator")) return .coordinator;
    if (std.mem.eql(u8, arguments[0], "standby")) return .gated_standby;
    return error.InvalidArguments;
}

pub fn command(init: std.process.Init, arguments: []const []const u8) u8 {
    const mode = parseMode(arguments) catch {
        std.debug.print("harness: invalid embedded-update arguments\n", .{});
        return 2;
    };
    run(init, mode) catch |err| {
        std.debug.print("harness: private embedded update failed: {t}\n", .{err});
        return 1;
    };
    return 0;
}

pub const ControlConfig = struct {
    socket: []const u8,
    epoch: []const u8,
    generation: u64,
    parent: std.posix.pid_t,

    pub fn fromEnvironment(env: *const std.process.Environ.Map, actual_parent: std.posix.pid_t) !ControlConfig {
        const parent_text = env.get("HARNESS_EMBEDDED_PARENT_PID") orelse return error.IncompleteEmbeddedControl;
        const parent_number = try decimal(parent_text);
        const parent = std.math.cast(std.posix.pid_t, parent_number) orelse return error.InvalidEmbeddedControlParent;
        if (parent <= 1 or parent != actual_parent) return error.InvalidEmbeddedControlParent;
        const socket = env.get("HARNESS_EMBEDDED_CONTROL_SOCKET") orelse return error.IncompleteEmbeddedControl;
        const epoch = env.get("HARNESS_EMBEDDED_CONTROL_EPOCH") orelse return error.IncompleteEmbeddedControl;
        const generation_text = env.get("HARNESS_EMBEDDED_CONTROL_GENERATION") orelse return error.IncompleteEmbeddedControl;
        if (socket.len == 0 or socket.len >= 104 or socket[0] != '/' or std.mem.indexOfScalar(u8, socket, 0) != null or !std.unicode.utf8ValidateSlice(socket)) return error.InvalidPath;
        try startup.validateEpoch(epoch);
        const generation = try decimal(generation_text);
        return .{ .socket = socket, .epoch = epoch, .generation = generation, .parent = parent };
    }

    fn decimal(text: []const u8) !u64 {
        if (text.len == 0) return error.InvalidGeneration;
        for (text) |digit| if (!std.ascii.isDigit(digit)) return error.InvalidGeneration;
        const number = std.fmt.parseInt(u64, text, 10) catch return error.InvalidGeneration;
        if (number == 0 or number > startup.max_integer) return error.InvalidGeneration;
        return number;
    }
};

const Serving = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    home_path: []const u8,
    home: ?*boot.Home,
    options: server.Options,
    out: *std.Io.Writer,
    bound: std.Io.Event = .unset,
    acknowledged: std.Io.Event = .unset,
    finished: std.Io.Event = .unset,
    stop_signal: std.atomic.Value(bool) = .init(false),
    port: u16 = 0,
    failure: ?anyerror = null,
    future: ?std.Io.Future(void) = null,
    activate_ack_written: bool = false,
    readiness_sent: bool = false,

    fn create(gpa: std.mem.Allocator, io: std.Io, home_path: []const u8, home: *boot.Home, options: server.Options, out: *std.Io.Writer) !*Serving {
        const serving = try gpa.create(Serving);
        errdefer gpa.destroy(serving);
        serving.* = .{ .gpa = gpa, .io = io, .home_path = home_path, .home = home, .options = options, .out = out };
        serving.future = try io.concurrent(serve, .{serving});
        return serving;
    }

    fn onBound(ctx: *anyopaque, port: u16) !void {
        const serving: *Serving = @ptrCast(@alignCast(ctx));
        serving.port = port;
        serving.bound.set(serving.io);
        try serving.acknowledged.wait(serving.io);
        if (serving.stop_signal.load(.acquire)) return error.Canceled;
    }

    fn serve(serving: *Serving) void {
        serving.serveInner() catch |err| {
            serving.failure = err;
        };
        serving.finished.set(serving.io);
    }

    fn serveInner(serving: *Serving) !void {
        const environment = serving.options.env orelse return error.MissingEnvironment;
        const agent_context = try agents.Ctx.create(serving.gpa, serving.io, serving.home_path, environment);
        defer agent_context.destroy();
        var options = serving.options;
        options.agents = agent_context;
        options.on_bound = .{ .ctx = serving, .call = onBound };
        options.stop_signal = &serving.stop_signal;
        try boot.serveActivatedHome(serving.gpa, serving.io, serving.home_path, serving.home.?, options, serving.out);
    }

    fn join(serving: *Serving) void {
        serving.stop_signal.store(true, .release);
        serving.acknowledged.set(serving.io);
        const protection = serving.io.swapCancelProtection(.blocked);
        defer _ = serving.io.swapCancelProtection(protection);
        const deadline = now(serving.io) + 10 * std.time.ns_per_s;
        while (!serving.finished.isSet()) {
            if (now(serving.io) >= deadline) failStop(error.ServingJoinUnconfirmed);
            serving.io.sleep(.fromMilliseconds(2), .awake) catch failStop(error.ServingJoinUnconfirmed);
        }
        if (serving.future) |*future| future.await(serving.io);
        serving.future = null;
    }

    fn destroy(serving: *Serving) void {
        serving.join();
        serving.gpa.destroy(serving);
    }

    fn closeChecked(serving: *Serving, mailbox: *request_run.Mailbox) !void {
        serving.join();
        if (mailbox.busy(serving.io)) return error.OwnershipUnresolved;
        if (serving.home) |home| {
            var closed = try home.closeDatabaseRetainingLock();
            serving.home = null;
            closed.close();
        }
    }
};

pub fn run(init: std.process.Init, mode: Mode) !void {
    if (builtin.os.tag != .macos) return error.UnsupportedPlatform;
    const control = try ControlConfig.fromEnvironment(init.environ_map, std.posix.getppid());
    const settings = try config.load(init.gpa, init.environ_map);
    defer settings.deinit(init.gpa);
    try ownProcessGroup();
    var transport = try transport_module.connect(init.io, init.gpa, control.socket, control.epoch, control.generation, mode);
    defer transport.deinit();
    if (transport.connection.parent != control.parent) return error.InvalidEmbeddedControlParent;
    const commit = if (build_options.running_commit.len == 0) null else build_options.running_commit;
    try transport.begin(health.version, commit);
    try negotiate(init.io, &transport, .hello);
    const directory = try std.Io.Dir.openDirAbsolute(init.io, settings.home, .{});
    defer directory.close(init.io);
    const canonical = try directory.realPathFileAlloc(init.io, ".", init.gpa);
    defer init.gpa.free(canonical);
    var mailbox: request_run.Mailbox = .{};
    if (mode == .initial_previous) return runInitial(init, &transport, settings, canonical, &mailbox);
    const handler = try roles.Handler.create(init.gpa, init.io, &transport, canonical, health.version, build_options.running_commit);
    defer handler.destroy() catch |err| failStop(err);
    try transport.capabilities();
    try negotiate(init.io, &transport, .capable);
    var out_buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &out_buffer);
    var serving: ?*Serving = null;
    var orderly_exit = false;
    defer if (serving) |current| {
        if (!orderly_exit) failStop(error.OwnershipUnresolved);
        const active_home = current.home;
        current.closeChecked(&mailbox) catch |err| failStop(err);
        if (handler.active_home == active_home) handler.active_home = null;
        current.destroy();
    };
    var deadline = now(init.io) + 5 * std.time.ns_per_s;
    while (true) {
        if (serving) |current| {
            if (current.finished.isSet()) return current.failure orelse error.ServingStopped;
            if (current.bound.isSet() and current.activate_ack_written and !current.readiness_sent) {
                try transport.activeReady(current.port, &current.home.?.health.instance_id, health.version, commit);
                current.readiness_sent = true;
            }
        }
        const timestamp = now(init.io);
        if (!transport.expect_eof and transport.session.host.pending == null and transport.session.child.pending == null and transport.outgoing.queued_bytes == 0) deadline = timestamp + 5 * std.time.ns_per_s;
        const event = try transport.pump(timestamp, deadline, serving == null and server.stopRequested());
        switch (event) {
            .idle => try init.io.sleep(.fromMilliseconds(2), .awake),
            .drained => return,
            .received, .written => |value| {
                var parsed = value;
                defer parsed.deinit();
                deadline = now(init.io) + 5 * std.time.ns_per_s;
                if (event == .received and parsed.envelope.op == .LOCK_TRANSFER) {
                    try transport.authenticateEffect(parsed.envelope);
                    if (serving) |current| {
                        current.join();
                        const home = current.home orelse return error.HomeConsumed;
                        handler.closed = try home.closeDatabaseRetainingLock();
                        handler.active_home = null;
                        current.home = null;
                        current.destroy();
                        serving = null;
                    }
                }
                const action = if (event == .received) try handler.received(parsed.envelope) else try handler.written(parsed.envelope);
                switch (action) {
                    .none => {},
                    .activated => |home| {
                        if (serving != null) return error.ServingAlreadyActive;
                        serving = try Serving.create(init.gpa, init.io, canonical, home, .{
                            .env = init.environ_map,
                            .host = settings.host,
                            .port = settings.port,
                            .origin = settings.origin,
                            .trust_proxy = settings.trust_proxy,
                            .embedded_parent_pid = settings.embedded_parent_pid,
                            .ui_dist = init.environ_map.get("HARNESS_UI_DIST"),
                            .embedded_updates = &mailbox,
                        }, &stdout.interface);
                    },
                    .retired => |home| {
                        if (serving == null or serving.?.home != home) return error.ServingOwnershipMismatch;
                        orderly_exit = true;
                        return runPrevious(init, &transport, canonical, &mailbox, &serving, true);
                    },
                    .discarded => if (serving != null or !transport.discard_drain) return error.ServingOwnershipMismatch,
                    .drained, .cleaned => {
                        if (serving != null) return error.ServingOwnershipMismatch;
                        return;
                    },
                }
                if (serving) |current| {
                    if (event == .written and parsed.envelope.op == .ACTIVATE_ACK) current.activate_ack_written = true;
                    if (event == .received and parsed.envelope.op == .ACTIVE_READY_ACK and handler.active_ready) current.acknowledged.set(init.io);
                }
            },
        }
    }
}

fn runInitial(init: std.process.Init, transport: *transport_module.Transport, settings: config.Config, home_path: []const u8, mailbox: *request_run.Mailbox) !void {
    var held: @import("../db/lock.zig").Held = .{};
    const home = try boot.Home.open(init.gpa, init.io, home_path, &held);
    var borrowed_home: ?*boot.Home = home;
    defer if (borrowed_home) |remaining| {
        var closed = remaining.closeDatabaseRetainingLock() catch |err| failStop(err);
        closed.close();
    };
    try @import("recovery.zig").recover(&home.app, home_path);
    var out_buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &out_buffer);
    var serving: ?*Serving = try Serving.create(init.gpa, init.io, home_path, home, .{
        .env = init.environ_map,
        .host = settings.host,
        .port = settings.port,
        .origin = settings.origin,
        .trust_proxy = settings.trust_proxy,
        .embedded_parent_pid = settings.embedded_parent_pid,
        .ui_dist = init.environ_map.get("HARNESS_UI_DIST"),
        .embedded_updates = mailbox,
    }, &stdout.interface);
    borrowed_home = null;
    defer if (serving) |current| {
        current.closeChecked(mailbox) catch |err| failStop(err);
        current.destroy();
    };
    return runPrevious(init, transport, home_path, mailbox, &serving, false);
}

fn runPrevious(init: std.process.Init, transport: *transport_module.Transport, home_path: []const u8, mailbox: *request_run.Mailbox, serving: *?*Serving, already_ready: bool) !void {
    var source: ?*source_module.Handler = null;
    defer {
        if (source) |handler| handler.destroy() catch |err| failStop(err);
        if (mailbox.busy(init.io)) failStop(error.OwnershipUnresolved);
    }
    if (already_ready) {
        const current = serving.* orelse return error.ServingOwnershipMismatch;
        source = try source_module.Handler.create(init.gpa, init.io, current.home.?, transport, mailbox, home_path, health.version, build_options.running_commit, current.port);
    }
    const commit = if (build_options.running_commit.len == 0) null else build_options.running_commit;
    var deadline = now(init.io) + 5 * std.time.ns_per_s;
    while (true) {
        if (source) |handler| _ = try handler.tick();
        if (serving.*) |current| {
            if (current.finished.isSet()) return current.failure orelse error.ServingStopped;
            if (current.bound.isSet() and !current.readiness_sent) {
                try transport.activeReady(current.port, &current.home.?.health.instance_id, health.version, commit);
                current.readiness_sent = true;
            }
        }
        if (already_ready and peerClosed(transport.connection.fd)) return;
        const timestamp = now(init.io);
        if (transport.session.host.pending == null and transport.session.child.pending == null and transport.outgoing.queued_bytes == 0) deadline = timestamp + 5 * std.time.ns_per_s;
        const event = transport.pump(timestamp, deadline, serving.* == null and server.stopRequested()) catch |err| {
            if (already_ready and (err == error.Closed or err == error.UnexpectedEOF)) return;
            return err;
        };
        switch (event) {
            .idle => try init.io.sleep(.fromMilliseconds(2), .awake),
            .drained => return error.UnexpectedEOF,
            .received, .written => |value| {
                var parsed = value;
                defer parsed.deinit();
                deadline = now(init.io) + 5 * std.time.ns_per_s;
                if (source) |handler| {
                    const action = if (event == .received) try handler.received(parsed.envelope) else try handler.written(parsed.envelope);
                    switch (action) {
                        .none => {},
                        .rejected => {
                            try handler.destroy();
                            source = null;
                            const current = serving.* orelse return error.ServingOwnershipMismatch;
                            source = try source_module.Handler.create(init.gpa, init.io, current.home.?, transport, mailbox, home_path, health.version, build_options.running_commit, current.port);
                        },
                        .quiesce => {
                            const current = serving.* orelse return error.ServingOwnershipMismatch;
                            current.join();
                            if (current.failure) |err| failStop(err);
                            var closed = current.home.?.closeDatabaseRetainingLock() catch |err| failStop(err);
                            current.home = null;
                            handler.quiesced(&closed, parsed.envelope) catch |err| failStop(err);
                            if (closed.resources != null) failStop(error.ServingOwnershipMismatch);
                            current.destroy();
                            serving.* = null;
                        },
                        .drained => return,
                    }
                } else if (event == .received) {
                    try transport.authenticateResponse(parsed.envelope);
                    switch (parsed.envelope.op) {
                        .ACTIVE_READY_ACK => {
                            serving.*.?.acknowledged.set(init.io);
                            try transport.capabilities();
                        },
                        .UPDATE_CAPABILITIES_ACK => {
                            const current = serving.* orelse return error.ServingOwnershipMismatch;
                            source = try source_module.Handler.create(init.gpa, init.io, current.home.?, transport, mailbox, home_path, health.version, build_options.running_commit, current.port);
                        },
                        else => return error.InvalidState,
                    }
                }
            },
        }
    }
}

fn negotiate(io: std.Io, transport: *transport_module.Transport, target: @FieldType(transport_module.Transport, "startup")) !void {
    const deadline = now(io) + 5 * std.time.ns_per_s;
    while (transport.startup != target) {
        const event = try transport.pump(now(io), deadline, false);
        switch (event) {
            .idle => try io.sleep(.fromMilliseconds(2), .awake),
            .drained => return error.UnexpectedEOF,
            .received, .written => |value| {
                var parsed = value;
                defer parsed.deinit();
                if (event == .received) {
                    const expected: transport_module.wire.Op = if (target == .hello) .HELLO_ACK else .UPDATE_CAPABILITIES_ACK;
                    if (parsed.envelope.op != expected) return error.InvalidState;
                    try transport.authenticateResponse(parsed.envelope);
                } else try transport.authenticateWritten(parsed.envelope);
            },
        }
    }
}

fn ownProcessGroup() !void {
    const pid = std.c.getpid();
    if (getpgid(pid) != pid and setpgid(0, 0) != 0) return error.ProcessGroupUnavailable;
    if (getpgid(pid) != pid) return error.ProcessGroupUnavailable;
}

fn peerClosed(fd: c_int) bool {
    var byte: [1]u8 = undefined;
    return recv(fd, &byte, byte.len, 2 | 0x80) == 0;
}

fn now(io: std.Io) u64 {
    return std.math.cast(u64, std.Io.Clock.awake.now(io).nanoseconds) orelse 0;
}

fn failStop(cause: anyerror) noreturn {
    std.log.err("embedded service ownership could not be released: {t}", .{cause});
    std.process.exit(1);
}

test "embedded supervisor: late publication is retained before joined serving closes Home" {
    const testing = std.testing;
    const io = testing.io;
    var fixture = try @import("pipeline_test.zig").Fixture.init("ui/src/ordinary.tsx");
    defer fixture.deinit();
    const pipeline = try fixture.create(fixture.base);
    var disposed = false;
    defer if (!disposed) {
        pipeline.cleanup(.discard_bundle) catch @panic("pipeline cleanup failed");
        pipeline.destroy() catch @panic("pipeline destroy failed");
    };
    try testing.expect(try pipeline.prepare("update") == .prepared);
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try temporary.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(path);
    var held: @import("../db/lock.zig").Held = .{};
    const home = try boot.Home.open(testing.allocator, io, path, &held);
    var mailbox: request_run.Mailbox = .{};
    var runner = request_run.Runner.init(testing.allocator, io, &fixture.app, &fixture.env, .{ .home = fixture.root, .host = "127.0.0.1", .port = 4100, .origin = null, .trust_proxy = false }, "instance");
    runner.retained = pipeline;
    runner.embedded_updates = &mailbox;
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var serving: Serving = .{ .gpa = testing.allocator, .io = io, .home_path = path, .home = home, .options = .{ .host = "127.0.0.1", .port = 0 }, .out = &output.writer };
    defer if (serving.home) |remaining| remaining.close();
    const Producer = struct {
        fn run(current: *Serving, owner: *request_run.Runner) void {
            while (!current.stop_signal.load(.acquire)) current.io.sleep(.fromMilliseconds(1), .awake) catch @panic("producer canceled");
            owner.handoffPrepared() catch @panic("handoff failed");
            owner.shutdown() catch @panic("runner shutdown failed");
            current.finished.set(current.io);
        }
    };
    serving.future = try io.concurrent(Producer.run, .{ &serving, &runner });
    defer serving.join();
    try testing.expect(!mailbox.busy(io));
    try testing.expectError(error.OwnershipUnresolved, serving.closeChecked(&mailbox));
    try testing.expect(serving.home == home);
    try testing.expect(serving.future == null);
    try runner.deinit();
    try home.home_lock.assertDirectory(home.dir);
    var competing: @import("../db/lock.zig").Held = .{};
    try testing.expectError(error.AlreadyLocked, boot.Home.open(testing.allocator, io, path, &competing));
    try home.db.exec("CREATE TABLE retained_after_join(value INTEGER) STRICT; INSERT INTO retained_after_join VALUES(201)");
    const marker = try home.db.prepare("SELECT value FROM retained_after_join");
    defer marker.finalize();
    try testing.expect(try marker.step());
    try testing.expectEqual(@as(i64, 201), marker.int(0));
    const claimed = mailbox.take(io) orelse return error.MissingPreparedOwner;
    try testing.expect(claimed == pipeline);
    try claimed.validatePrepared();
    try claimed.cleanup(.keep_bundle);
    try mailbox.complete(io, claimed);
    disposed = true;
}

test "embedded supervisor: stop after quiesce cancels the previous process before another control poll" {
    const testing = std.testing;
    var init: std.process.Init = undefined;
    init.io = testing.io;
    init.gpa = testing.allocator;
    var transport = try transport_module.Transport.init(.{
        .io = testing.io,
        .gpa = testing.allocator,
        .fd = -1,
        .parent = 1,
        .identity = @splat(0),
        .epoch = "0123456789abcdef0123456789abcdef".*,
        .generation = 1,
    }, .initial_previous);
    defer transport.deinit();
    transport.last_timestamp_ns = std.math.maxInt(u64);
    var mailbox: request_run.Mailbox = .{};
    var serving: ?*Serving = null;
    server.requestStop();
    try testing.expectError(error.Cancelled, runPrevious(init, &transport, "", &mailbox, &serving, false));
    try testing.expect(transport.failed);
    try testing.expectEqual(.closed, transport.connection.state);
}
