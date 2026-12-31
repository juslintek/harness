const std = @import("std");
const build = @import("build.zig");
const proc = @import("proc.zig");
const git_mod = @import("git.zig");
const io = std.testing.io;
const testing = std.testing;

const Fixture = struct {
    temporary: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    repo: []const u8,
    commit: []const u8,
    env: std.process.Environ.Map,

    fn init() !Fixture {
        var temporary = testing.tmpDir(.{});
        errdefer temporary.cleanup();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const allocator = arena.allocator();
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = try allocator.dupe(u8, path_buffer[0..try temporary.dir.realPath(io, &path_buffer)]);
        const repo = try std.fs.path.join(allocator, &.{ root, "repo" });
        for ([_][]const u8{ "repo/code", "repo/ui", "repo/zig", "tools", "versions" }) |path| try temporary.dir.createDirPath(io, path);
        try temporary.dir.writeFile(io, .{ .sub_path = "repo/.gitignore", .data = "node_modules/\ndist/\n" });
        try temporary.dir.writeFile(io, .{ .sub_path = "repo/source", .data = "pinned" });
        var env = std.process.Environ.Map.init(testing.allocator);
        errdefer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        var runner = proc.Runner.init(testing.allocator, io, &env);
        defer runner.cleanup() catch {};
        for ([_][]const []const u8{
            &.{ "/usr/bin/git", "init", "--quiet", "--initial-branch=main", repo },
            &.{ "/usr/bin/git", "add", "." },
            &.{ "/usr/bin/git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--quiet", "-m", "fixture" },
        }) |argv| {
            const captured = try runner.run(allocator, .{ .argv = argv, .cwd = repo });
            try testing.expectEqual(@as(i32, 0), captured.code);
        }
        const git: git_mod.Git = .{ .runner = &runner, .allocator = allocator };
        const commit = try git.headSha(repo);
        const bun = try std.fmt.allocPrint(allocator,
            \\#!/bin/sh
            \\printf 'bun:%s:%s\n' "$PWD" "$*" >> '{s}/commands'
            \\if [ "$(basename "$PWD")" = code ]; then
            \\  mkdir -p node_modules/.bin node_modules/package
            \\  printf '#!/bin/sh\nprintf retained-adapter' > node_modules/package/adapter
            \\  chmod 755 node_modules/package/adapter
            \\  ln -sf ../package/adapter node_modules/.bin/adapter
            \\else
            \\  mkdir -p dist
            \\  printf '<html>retained UI</html>' > dist/index.html
            \\fi
            \\if [ -f '{s}/fail-check' ] && [ "$*" = 'run check' ]; then echo fixture-check-error >&2; exit 23; fi
            \\
        , .{ root, root });
        try writeExecutable(temporary.dir, "tools/bun", bun);
        const zig = try std.fmt.allocPrint(allocator,
            \\#!/bin/sh
            \\printf 'zig:%s\n' "$*" >> '{s}/commands'
            \\for arg in "$@"; do if [ "$previous" = --prefix ]; then prefix="$arg"; fi; previous="$arg"; done
            \\if [ -n "$prefix" ]; then
            \\ mkdir -p "$prefix/bin"
            \\ chmod 755 "$prefix/bin"
            \\ cp '{s}/candidate' "$prefix/bin/harness"
            \\ cp '{s}/candidate' "$prefix/bin/harness-hook"
            \\ cp '{s}/candidate' "$prefix/bin/harness-mcp-stdio"
            \\ if [ -f '{s}/dirty-build' ]; then printf dirty > ../source; fi
            \\fi
            \\
        , .{ root, root, root, root, root });
        try writeExecutable(temporary.dir, "tools/zig", zig);
        var fixture: Fixture = .{ .temporary = temporary, .arena = arena, .root = root, .repo = repo, .commit = commit, .env = env };
        try fixture.metadata("zig", commit, true);
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.env.deinit();
        self.arena.deinit();
        self.temporary.cleanup();
    }

    fn metadata(self: *Fixture, backend: []const u8, commit: []const u8, fresh: bool) !void {
        const script = try std.fmt.allocPrint(self.arena.allocator(), "#!/bin/sh\nprintf '%s\\n' '{{\"backend\":\"{s}\",\"version\":\"fixture-v1\",\"commit\":\"{s}\",\"freshLinuxRuns\":{s}}}'\n", .{ backend, commit, if (fresh) "true" else "false" });
        try writeExecutable(self.temporary.dir, "candidate", script);
    }

    fn builder(self: *Fixture, runner: *proc.Runner) !build.Builder {
        const allocator = self.arena.allocator();
        return .{
            .runner = runner,
            .allocator = testing.allocator,
            .git = .{ .runner = runner, .allocator = testing.allocator },
            .bun = try std.fs.path.join(allocator, &.{ self.root, "tools/bun" }),
            .zig = try std.fs.path.join(allocator, &.{ self.root, "tools/zig" }),
        };
    }

    fn options(self: *Fixture) !build.Options {
        return .{ .worktree = self.repo, .commit = self.commit, .version_directory = try std.fs.path.join(self.arena.allocator(), &.{ self.root, "versions/candidate" }), .fresh_linux_runs = true };
    }
};

