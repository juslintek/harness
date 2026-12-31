const std = @import("std");
const builtin = @import("builtin");
const sandbox = @import("../guard/sandbox.zig");
const private_checkout = @import("private_checkout.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

/// SCRUB_KEEP in code/src/server/features/guard/sandbox.ts. Everything else, including every
/// repo-locating GIT_* variable a git hook exports and any credential in the server's own
/// environment, stays out of the agent.
pub fn keepsVariable(key: []const u8) bool {
    const exact = [_][]const u8{ "PATH", "HOME", "USER", "LOGNAME", "SHELL", "LANG", "TERM", "TMPDIR" };
    for (exact) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return std.mem.startsWith(u8, key, "LC_");
}

pub const Extra = struct { key: []const u8, value: []const u8 };

/// The values of every run: git must not page, because the guard treats git log, diff and show
/// as read-only only while no pager runs.
pub const run_env = [_]Extra{
    .{ .key = "GIT_PAGER", .value = "cat" },
    .{ .key = "PAGER", .value = "cat" },
};

pub const Launch = struct {
    argv: []const []const u8,
    env: std.process.Environ.Map,
    cwd: []const u8,
    gpa: Allocator,

    pub fn deinit(launch: *Launch) void {
        for (launch.argv) |arg| launch.gpa.free(arg);
        launch.gpa.free(launch.argv);
        launch.gpa.free(launch.cwd);
        launch.env.deinit();
    }
};

/// `parent` is the server's environment; `extra` is added last and wins, like the `...extra` of
/// scrubEnv. Everything in the result is copied.
pub fn build(
    gpa: Allocator,
    spec: types.Spec,
    repo: []const u8,
    parent: *const std.process.Environ.Map,
    extra: []const Extra,
) Allocator.Error!Launch {
    var env = std.process.Environ.Map.init(gpa);
    errdefer env.deinit();
    var it = parent.iterator();
    while (it.next()) |entry| {
        if (keepsVariable(entry.key_ptr.*)) try env.put(entry.key_ptr.*, entry.value_ptr.*);
    }
    for (extra) |item| try env.put(item.key, item.value);

    const argv = try gpa.alloc([]const u8, spec.argv.len);
    var made: usize = 0;
    errdefer {
        for (argv[0..made]) |arg| gpa.free(arg);
        gpa.free(argv);
    }
    for (spec.argv, argv) |arg, *dst| {
        dst.* = try gpa.dupe(u8, arg);
        made += 1;
    }
    const cwd = try gpa.dupe(u8, repo);
    return .{ .argv = argv, .env = env, .cwd = cwd, .gpa = gpa };
}

const settings_name = "srt.json";

pub fn candidateSandbox(arena: Allocator, srt: []const u8, adapter: []const u8, mcp_stdio: []const u8) !sandbox.Candidate {
    const suffix = "/dist/cli.js";
    if (!std.mem.endsWith(u8, srt, suffix)) return error.InvalidSrtCommand;
    const arch = switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x64",
        else => return error.UnsupportedSandboxLayout,
    };
    const seccomp = try std.fs.path.join(arena, &.{ srt[0 .. srt.len - suffix.len], "vendor/seccomp", arch, "apply-seccomp" });
    return .{ .adapter = adapter, .mcp_stdio = mcp_stdio, .seccomp = seccomp };
}

pub fn buildLinuxSandboxed(
    gpa: Allocator,
    io: std.Io,
    srt_prefix: []const []const u8,
    spec: types.Spec,
    input: sandbox.Input,
    parent: *const std.process.Environ.Map,
    extra: []const Extra,
) !Launch {
    const ready = input.private_checkout_ready orelse return error.MissingPrivateSandboxReadiness;
    if (builtin.os.tag != .linux or std.c.geteuid() == 0) return error.UnsupportedSandboxLayout;
    if (ready.owner.state != .ready or ready.owner.storageMode != .@"linux-srt-v1") return error.MissingPrivateSandboxReadiness;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var launch = try buildSrtLaunch(gpa, arena, srt_prefix, spec, input, parent, extra);
    errdefer launch.deinit();

    const executable = std.Io.Dir.realPathFileAbsoluteAlloc(io, spec.argv[0], arena) catch return error.InvalidAgentCommand;
    if (!std.mem.eql(u8, executable, spec.argv[0])) return error.InvalidAgentCommand;
    const settings = try sandbox.build(io, arena, input);
    const run_dir = try std.Io.Dir.openDirAbsolute(io, input.run_dir, .{ .follow_symlinks = false });
    defer run_dir.close(io);
    if ((try run_dir.stat(io)).permissions.toMode() & 0o7777 != 0o700) return error.UntrustedRunDirectory;
    try writeSrtSettings(io, run_dir, try sandbox.jsonAlloc(arena, settings));
    return launch;
}

