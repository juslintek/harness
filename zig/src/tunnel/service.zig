const std = @import("std");
const config = @import("config.zig");
const provider = @import("provider.zig");
const Quick = @import("quick.zig").Quick;
const Cleanup = @import("../agents/runner.zig").LogoutCleanup;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Provider = config.Provider;
const Result = provider.Result;

pub const Commands = struct { start: []const u8, stop: ?[]const u8 };
pub const Status = struct { running: ?Provider, cleanupPending: ?Provider };

const Running = struct {
    provider: Provider,
    origin: [config.origin_capacity]u8 = undefined,
    origin_len: usize = 0,

    fn from(kind: Provider, origin: ?[]const u8) Running {
        var running: Running = .{ .provider = kind };
        if (origin) |text| {
            std.debug.assert(text.len <= running.origin.len);
            @memcpy(running.origin[0..text.len], text);
            running.origin_len = text.len;
        }
        return running;
    }
};

const TailscaleReceipt = struct {
    kind: Provider,
    host: [253]u8 = undefined,
    host_len: usize,
    port: u16,

    fn from(kind: Provider, host: []const u8, port: u16) TailscaleReceipt {
        var receipt: TailscaleReceipt = .{ .kind = kind, .host_len = host.len, .port = port };
        @memcpy(receipt.host[0..host.len], host);
        return receipt;
    }

    fn hostname(receipt: *const TailscaleReceipt) []const u8 {
        return receipt.host[0..receipt.host_len];
    }
};

const StopFlight = struct {
    refs: usize = 1,
    result: ?anyerror!Result = null,
    message: [512]u8 = undefined,
    done: Io.Condition = .init,

    fn release(flight: *StopFlight, gpa: Allocator) void {
        flight.refs -= 1;
        if (flight.refs == 0) gpa.destroy(flight);
    }

    fn share(flight: *StopFlight, result: anyerror!Result) void {
        flight.result = if (result) |answer| answer: {
            if (answer != .failed) break :answer answer;
            const source = answer.failed.message;
            const len = @min(source.len, flight.message.len);
            @memcpy(flight.message[0..len], source[0..len]);
            break :answer Result.fail(answer.failed.status, flight.message[0..len]);
        } else |err| err;
    }
};

