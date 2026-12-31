const std = @import("std");
const agents = @import("../agents/routes.zig");
const raw_process = @import("../runtimes/raw_process.zig");
const targets = @import("targets.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const command_timeout: Io.Duration = .fromSeconds(15);
const copy_timeout: Io.Duration = .fromSeconds(120);
const output_limit = 64 * 1024;
const options = [_][]const u8{
    "-o", "BatchMode=yes",
    "-o", "StrictHostKeyChecking=yes",
    "-o", "ConnectTimeout=10",
    "-o", "CanonicalizeHostname=no",
    "-o", "ControlMaster=no",
    "-o", "ControlPath=none",
    "-o", "ForkAfterAuthentication=no",
    "-o", "ClearAllForwardings=yes",
    "-o", "ForwardAgent=no",
    "-o", "ForwardX11=no",
    "-o", "PermitLocalCommand=no",
};

pub const RunResult = struct {
    code: u8,
    stdout: []const u8,
};

pub const Transport = struct {
    arena: Allocator,
    ctx: *agents.Ctx,
    admission: ?*const agents.Work = null,
    address: []const u8,
    approved_host: []const u8,
    loopback: bool,
    user: ?[]const u8,
    port: ?u16,

    pub fn init(arena: Allocator, ctx: *agents.Ctx, target: targets.Target) !Transport {
        const address = switch (target.kind) {
            .ssh => target.name,
            .tailscale => target.address,
            .docker => return error.UnsupportedTransport,
        };
        if (!validHost(address) or !validHost(target.address)) return error.UnsafeHost;
        if (target.user) |user| {
            if (user.len == 0 or (!std.ascii.isAlphabetic(user[0]) and user[0] != '_') or !allowed(user, "_.-"))
                return error.UnsafeUser;
        }
        if (target.port == 0) return error.InvalidPort;
        const localhost = std.mem.eql(u8, target.address, "localhost");
        return .{
            .arena = arena,
            .ctx = ctx,
            .address = address,
            .approved_host = if (localhost) "127.0.0.1" else target.address,
            .loopback = localhost or std.mem.eql(u8, target.address, "127.0.0.1") or std.mem.eql(u8, target.address, "::1"),
            .user = target.user,
            .port = target.port,
        };
    }

    pub fn initAdmitted(arena: Allocator, ctx: *agents.Ctx, admission: *const agents.Work, target: targets.Target) !Transport {
        try ctx.checkWork(admission);
        var transport = try init(arena, ctx, target);
        transport.admission = admission;
        return transport;
    }

    pub fn run(self: Transport, argv: []const []const u8) !RunResult {
        return self.runBounded(argv, command_timeout);
    }

    pub fn runBounded(self: Transport, argv: []const []const u8, timeout: Io.Duration) !RunResult {
        var scratch = std.heap.ArenaAllocator.init(self.ctx.gpa);
        defer scratch.deinit();
        return self.execute(try self.sshArgv(scratch.allocator(), argv), timeout, self.arena);
    }

    pub fn put(self: Transport, destination: []const u8, bytes: []const u8, mode: u16) !void {
        try checkUpload(destination, mode);
        const io = self.ctx.io;
        const temp = self.ctx.env.get("TMPDIR") orelse "/tmp";
        if (temp.len == 0 or temp[0] != '/' or std.mem.findScalar(u8, temp, 0) != null)
            return error.InvalidTempDirectory;

        var scratch = std.heap.ArenaAllocator.init(self.ctx.gpa);
        defer scratch.deinit();
        const allocator = scratch.allocator();
        const name = try stageName(io);
        const directory = try std.fs.path.join(allocator, &.{ temp, &name });
        const local = try std.fs.path.join(allocator, &.{ directory, "payload" });
        try Dir.createDirAbsolute(io, directory, .fromMode(0o700));
        defer removeLocalStage(io, local, directory);
        {
            const permissions: Io.File.Permissions = .fromMode(mode);
            const file = try Dir.createFileAbsolute(io, local, .{ .exclusive = true, .permissions = permissions });
            defer file.close(io);
            try file.writeStreamingAll(io, bytes);
            try file.setPermissions(io, permissions);
        }
        try self.putFile(destination, local, mode);
    }

    pub fn putFile(self: Transport, destination: []const u8, local_snapshot_path: []const u8, mode: u16) !void {
        try checkUpload(destination, mode);
        if (local_snapshot_path.len == 0 or local_snapshot_path[0] != '/' or
            std.mem.findScalar(u8, local_snapshot_path, 0) != null) return error.UnsafeLocalPath;

        var scratch = std.heap.ArenaAllocator.init(self.ctx.gpa);
        defer scratch.deinit();
        const allocator = scratch.allocator();
        const parent = std.fs.path.dirname(destination) orelse return error.UnsafeRemotePath;
        const name = try stageName(self.ctx.io);
        const stage = try std.fs.path.join(allocator, &.{ parent, &name });
        const payload = try std.fs.path.join(allocator, &.{ stage, "payload" });
        const mode_string = try std.fmt.allocPrint(allocator, "{o}", .{mode});
        const copy = try self.scpArgv(allocator, local_snapshot_path, payload);

        if ((try self.run(&.{ "mkdir", "-p", "--", parent })).code != 0) return error.RemoteDirectoryFailed;
        if ((try self.run(&.{ "mkdir", "-m", "700", "--", stage })).code != 0) return error.RemoteStageFailed;
        errdefer self.removeRemoteStage(payload, stage);
        if ((try self.execute(copy, copy_timeout, allocator)).code != 0) return error.ScpFailed;
        const publish = "test ! -d \"$3\" && chmod -- \"$1\" \"$2\" && mv -f -- \"$2\" \"$3\"";
        if ((try self.run(&.{ "sh", "-c", publish, "harness-publish", mode_string, payload, destination })).code != 0)
            return error.RemotePublishFailed;
        if ((try self.run(&.{ "rmdir", "--", stage })).code != 0) return error.RemoteStageCleanupFailed;
    }

    fn removeRemoteStage(self: Transport, payload: []const u8, stage: []const u8) void {
        const io = self.ctx.io;
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        const cleanup = "rm -f -- \"$1\"; rmdir -- \"$2\"";
        const result = self.run(&.{ "sh", "-c", cleanup, "harness-remove-stage", payload, stage }) catch {
            std.log.warn("Deploy upload staging cleanup could not be confirmed", .{});
            return;
        };
        if (result.code != 0) std.log.warn("Deploy upload staging cleanup could not be confirmed", .{});
    }

    fn sshArgv(self: Transport, allocator: Allocator, words: []const []const u8) ![]const []const u8 {
        const command = try quoteCommand(allocator, words);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(allocator, &.{ "ssh", "-T" });
        try self.appendOptions(allocator, &argv);
        if (self.port) |port| try argv.appendSlice(allocator, &.{ "-p", try std.fmt.allocPrint(allocator, "{d}", .{port}) });
        if (self.user) |user| try argv.appendSlice(allocator, &.{ "-l", user });
        try argv.appendSlice(allocator, &.{ "--", self.address, command });
        return argv.items;
    }

    fn scpArgv(self: Transport, allocator: Allocator, local: []const u8, destination: []const u8) ![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(allocator, &.{ "scp", "-q" });
        try self.appendOptions(allocator, &argv);
        if (self.port) |port| try argv.appendSlice(allocator, &.{ "-P", try std.fmt.allocPrint(allocator, "{d}", .{port}) });
        const host = if (std.mem.findScalar(u8, self.address, ':') != null)
            try std.fmt.allocPrint(allocator, "[{s}]", .{self.address})
        else
            self.address;
        const remote = if (self.user) |user|
            try std.fmt.allocPrint(allocator, "{s}@{s}:{s}", .{ user, host, destination })
        else
            try std.fmt.allocPrint(allocator, "{s}:{s}", .{ host, destination });
        try argv.appendSlice(allocator, &.{ "--", local, remote });
        return argv.items;
    }

    fn appendOptions(self: Transport, allocator: Allocator, argv: *std.ArrayList([]const u8)) !void {
        try argv.appendSlice(allocator, &options);
        const host_name = try std.fmt.allocPrint(allocator, "HostName={s}", .{self.approved_host});
        try argv.appendSlice(allocator, &.{ "-o", host_name });
        if (self.loopback) {
            try argv.appendSlice(allocator, &.{ "-o", "ProxyCommand=none", "-o", "ProxyJump=none" });
        }
    }

    fn execute(self: Transport, argv: []const []const u8, timeout: Io.Duration, output: Allocator) !RunResult {
        const ctx = self.ctx;
        const admission = self.admission orelse try ctx.admitWork();
        defer if (self.admission == null) ctx.releaseWork(admission) catch unreachable;
        try ctx.borrowWork(admission);
        defer ctx.returnWork(admission) catch unreachable;
        const gate = &ctx.deploy_transport;
        const started = Io.Clock.awake.now(ctx.io);
        while (!gate.mutex.tryLock()) {
            const elapsed = started.durationTo(Io.Clock.awake.now(ctx.io));
            const remaining_ns = timeout.nanoseconds - elapsed.nanoseconds;
            if (remaining_ns <= 0) return error.Timeout;
            try ctx.io.sleep(.fromNanoseconds(@min(remaining_ns, 20 * std.time.ns_per_ms)), .awake);
        }
        defer gate.mutex.unlock(ctx.io);
        if (!gate.clear()) return error.TransportCleanupUnconfirmed;
        const remaining_ns = timeout.nanoseconds - started.durationTo(Io.Clock.awake.now(ctx.io)).nanoseconds;
        if (remaining_ns <= 0) return error.Timeout;

        var scratch = std.heap.ArenaAllocator.init(ctx.gpa);
        defer scratch.deinit();
        const allocator = scratch.allocator();
        const quiet = [_][]const u8{ "/bin/sh", "-c", "exec \"$@\" 2>/dev/null", "harness-deploy" };
        const command = try allocator.alloc([]const u8, quiet.len + argv.len);
        @memcpy(command[0..quiet.len], &quiet);
        @memcpy(command[quiet.len..], argv);
        switch (raw_process.run(ctx.gpa, ctx.io, .{
            .argv = command,
            .cwd = ".",
            .env = ctx.env,
            .stdout_limit = output_limit,
            .stderr_limit = 0,
            .timeout = .{ .raw = .fromNanoseconds(remaining_ns), .clock = .awake },
        })) {
            .completed => |result| {
                defer ctx.gpa.free(result.stdout);
                defer ctx.gpa.free(result.stderr);
                if (result.term != .exited) return error.TransportInterrupted;
                return .{ .code = result.term.exited, .stdout = try output.dupe(u8, result.stdout) };
            },
            .failed => |failure| {
                gate.pending = failure;
                if (!gate.clear()) return error.TransportCleanupUnconfirmed;
                return switch (failure.cause) {
                    error.Canceled, error.OutOfMemory, error.Timeout, error.StdoutTooLong => failure.cause,
                    else => error.TransportFailed,
                };
            },
        }
    }
};

fn allowed(value: []const u8, punctuation: []const u8) bool {
    for (value) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, punctuation, byte) == null) return false;
    }
    return true;
}