fn writeExecutable(directory: std.Io.Dir, path: []const u8, contents: []const u8) !void {
    const file = try directory.createFile(io, path, .{ .permissions = .fromMode(0o755) });
    defer file.close(io);
    var writer_buffer: [1024]u8 = undefined;
    var writer = file.writer(io, &writer_buffer);
    try writer.interface.writeAll(contents);
    try writer.interface.flush();
}

test "selfupdate build: complete retained bundle survives checkout deletion" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = proc.Runner.init(testing.allocator, io, &fixture.env);
    defer runner.cleanup() catch {};
    var builder = try fixture.builder(&runner);
    defer builder.deinit();
    const options = try fixture.options();
    const bundle = try builder.build(options);
    defer bundle.deinit(testing.allocator);
    const installed_bin = try std.Io.Dir.cwd().statFile(io, try std.fs.path.join(fixture.arena.allocator(), &.{ bundle.directory, "bin" }), .{ .follow_symlinks = false });
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), installed_bin.permissions.toMode() & 0o7777);
    try testing.expectEqualStrings("fixture-v1", bundle.version);
    const commands = try fixture.temporary.dir.readFileAlloc(io, "commands", fixture.arena.allocator(), .limited(16384));
    try testing.expect(std.mem.find(u8, commands, "install --frozen-lockfile") != null);
    try testing.expect(std.mem.find(u8, commands, "zig:fmt --check src build.zig") != null);
    try testing.expect(std.mem.find(u8, commands, "zig:build test -Doptimize=ReleaseSafe -Dcommit=") != null);
    try testing.expect(std.mem.find(u8, commands, "-Dfresh-linux-runs=true --prefix") != null);
    try std.Io.Dir.cwd().deleteTree(io, fixture.repo);
    for ([_][]const u8{ bundle.executable, bundle.hook, bundle.mcp_helper }) |path| {
        const captured = try runner.run(fixture.arena.allocator(), .{ .argv = &.{ path, "version", "--json" }, .cwd = bundle.directory });
        try testing.expectEqual(@as(i32, 0), captured.code);
        const version = try build.validateMetadata(testing.allocator, captured.stdout, fixture.commit, true);
        defer testing.allocator.free(version);
    }
    const adapter = try std.fs.path.join(fixture.arena.allocator(), &.{ bundle.adapters, ".bin/adapter" });
    const captured = try runner.run(fixture.arena.allocator(), .{ .argv = &.{adapter}, .cwd = bundle.directory });
    try testing.expectEqualStrings("retained-adapter", captured.stdout);
    const html = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(fixture.arena.allocator(), &.{ bundle.ui, "index.html" }), fixture.arena.allocator(), .limited(1024));
    try testing.expectEqualStrings("<html>retained UI</html>", html);
    try testing.expectError(error.BuildAlreadyStarted, builder.build(options));
}

test "selfupdate build: rejects backend commit and build setting mismatch" {
    for ([_]u8{ 0, 1, 2 }) |mismatch| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.metadata(if (mismatch == 0) "bun" else "zig", if (mismatch == 1) "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" else fixture.commit, mismatch != 2);
        var runner = proc.Runner.init(testing.allocator, io, &fixture.env);
        defer runner.cleanup() catch {};
        var builder = try fixture.builder(&runner);
        defer builder.deinit();
        const expected = switch (mismatch) {
            0 => error.CandidateBackendMismatch,
            1 => error.CandidateCommitMismatch,
            else => error.CandidateBuildSettingMismatch,
        };
        try testing.expectError(expected, builder.build(try fixture.options()));
        try testing.expect(builder.owned_directory != null);
        _ = try std.Io.Dir.cwd().statFile(io, builder.owned_directory.?, .{});
    }
}

test "selfupdate build: dirty build is rejected before candidate execution" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "dirty-build", .data = "" });
    var runner = proc.Runner.init(testing.allocator, io, &fixture.env);
    defer runner.cleanup() catch {};
    var builder = try fixture.builder(&runner);
    defer builder.deinit();
    try testing.expectError(error.DirtyWorktree, builder.build(try fixture.options()));
    try testing.expectEqualStrings("build native", builder.failure.step);
}

test "selfupdate build: failed check reports exit and bounded diagnostic" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "fail-check", .data = "" });
    var runner = proc.Runner.init(testing.allocator, io, &fixture.env);
    defer runner.cleanup() catch {};
    var builder = try fixture.builder(&runner);
    defer builder.deinit();
    try testing.expectError(error.BuildCommandFailed, builder.build(try fixture.options()));
    try testing.expectEqual(@as(?i32, 23), builder.failure.code);
    try testing.expectEqualStrings("fixture-check-error\n", builder.failure.stderrText());
}