pub const Service = struct {
    runner: provider.Runner,
    port: std.atomic.Value(u16) = .init(0),
    state_lock: Io.Mutex = .init,
    current: ?Running = null,
    cleanup_pending: ?Provider = null,
    stop_flight: ?*StopFlight = null,
    action_lock: Io.Mutex = .init,
    pending_command: Cleanup = .{},
    detect_lock: Io.Mutex = .init,
    pending_detection: Cleanup = .{},
    watcher: Io.Group = .init,
    generation: u64 = 0,
    quick: ?*Quick = null,
    tailscale: ?TailscaleReceipt = null,
    closing: bool = false,
    shutdown_lock: Io.Mutex = .init,
    shutdown_result: ?anyerror!void = null,

    pub fn init(gpa: Allocator, io: Io, home: []const u8, env: ?*const std.process.Environ.Map) Service {
        return .{ .runner = .{ .gpa = gpa, .io = io, .home = home, .env = env } };
    }

    pub fn setPort(self: *Service, port: u16) void {
        self.port.store(port, .release);
    }

    pub fn originInto(self: *Service, buffer: []u8) ?[]const u8 {
        self.state_lock.lockUncancelable(self.runner.io);
        defer self.state_lock.unlock(self.runner.io);
        const state = if (self.current) |*value| value else return null;
        if (state.origin_len == 0 or state.origin_len > buffer.len) return null;
        @memcpy(buffer[0..state.origin_len], state.origin[0..state.origin_len]);
        return buffer[0..state.origin_len];
    }

    pub fn status(self: *Service) Status {
        self.state_lock.lockUncancelable(self.runner.io);
        defer self.state_lock.unlock(self.runner.io);
        return .{
            .running = if (self.current) |value| value.provider else null,
            .cleanupPending = self.cleanup_pending,
        };
    }

    fn setStatus(self: *Service, value: ?Running, pending: ?Provider) void {
        self.state_lock.lockUncancelable(self.runner.io);
        defer self.state_lock.unlock(self.runner.io);
        self.current = value;
        self.cleanup_pending = pending;
    }

    fn stopping(self: *Service) bool {
        self.state_lock.lockUncancelable(self.runner.io);
        defer self.state_lock.unlock(self.runner.io);
        return self.stop_flight != null;
    }

    pub fn readConfig(self: *Service, arena: Allocator) !?config.Config {
        return config.read(self.runner.io, arena, self.runner.home);
    }

    pub fn detect(self: *Service, arena: Allocator) !provider.Detected {
        try self.detect_lock.lock(self.runner.io);
        defer self.detect_lock.unlock(self.runner.io);
        self.action_lock.lockUncancelable(self.runner.io);
        const closed = self.closing;
        self.action_lock.unlock(self.runner.io);
        if (closed) return error.TunnelClosed;
        return self.runner.detect(arena, &self.pending_detection);
    }

    pub fn commands(self: *Service, arena: Allocator, kind: Provider) !Commands {
        const port = self.port.load(.acquire);
        const start_cmd = try provider.start(arena, kind, port);
        const stop_cmd = try provider.stop(arena, kind, port);
        return .{ .start = try start_cmd.render(arena), .stop = if (stop_cmd) |cmd| try cmd.render(arena) else null };
    }

    pub fn setup(self: *Service, arena: Allocator, choice: config.Config) !Result {
        switch (try self.configure(arena, choice, false, false)) {
            .ok => return .{ .ok = choice.origin },
            .failed => |failure| return .{ .failed = failure },
        }
    }

    pub const Started = union(enum) {
        ok: config.Config,
        failed: @FieldType(Result, "failed"),
    };

    const confirmation_required: Started = .{ .failed = .{
        .status = 400,
        .message = "confirmPublic required: this exposes the instance to the internet",
    } };

    pub fn start(self: *Service, arena: Allocator, confirm_public: bool) !Started {
        if (!self.action_lock.tryLock()) return .{ .failed = .{ .status = 409, .message = "a tunnel is already running" } };
        defer self.action_lock.unlock(self.runner.io);
        const choice = (try self.readConfig(arena)) orelse return .{ .failed = .{ .status = 400, .message = "no tunnel set up" } };
        if (choice.provider.isPublic() and !confirm_public) return confirmation_required;
        return self.startLocked(arena, choice);
    }

    pub fn configure(self: *Service, arena: Allocator, choice: config.Config, launch: bool, confirm_public: bool) !Started {
        if (!self.action_lock.tryLock()) return .{ .failed = .{ .status = 409, .message = "stop the tunnel before changing its setup" } };
        defer self.action_lock.unlock(self.runner.io);
        if (launch and choice.provider.isPublic() and !confirm_public) return confirmation_required;
        if (self.closing or self.stopping() or self.quick != null or self.tailscale != null or self.pending_command.failure != null)
            return .{ .failed = .{ .status = 409, .message = "stop the tunnel before changing its setup" } };
        if (choice.origin == null and choice.provider != .cloudflare) return .{ .failed = .{ .status = 400, .message = "hostname required" } };
        if (launch) {
            const started = try self.startLocked(arena, choice);
            if (started == .failed or choice.provider == .cloudflare) return started;
        }
        config.write(self.runner.io, arena, self.runner.home, choice) catch |err| {
            if (launch) {
                const stopped = try self.stopTailscale(arena, &self.tailscale.?);
                if (stopped == .failed) return .{ .failed = stopped.failed };
            }
            return err;
        };
        return .{ .ok = choice };
    }

    fn startLocked(self: *Service, arena: Allocator, choice: config.Config) !Started {
        if (self.closing or self.stopping() or self.quick != null or self.tailscale != null) return .{ .failed = .{ .status = 409, .message = "a tunnel is already running" } };
        const port = self.port.load(.acquire);
        if (port == 0) return .{ .failed = .{ .status = 502, .message = "tunnel listener is not ready" } };
        const result = if (choice.provider == .cloudflare)
            try self.startQuick(arena, port)
        else
            try self.startTailscale(arena, choice, port);
        return switch (result) {
            .ok => |origin| .{ .ok = .{ .provider = choice.provider, .origin = origin } },
            .failed => |failure| .{ .failed = failure },
        };
    }

    fn tailDnsMatches(self: *Service, arena: Allocator, host: []const u8) !bool {
        const dns = self.runner.dnsName(arena, &self.pending_command) catch |err| switch (err) {
            error.CommandCleanupPending => return false,
            else => return err,
        } orelse return false;
        return std.ascii.eqlIgnoreCase(dns, host);
    }

    fn tailMapping(self: *Service, arena: Allocator, receipt: *const TailscaleReceipt) !provider.Mapping {
        return self.runner.mapping(arena, receipt.kind, receipt.hostname(), receipt.port, &self.pending_command);
    }

    fn runTailscale(self: *Service, arena: Allocator, command: provider.Command) !Result {
        return self.runner.execute(arena, command, &self.pending_command) catch |err| switch (err) {
            error.CommandCleanupPending => Result.fail(502, "tunnel provider process exit could not be confirmed"),
            else => err,
        };
    }

    fn startTailscale(self: *Service, arena: Allocator, choice: config.Config, port: u16) !Result {
        const origin = choice.origin orelse return .fail(400, "hostname required");
        const host = origin["https://".len..];
        if (!config.validHostname(host)) return .fail(400, "Tailscale requires a hostname on HTTPS port 443");
        const receipt = TailscaleReceipt.from(choice.provider, host, port);
        if (!try self.tailDnsMatches(arena, host))
            return .fail(409, "Tailscale hostname does not match or could not be verified");
        switch (try self.tailMapping(arena, &receipt)) {
            .absent => {},
            .exact, .foreign => return .fail(409, "Tailscale HTTPS port 443 already has a mapping"),
            .unreadable => return .fail(409, "Tailscale mapping changed or could not be verified"),
        }

        const command = try provider.start(arena, choice.provider, port);
        self.tailscale = receipt;
        var active = false;
        defer if (!active and self.tailscale != null) self.setStatus(null, receipt.kind);
        const executed = try self.runTailscale(arena, command);
        const actual = try self.tailMapping(arena, &receipt);
        if (executed == .failed) return executed;
        if (actual == .absent) self.tailscale = null;
        if (actual != .exact) return .fail(502, "Tailscale did not confirm the requested HTTPS mapping");
        self.setStatus(.from(choice.provider, origin), null);
        active = true;
        return .{ .ok = origin };
    }

    fn stopTailscale(self: *Service, arena: Allocator, receipt: *const TailscaleReceipt) !Result {
        switch (try self.tailMapping(arena, receipt)) {
            .absent => return self.clearTailscale(),
            .foreign, .unreadable => {
                self.setStatus(null, receipt.kind);
                return .fail(409, "Tailscale mapping changed or could not be verified");
            },
            .exact => {},
        }
        if (!try self.tailDnsMatches(arena, receipt.hostname())) {
            self.setStatus(null, receipt.kind);
            return .fail(409, "Tailscale mapping changed or could not be verified");
        }
        switch (try self.tailMapping(arena, receipt)) {
            .absent => return self.clearTailscale(),
            .foreign, .unreadable => {
                self.setStatus(null, receipt.kind);
                return .fail(409, "Tailscale mapping changed or could not be verified");
            },
            .exact => {},
        }
        const command = (try provider.stop(arena, receipt.kind, receipt.port)) orelse unreachable;
        self.setStatus(null, receipt.kind);
        const executed = try self.runTailscale(arena, command);
        if (try self.tailMapping(arena, receipt) == .absent) return self.clearTailscale();
        if (executed == .failed) return executed;
        return .fail(502, "Tailscale did not confirm that the HTTPS mapping was removed");
    }

    fn clearTailscale(self: *Service) Result {
        self.tailscale = null;
        self.setStatus(null, null);
        return .{ .ok = null };
    }

    fn startQuick(self: *Service, arena: Allocator, port: u16) !Result {
        _ = self.pending_command.retry() catch return .fail(502, "tunnel provider process exit could not be confirmed");
        const env = self.runner.env orelse return .fail(502, "cloudflared could not be run");
        var command = try provider.start(arena, .cloudflare, port);
        command.argv[0] = (try provider.executable(self.runner.io, arena, env, "cloudflared")) orelse
            return .fail(502, "cloudflared could not be run");
        const quick = Quick.spawn(self.runner.gpa, self.runner.io, self.runner.home, env, command.argv[0..command.len]) catch
            return .fail(502, "cloudflared could not be run");
        self.quick = quick;
        var started = false;
        defer if (!started) self.stopQuick() catch |err| std.log.warn("quick tunnel cleanup needs retry: {t}", .{err});
        quick.drainOutput() catch return .fail(502, "cloudflared could not provide a tunnel url");
        const found = quick.waitOrigin(arena) catch return .fail(502, "cloudflared could not provide a tunnel url");
        const origin = found orelse return .fail(502, "cloudflared gave no tunnel url");
        self.generation +%= 1;
        self.watcher.concurrent(self.runner.io, watchQuick, .{ self, self.generation }) catch
            return .fail(502, "cloudflared could not provide a tunnel url");
        config.write(self.runner.io, arena, self.runner.home, .{ .provider = .cloudflare, .origin = origin }) catch
            return .fail(502, "cloudflared tunnel could not be saved");
        self.setStatus(.from(.cloudflare, origin), null);
        started = true;
        return .{ .ok = origin };
    }

    fn watchQuick(self: *Service, generation: u64) void {
        const io = self.runner.io;
        while (true) {
            io.sleep(.fromMilliseconds(100), .awake) catch return;
            if (!self.action_lock.tryLock()) continue;
            defer self.action_lock.unlock(io);
            if (self.generation != generation) return;
            const quick = self.quick orelse return;
            if (quick.alive() catch false) continue;
            self.stopQuick() catch |err| std.log.warn("quick tunnel cleanup needs retry: {t}", .{err});
            return;
        }
    }

    fn stopQuick(self: *Service) !void {
        if (self.quick) |quick| {
            self.setStatus(null, .cloudflare);
            try quick.stop();
            self.setStatus(null, null);
            self.quick = null;
        }
    }

    pub fn stop(self: *Service, arena: Allocator) !Result {
        const io = self.runner.io;
        const gpa = self.runner.gpa;
        self.state_lock.lockUncancelable(io);
        if (self.stop_flight) |flight| {
            flight.refs += 1;
            defer {
                flight.release(gpa);
                self.state_lock.unlock(io);
            }
            while (flight.result == null) try flight.done.wait(io, &self.state_lock);
            const result = try flight.result.?;
            return if (result == .failed)
                .fail(result.failed.status, try arena.dupe(u8, result.failed.message))
            else
                result;
        }

        const flight = gpa.create(StopFlight) catch |err| {
            self.state_lock.unlock(io);
            return err;
        };
        flight.* = .{};
        self.stop_flight = flight;
        self.state_lock.unlock(io);

        const locked = self.action_lock.lock(io);
        const result = if (locked) |_| self.stopLocked(arena) else |err| err;
        self.state_lock.lockUncancelable(io);
        flight.share(result);
        self.stop_flight = null;
        flight.done.broadcast(io);
        flight.release(gpa);
        self.state_lock.unlock(io);
        if (locked) |_| self.action_lock.unlock(io) else |_| {}
        return result;
    }

    fn stopLocked(self: *Service, arena: Allocator) !Result {
        if (self.shutdown_result != null) return error.TunnelClosed;
        if (self.quick != null) {
            self.stopQuick() catch return .fail(502, "cloudflared process group exit could not be confirmed");
            return .{ .ok = null };
        }
        if (self.tailscale) |receipt| return self.stopTailscale(arena, &receipt);
        _ = self.pending_command.retry() catch return .fail(502, "tunnel provider process exit could not be confirmed");
        return .{ .ok = null };
    }

    pub fn shutdown(self: *Service) !void {
        self.shutdown_lock.lockUncancelable(self.runner.io);
        defer self.shutdown_lock.unlock(self.runner.io);
        if (self.shutdown_result) |result| return result;
        return self.shutdownLegacyLocked();
    }

    fn shutdownLegacyLocked(self: *Service) !void {
        self.watcher.cancel(self.runner.io);
        self.action_lock.lockUncancelable(self.runner.io);
        defer self.action_lock.unlock(self.runner.io);
        self.closing = true;
        var arena = std.heap.ArenaAllocator.init(self.runner.gpa);
        defer arena.deinit();
        const result = try self.stopLocked(arena.allocator());
        if (result == .failed) return error.TunnelStopUnconfirmed;
    }

    pub fn shutdownChecked(self: *Service) !void {
        const io = self.runner.io;
        self.shutdown_lock.lockUncancelable(io);
        defer self.shutdown_lock.unlock(io);
        if (self.shutdown_result) |result| return result;
        self.action_lock.lockUncancelable(io);
        self.closing = true;
        self.action_lock.unlock(io);
        self.watcher.cancel(io);
        self.detect_lock.lockUncancelable(io);
        defer self.detect_lock.unlock(io);
        self.action_lock.lockUncancelable(io);
        defer self.action_lock.unlock(io);
        const result = self.finishShutdownChecked();
        self.shutdown_result = result;
        return result;
    }

    fn finishShutdownChecked(self: *Service) !void {
        var arena = std.heap.ArenaAllocator.init(self.runner.gpa);
        defer arena.deinit();
        const result = try self.stopLocked(arena.allocator());
        if (result == .failed) return error.TunnelStopUnconfirmed;
        _ = try self.pending_command.retry();
        _ = try self.pending_detection.retry();
    }

    pub fn deinit(self: *Service) void {
        self.shutdown_lock.lockUncancelable(self.runner.io);
        defer self.shutdown_lock.unlock(self.runner.io);
        if (self.shutdown_result != null) return;
        if (!self.closing) self.shutdownLegacyLocked() catch |err| std.log.warn("tunnel shutdown failed: {t}", .{err});
        self.stopQuick() catch |err| std.log.warn("quick tunnel cleanup could not be confirmed: {t}", .{err});
        _ = self.pending_detection.retry() catch std.log.warn("tunnel discovery process cleanup could not be confirmed", .{});
        _ = self.pending_command.retry() catch std.log.warn("tunnel provider process cleanup could not be confirmed", .{});
    }
};