fn validHost(host: []const u8) bool {
    if (host.len == 0) return false;
    if (std.mem.findScalar(u8, host, ':') != null) {
        if (!allowed(host, ".:")) return false;
        _ = Io.net.Ip6Address.parse(host, 0) catch return false;
        return true;
    }
    return std.ascii.isAlphanumeric(host[0]) and allowed(host, "._-");
}

fn checkUpload(path: []const u8, mode: u16) !void {
    if (path.len < 2 or path[0] != '/' or !allowed(path, "_@%+=:,./-")) return error.UnsafeRemotePath;
    const leaf = std.fs.path.basename(path);
    if (path[path.len - 1] == '/' or std.mem.eql(u8, leaf, ".")) return error.UnsafeRemotePath;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return error.UnsafeRemotePath;
    if (mode & ~@as(u16, 0o777) != 0) return error.InvalidMode;
}

fn quoteCommand(allocator: Allocator, words: []const []const u8) ![]const u8 {
    if (words.len == 0 or words[0].len == 0) return error.EmptyCommand;
    var command: std.ArrayList(u8) = .empty;
    for (words, 0..) |word, i| {
        if (std.mem.findScalar(u8, word, 0) != null) return error.InvalidCommand;
        if (i != 0) try command.append(allocator, ' ');
        try command.append(allocator, '\'');
        var parts = std.mem.splitScalar(u8, word, '\'');
        try command.appendSlice(allocator, parts.first());
        while (parts.next()) |part| {
            try command.appendSlice(allocator, "'\\''");
            try command.appendSlice(allocator, part);
        }
        try command.append(allocator, '\'');
    }
    return command.items;
}