fn buildSrtLaunch(
    gpa: Allocator,
    arena: Allocator,
    srt_prefix: []const []const u8,
    spec: types.Spec,
    input: sandbox.Input,
    parent: *const std.process.Environ.Map,
    extra: []const Extra,
) !Launch {
    if (srt_prefix.len == 0 or srt_prefix[0].len <= 1) return error.InvalidSrtCommand;
    private_checkout.validateAbsolutePath(srt_prefix[0]) catch return error.InvalidSrtCommand;
    for (srt_prefix) |arg| {
        if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidSrtCommand;
    }
    if (!std.mem.eql(u8, spec.id, input.agent_id) or spec.argv.len == 0 or spec.argv[0].len <= 1)
        return error.InvalidAgentCommand;
    private_checkout.validateAbsolutePath(spec.argv[0]) catch return error.InvalidAgentCommand;
    if (std.mem.endsWith(u8, spec.argv[0], "/") or std.mem.find(u8, spec.argv[0], "//") != null)
        return error.InvalidAgentCommand;
    for (spec.argv) |arg| {
        if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidAgentCommand;
    }

    const settings_path = try std.fs.path.join(arena, &.{ input.run_dir, settings_name });
    const temp_path = try std.fs.path.join(arena, &.{ input.harness_home, "run-scratch", std.fs.path.basename(input.run_dir) });
    const wrapped = try std.mem.concat(arena, []const u8, &.{ srt_prefix, &.{ "-s", settings_path, "--" }, spec.argv });
    var wrapped_spec = spec;
    wrapped_spec.argv = wrapped;
    var launch = try build(gpa, wrapped_spec, input.worktree, parent, extra);
    errdefer launch.deinit();
    const path = launch.env.get("PATH") orelse return error.InvalidSandboxPath;
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        private_checkout.validateAbsolutePath(dir) catch return error.InvalidSandboxPath;
    }
    if (input.candidate != null and temp_path.len + "/claude-socks-0123456789abcdef.sock".len >= 108)
        return error.SandboxSocketPathTooLong;
    try launch.env.put("HOME", if (input.candidate != null) temp_path else input.user_home);
    try launch.env.put("TMPDIR", if (input.candidate != null) temp_path else "/tmp");
    try launch.env.put("CLAUDE_CODE_TMPDIR", temp_path);
    for (run_env) |entry| try launch.env.put(entry.key, entry.value);
    return launch;
}

fn writeSrtSettings(io: std.Io, run_dir: std.Io.Dir, json: []const u8) !void {
    const permissions: std.Io.File.Permissions = .fromMode(0o600);
    const file = try run_dir.createFile(io, settings_name, .{ .exclusive = true, .permissions = permissions });
    const written: anyerror!void = write: {
        file.setPermissions(io, permissions) catch |err| break :write err;
        break :write file.writeStreamingAll(io, json);
    };
    file.close(io);
    written catch |err| {
        run_dir.deleteFile(io, settings_name) catch return error.SandboxSettingsCleanupFailed;
        return err;
    };
}

const testing = std.testing;

test "launch: only the allow-listed variables survive the scrub" {
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    for ([_][2][]const u8{
        .{ "PATH", "/bin" },           .{ "HOME", "/h" },        .{ "LC_ALL", "C" },
        .{ "GIT_DIR", "/repo" },       .{ "GIT_PAGER", "less" }, .{ "ANTHROPIC_API_KEY", "sk" },
        .{ "HARNESS_RUN_TOKEN", "t" },
    }) |pair| try parent.put(pair[0], pair[1]);
    var launch = try build(testing.allocator, .{ .id = "x", .argv = &.{ "agent", "--acp" } }, "/repo", &parent, &run_env);
    defer launch.deinit();
    try testing.expectEqualStrings("/bin", launch.env.get("PATH").?);
    try testing.expectEqualStrings("C", launch.env.get("LC_ALL").?);
    try testing.expect(launch.env.get("GIT_DIR") == null);
    try testing.expect(launch.env.get("ANTHROPIC_API_KEY") == null);
    try testing.expect(launch.env.get("HARNESS_RUN_TOKEN") == null);
    try testing.expectEqualStrings("cat", launch.env.get("GIT_PAGER").?);
    try testing.expectEqualStrings("cat", launch.env.get("PAGER").?);
    try testing.expectEqual(@as(usize, 2), launch.argv.len);
    try testing.expectEqualStrings("--acp", launch.argv[1]);
    try testing.expectEqualStrings("/repo", launch.cwd);
}