test "tunnel checked shutdown retains command and discovery uncertainty without deinit retry" {
    const testing = std.testing;
    var service = Service.init(testing.allocator, testing.io, "/unused", null);
    service.pending_command.failure = .{ .cause = error.Timeout, .cleanup_error = error.CommandExitUnknown };
    service.pending_detection.failure = .{ .cause = error.Timeout, .cleanup_error = error.DiscoveryExitUnknown };
    try testing.expectError(error.TunnelStopUnconfirmed, service.shutdownChecked());
    try testing.expectEqual(error.CommandExitUnknown, service.pending_command.failure.?.cleanup_error.?);
    try testing.expectEqual(error.DiscoveryExitUnknown, service.pending_detection.failure.?.cleanup_error.?);
    service.pending_command.failure.?.cleanup_error = null;
    service.pending_detection.failure.?.cleanup_error = null;
    service.deinit();
    try testing.expect(service.pending_command.failure != null);
    try testing.expect(service.pending_detection.failure != null);
    try testing.expectError(error.TunnelStopUnconfirmed, service.shutdownChecked());
    try testing.expectError(error.TunnelStopUnconfirmed, service.shutdown());
    try testing.expectError(error.TunnelClosed, service.stop(testing.allocator));
    try testing.expect(service.pending_command.failure != null);
    service.pending_command = .{};
    service.pending_detection = .{};
}