const stage_prefix = ".harness-put-";

fn stageName(io: Io) ![stage_prefix.len + 32]u8 {
    var entropy: [16]u8 = undefined;
    try io.randomSecure(&entropy);
    const prefix: [stage_prefix.len]u8 = stage_prefix.*;
    return prefix ++ std.fmt.bytesToHex(entropy, .lower);
}

fn removeLocalStage(io: Io, payload: []const u8, directory: []const u8) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    Dir.deleteFileAbsolute(io, payload) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.warn("Deploy temporary payload cleanup could not be confirmed", .{}),
    };
    Dir.deleteDirAbsolute(io, directory) catch std.log.warn("Deploy temporary directory cleanup could not be confirmed", .{});
}

test "deploy ssh transport validates connection and copy arguments" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var unused_ctx: agents.Ctx = undefined;
    var target: targets.Target = .{ .kind = .ssh, .id = "ssh:box", .name = "box", .address = "address", .user = "deployer", .port = 2222 };
    const transport = try Transport.init(arena, &unused_ctx, target);
    const args = try transport.sshArgv(arena, &.{ "printf", "a'b", "", "a b" });
    const expect = std.testing.expectEqualStrings;
    try expect("ssh", args[0]);
    try expect("-T", args[1]);
    try expect("BatchMode=yes", args[3]);
    try expect("StrictHostKeyChecking=yes", args[5]);
    try expect("HostName=address", args[args.len - 8]);
    try expect("-p", args[args.len - 7]);
    try expect("2222", args[args.len - 6]);
    try expect("-l", args[args.len - 5]);
    try expect("deployer", args[args.len - 4]);
    try expect("--", args[args.len - 3]);
    try expect("box", args[args.len - 2]);
    try expect("'printf' 'a'\\''b' '' 'a b'", args[args.len - 1]);
    try std.testing.expectError(error.InvalidCommand, transport.sshArgv(arena, &.{ "echo", "a\x00b" }));

    target.kind = .tailscale;
    target.address = "fd7a::1";
    const tailscale = try Transport.init(arena, &unused_ctx, target);
    const copy = try tailscale.scpArgv(arena, "/local/path", "/remote/path");
    try expect("-P", copy[copy.len - 5]);
    try expect("2222", copy[copy.len - 4]);
    try expect("deployer@[fd7a::1]:/remote/path", copy[copy.len - 1]);
    target.kind = .ssh;
    target.address = "localhost";
    const pinned = try Transport.init(arena, &unused_ctx, target);
    const pinned_args = try pinned.sshArgv(arena, &.{"uname"});
    try expect("HostName=127.0.0.1", pinned_args[pinned_args.len - 12]);
    try expect("ProxyCommand=none", pinned_args[pinned_args.len - 10]);
    try expect("ProxyJump=none", pinned_args[pinned_args.len - 8]);
    try expect("box", pinned_args[pinned_args.len - 2]);
    target.kind = .tailscale;
    target.address = "::1";
    const ipv6_loopback = try Transport.init(arena, &unused_ctx, target);
    const ipv6_copy = try ipv6_loopback.scpArgv(arena, "/local/path", "/remote/path");
    try expect("HostName=::1", ipv6_copy[ipv6_copy.len - 10]);
    try expect("deployer@[::1]:/remote/path", ipv6_copy[ipv6_copy.len - 1]);
    target.port = 0;
    try std.testing.expectError(error.InvalidPort, Transport.init(arena, &unused_ctx, target));
    target.port = null;
    target.user = "-o";
    try std.testing.expectError(error.UnsafeUser, Transport.init(arena, &unused_ctx, target));
    target.user = null;
    target.address = "-o";
    try std.testing.expectError(error.UnsafeHost, Transport.init(arena, &unused_ctx, target));
    for ([_][]const u8{ "relative", "/", "/foo/", "/foo/.", "/foo/../bar", "/foo;bar" }) |path| {
        try std.testing.expectError(error.UnsafeRemotePath, transport.put(path, "", 0o600));
    }
    try std.testing.expectError(error.InvalidMode, transport.put("/foo", "", 0o1700));
}