test "launch: allocation failures leave nothing behind" {
    const Run = struct {
        fn run(gpa: Allocator) !void {
            var parent = std.process.Environ.Map.init(testing.allocator);
            defer parent.deinit();
            try parent.put("PATH", "/bin");
            var launch = try build(gpa, .{ .id = "x", .argv = &.{ "a", "b", "c" } }, "/repo", &parent, &run_env);
            launch.deinit();
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.run, .{});
}

test "launch: SRT keeps its policy arguments separate and refuses unsafe launch inputs" {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent = std.process.Environ.Map.init(gpa);
    defer parent.deinit();
    try parent.put("PATH", "/opt/harness/bin:/usr/bin");
    try parent.put("NODE_OPTIONS", "--require /server/only.js");
    const run_id = "01930000-0000-7000-8000-000000000003";
    const input: sandbox.Input = .{
        .run_dir = "/state/runs/" ++ run_id,
        .worktree = "/state/worktrees/" ++ run_id,
        .git_common_dir = "/source/.git",
        .git_worktree_dir = "/state/private-git/" ++ run_id ++ "/repository.git",
        .branch = "harness/" ++ run_id,
        .user_home = "/agent-home",
        .harness_home = "/state",
        .agent_id = "claude",
    };
    const prefix = &.{ "/opt/harness/bin/node", "/opt/harness/lib/srt-cli.js" };
    const spec: types.Spec = .{ .id = "claude", .argv = &.{ "/opt/harness/bin/claude-acp", "--settings", "{\"value\":\"a b\"}" } };
    try testing.expectError(error.MissingPrivateSandboxReadiness, buildLinuxSandboxed(gpa, testing.io, prefix, spec, input, &parent, &.{}));
    try testing.expectError(error.InvalidSrtCommand, buildSrtLaunch(gpa, arena, &.{"srt"}, spec, input, &parent, &.{}));
    for ([_][]const u8{ "claude-acp", "/", "/usr/bin/../bin/claude-acp", "/usr//bin/claude-acp", "/usr/bin/claude-acp/" }) |argv0| {
        const invalid_spec: types.Spec = .{ .id = "claude", .argv = &.{argv0} };
        try testing.expectError(error.InvalidAgentCommand, buildSrtLaunch(gpa, arena, prefix, invalid_spec, input, &parent, &.{}));
    }
    try testing.expectError(error.InvalidSandboxPath, buildSrtLaunch(gpa, arena, prefix, spec, input, &parent, &.{.{ .key = "PATH", .value = ":/usr/bin" }}));
    var launch = try buildSrtLaunch(gpa, arena, prefix, spec, input, &parent, &.{
        .{ .key = "TMPDIR", .value = "/outside" },
        .{ .key = "CLAUDE_CODE_TMPDIR", .value = "/outside" },
        .{ .key = "GIT_PAGER", .value = "less" },
    });
    defer launch.deinit();
    const expected = [_][]const u8{ prefix[0], prefix[1], "-s", input.run_dir ++ "/srt.json", "--", spec.argv[0], spec.argv[1], spec.argv[2] };
    try testing.expectEqual(expected.len, launch.argv.len);
    for (expected, launch.argv) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expectEqualStrings(input.worktree, launch.cwd);
    try testing.expectEqualStrings(input.user_home, launch.env.get("HOME").?);
    try testing.expectEqualStrings("/tmp", launch.env.get("TMPDIR").?);
    try testing.expectEqualStrings("/state/run-scratch/" ++ run_id, launch.env.get("CLAUDE_CODE_TMPDIR").?);
    try testing.expectEqualStrings("cat", launch.env.get("GIT_PAGER").?);
    try testing.expect(launch.env.get("NODE_OPTIONS") == null);

    var isolated = input;
    isolated.candidate = .{ .adapter = spec.argv[0], .mcp_stdio = "/input/mcp", .seccomp = "/input/apply-seccomp" };
    var candidate = try buildSrtLaunch(gpa, arena, prefix, spec, isolated, &parent, &.{});
    defer candidate.deinit();
    try testing.expectEqualStrings("/state/run-scratch/" ++ run_id, candidate.env.get("HOME").?);
    try testing.expectEqualStrings(candidate.env.get("HOME").?, candidate.env.get("TMPDIR").?);
    isolated.harness_home = "/a-long-host-directory/with-another-long-directory/the-harness-home";
    try testing.expectError(error.SandboxSocketPathTooLong, buildSrtLaunch(gpa, arena, prefix, spec, isolated, &parent, &.{}));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeSrtSettings(testing.io, tmp.dir, "{\"policy\":1}");
    try testing.expectError(error.PathAlreadyExists, writeSrtSettings(testing.io, tmp.dir, "{\"policy\":2}"));
    const stat = try tmp.dir.statFile(testing.io, settings_name, .{ .follow_symlinks = false });
    try testing.expectEqual(@as(u16, 0o600), @as(u16, @intCast(stat.permissions.toMode() & 0o7777)));
    const written = try tmp.dir.readFileAlloc(testing.io, settings_name, arena, .limited(256));
    try testing.expectEqualStrings("{\"policy\":1}", written);
}