test "tunnel checked shutdown checks discovery cleanup and closes admission" {
    const testing = std.testing;
    var service = Service.init(testing.allocator, testing.io, "/unused", null);
    service.pending_detection.failure = .{ .cause = error.Timeout, .cleanup_error = error.DiscoveryExitUnknown };
    try testing.expectError(error.LogoutExitUnconfirmed, service.shutdownChecked());
    service.deinit();
    try testing.expectEqual(error.DiscoveryExitUnknown, service.pending_detection.failure.?.cleanup_error.?);
    try testing.expectError(error.TunnelClosed, service.detect(testing.allocator));
    service.pending_detection = .{};
}

test "tunnel checked shutdown retains unverifiable Tailscale receipt without retry" {
    const testing = std.testing;
    var service = Service.init(testing.allocator, testing.io, "/unused", null);
    service.tailscale = .from(.@"tailscale-serve", "host.example", 3400);
    try testing.expectError(error.TunnelStopUnconfirmed, service.shutdownChecked());
    try testing.expectEqualStrings("host.example", service.tailscale.?.hostname());
    service.pending_command.failure = .{ .cause = error.Timeout };
    service.deinit();
    try testing.expect(service.tailscale != null);
    try testing.expect(service.pending_command.failure != null);
    try testing.expectError(error.TunnelStopUnconfirmed, service.shutdownChecked());
    service.pending_command = .{};
}