test "selfupdate build: rejects existing output and output overlapping checkout" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = proc.Runner.init(testing.allocator, io, &fixture.env);
    defer runner.cleanup() catch {};
    var builder = try fixture.builder(&runner);
    defer builder.deinit();
    var options = try fixture.options();
    options.version_directory = try std.fs.path.join(fixture.arena.allocator(), &.{ fixture.repo, "bundle" });
    try testing.expectError(error.OverlappingPaths, builder.build(options));
    options = try fixture.options();
    try std.Io.Dir.cwd().createDir(io, options.version_directory, .default_dir);
    try testing.expectError(error.PathAlreadyExists, builder.build(options));
    try testing.expect(builder.owned_directory == null);
}

test "selfupdate build: copying rejects symlink escapes and retains no external data" {
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDir(io, "source", .default_dir);
    try temporary.dir.writeFile(io, .{ .sub_path = "secret", .data = "outside" });
    try temporary.dir.symLink(io, "../secret", "source/escape", .{});
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try temporary.dir.realPath(io, &path_buffer)];
    const source = try std.fs.path.join(testing.allocator, &.{ root, "source" });
    defer testing.allocator.free(source);
    const destination = try std.fs.path.join(testing.allocator, &.{ root, "retained" });
    defer testing.allocator.free(destination);
    try testing.expectError(error.BundleSymlinkEscape, build.copyTree(testing.allocator, io, source, destination));
    try testing.expectError(error.FileNotFound, temporary.dir.statFile(io, "retained/escape", .{}));
}

test "selfupdate build: directory ownership acquisition failure never claims cleanup" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = proc.Runner.init(testing.allocator, io, &fixture.env);
    defer runner.cleanup() catch {};
    var builder = try fixture.builder(&runner);
    defer builder.deinit();
    const options = try fixture.options();
    try std.Io.Dir.cwd().createDir(io, options.version_directory, .fromMode(0o700));
    builder.owned_directory = try testing.allocator.dupe(u8, options.version_directory);
    try testing.expectError(error.BundleOwnershipUnknown, builder.cleanup());
    try testing.expect(builder.owned_directory != null);
    try testing.expect(builder.owner == null);
    _ = try std.Io.Dir.cwd().statFile(io, options.version_directory, .{ .follow_symlinks = false });
}

test "selfupdate build: metadata parser rejects incomplete malformed and duplicate fields" {
    const pin = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    for ([_][]const u8{ "{}", "null", "[]", "not JSON", "{\"backend\":\"zig\",\"backend\":\"bun\"}" }) |encoded| try testing.expectError(error.InvalidCandidateMetadata, build.validateMetadata(testing.allocator, encoded, pin, false));
}

test "selfupdate build: failed artifact cleanup retains ownership and replacement directory" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "fail-check", .data = "" });
    var runner = proc.Runner.init(testing.allocator, io, &fixture.env);
    defer runner.cleanup() catch {};
    var builder = try fixture.builder(&runner);
    defer builder.deinit();
    const options = try fixture.options();
    try testing.expectError(error.BuildCommandFailed, builder.build(options));
    runner.pending = .{ .cause = error.FixturePending };
    try testing.expectError(error.ProcessCleanupPending, builder.cleanup());
    runner.pending = null;
    try fixture.temporary.dir.rename("versions/candidate", fixture.temporary.dir, "versions/original", io);
    try fixture.temporary.dir.createDir(io, "versions/candidate", .default_dir);
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "versions/candidate/foreign-marker", .data = "preserved" });
    try testing.expectError(error.WorktreeIdentityChanged, builder.cleanup());
    try testing.expect(builder.owner != null);
    _ = try fixture.temporary.dir.statFile(io, "versions/candidate/foreign-marker", .{});
    try fixture.temporary.dir.deleteFile(io, "versions/candidate/foreign-marker");
    try fixture.temporary.dir.deleteDir(io, "versions/candidate");
    try fixture.temporary.dir.rename("versions/original", fixture.temporary.dir, "versions/candidate", io);
    try builder.cleanup();
    try builder.cleanup();
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.statFile(io, "versions/candidate", .{}));
}

test "selfupdate build: cancellation and dirty input stop before build tools" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = proc.Runner.init(testing.allocator, io, &fixture.env);
    defer runner.cleanup() catch {};
    var builder = try fixture.builder(&runner);
    defer builder.deinit();
    var abort: std.Io.Event = .unset;
    abort.set(io);
    builder.abort = &abort;
    try testing.expectError(error.Canceled, builder.build(try fixture.options()));
    builder.abort = null;
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "repo/untracked", .data = "dirty" });
    try testing.expectError(error.DirtyWorktree, builder.build(try fixture.options()));
    try testing.expect(builder.owner == null);
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.statFile(io, "commands", .{}));
}