test "deploy ssh transport stages a private payload and cleans up after failed copy" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var temp = std.testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    var root_buffer: [Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try temp.dir.realPath(io, &root_buffer)];
    try temp.dir.createDir(io, "tools", .fromMode(0o700));
    try temp.dir.createDir(io, "temp", .fromMode(0o700));
    try temp.dir.createDir(io, "remote", .fromMode(0o700));
    try temp.dir.writeFile(io, .{
        .sub_path = "tools/ssh",
        .data =
        \\#!/bin/sh
        \\for last; do :; done
        \\printf 'synthetic secret on stderr\n' >&2
        \\exec /bin/sh -c "$last"
        ,
        .flags = .{ .permissions = .fromMode(0o700) },
    });
    try temp.dir.writeFile(io, .{
        .sub_path = "tools/scp",
        .data =
        \\#!/bin/sh
        \\last=; local=
        \\for arg; do local=$last; last=$arg; done
        \\destination=${last#*:}
        \\test -f "$local" && test -d "${destination%/*}" || exit 9
        \\test "$(/usr/bin/find "${local%/*}" -prune -perm 0700)" = "${local%/*}" || exit 9
        \\test "$(/usr/bin/find "${destination%/*}" -prune -perm 0700)" = "${destination%/*}" || exit 9
        \\test "$(/usr/bin/find "$local" -prune -perm 0600)" = "$local" || exit 9
        \\/bin/cp -p -- "$local" "$destination" || exit 9
        \\test ! -e "$MARKER" || { printf 'synthetic secret on stderr\n' >&2; exit 7; }
        ,
        .flags = .{ .permissions = .fromMode(0o700) },
    });
    const temporary = try std.fs.path.join(arena, &.{ root, "temp" });
    const destination = try std.fs.path.join(arena, &.{ root, "remote/invite" });
    const marker = try std.fs.path.join(arena, &.{ root, "fail" });
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", try std.fmt.allocPrint(arena, "{s}/tools:/usr/bin:/bin", .{root}));
    try env.put("TMPDIR", temporary);
    try env.put("MARKER", marker);
    const ctx = try agents.Ctx.create(gpa, io, root, &env);
    defer ctx.destroy();
    const transport = try Transport.init(arena, ctx, .{ .kind = .ssh, .id = "ssh:synthetic", .name = "synthetic", .address = "synthetic" });

    const probe = try transport.run(&.{ "printf", "%s", "a'b" });
    try std.testing.expectEqual(@as(u8, 0), probe.code);
    try std.testing.expectEqualStrings("a'b", probe.stdout);
    try std.testing.expectError(error.Timeout, transport.runBounded(&.{ "sleep", "30" }, .fromMilliseconds(100)));
    try transport.put(destination, "invite data", 0o600);
    const stat = try temp.dir.statFile(io, "remote/invite", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    const installed = try temp.dir.readFileAlloc(io, "remote/invite", arena, .limited(64));
    try std.testing.expectEqualStrings("invite data", installed);

    try temp.dir.writeFile(io, .{ .sub_path = "fail", .data = "" });
    try std.testing.expectError(error.ScpFailed, transport.put(destination, "replacement", 0o600));
    const preserved = try temp.dir.readFileAlloc(io, "remote/invite", arena, .limited(64));
    try std.testing.expectEqualStrings("invite data", preserved);

    const local_dir = try temp.dir.openDir(io, "temp", .{ .iterate = true });
    defer local_dir.close(io);
    var local = local_dir.iterate();
    try std.testing.expect((try local.next(io)) == null);
    const remote_dir = try temp.dir.openDir(io, "remote", .{ .iterate = true });
    defer remote_dir.close(io);
    var remote = remote_dir.iterate();
    try std.testing.expectEqualStrings("invite", (try remote.next(io) orelse return error.MissingInvite).name);
    try std.testing.expect((try remote.next(io)) == null);
}