test "tunnel checked shutdown success is idempotent" {
    const testing = std.testing;
    var service = Service.init(testing.allocator, testing.io, "/unused", null);
    try service.shutdownChecked();
    try service.shutdownChecked();
    service.deinit();
    try testing.expectError(error.TunnelClosed, service.detect(testing.allocator));
}

test "tunnel checked shutdown joins watcher and reaps real quick process" {
    const testing = std.testing;
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var service = Service.init(testing.allocator, testing.io, "/", &env);
    const quick = try Quick.spawn(testing.allocator, testing.io, "/", &env, &.{ "/bin/sh", "-c", "exec sleep 30" });
    const pgid = quick.pgid;
    service.quick = quick;
    try service.watcher.concurrent(testing.io, Service.watchQuick, .{ &service, service.generation });
    try service.shutdownChecked();
    try testing.expect(service.quick == null);
    try testing.expect(!@import("../runtimes/process.zig").groupExists(pgid));
    try service.shutdownChecked();
    service.deinit();
}

test "tunnel checked shutdown retains real quick owner after unconfirmed external reap" {
    const testing = std.testing;
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var service = Service.init(testing.allocator, testing.io, "/", &env);
    const quick = try Quick.spawn(testing.allocator, testing.io, "/", &env, &.{ "/bin/sh", "-c", "exit 0" });
    var external = quick.child;
    _ = try external.wait(testing.io);
    service.quick = quick;
    try testing.expectError(error.TunnelStopUnconfirmed, service.shutdownChecked());
    try testing.expectEqual(quick, service.quick.?);
    quick.child.id = null;
    service.deinit();
    try testing.expectEqual(quick, service.quick.?);
    try testing.expectError(error.TunnelStopUnconfirmed, service.shutdownChecked());
    try testing.expectEqual(quick, service.quick.?);
    testing.allocator.destroy(quick);
    service.quick = null;
}
