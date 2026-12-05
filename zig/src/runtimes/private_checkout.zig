const std = @import("std");
const raw_process = @import("raw_process.zig");

pub const Error = error{
    InvalidRunId,
    InvalidPath,
    OverlappingPaths,
    InvalidTrustedGit,
    GitCommandFailed,
    GitTimeout,
    GitCanceled,
    GitStdoutTooLong,
    GitStderrTooLong,
    GitCleanupFailed,
    GitCleanupPending,
    InvalidFilesystemContext,
    SourceGitIdentityPending,
    UntrustedFilesystemEntry,
    NonemptyTemplate,
};

const output_limit = 1024 * 1024;

pub const TrustedGit = struct {
    executable: []const u8,
    upload_pack: []const u8,
    exec_path: []const u8,
    home: []const u8,
    xdg_config_home: []const u8,
    temp_dir: []const u8,
    template_dir: []const u8,

    pub fn validate(git: TrustedGit) Error!void {
        const paths = .{ git.executable, git.upload_pack, git.exec_path, git.home, git.xdg_config_home, git.temp_dir, git.template_dir };
        inline for (paths) |path| {
            validateAbsolutePath(path) catch return error.InvalidTrustedGit;
            if (path.len == 1) return error.InvalidTrustedGit;
        }
        for (git.upload_pack) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '/' and ch != '.' and ch != '_' and ch != '-') return error.InvalidTrustedGit;
        }
        if (std.mem.indexOfScalar(u8, git.executable, '\n') != null or
            std.mem.indexOfScalar(u8, git.upload_pack, '\n') != null or
            std.mem.indexOfScalar(u8, git.exec_path, '\n') != null) return error.InvalidTrustedGit;
    }

    fn environment(git: TrustedGit, allocator: std.mem.Allocator) !std.process.Environ.Map {
        try git.validate();
        var env = std.process.Environ.Map.init(allocator);
        errdefer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("HOME", git.home);
        try env.put("XDG_CONFIG_HOME", git.xdg_config_home);
        try env.put("TMPDIR", git.temp_dir);
        try env.put("LANG", "C");
        try env.put("LC_ALL", "C");
        try env.put("GIT_EXEC_PATH", git.exec_path);
        try env.put("GIT_CONFIG_NOSYSTEM", "1");
        try env.put("GIT_CONFIG_SYSTEM", "/dev/null");
        try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
        try env.put("GIT_CONFIG_COUNT", "0");
        try env.put("GIT_TERMINAL_PROMPT", "0");
        try env.put("GIT_PAGER", "cat");
        try env.put("GIT_ALLOW_PROTOCOL", "file");
        return env;
    }

    pub fn cloneLocal(git: TrustedGit, allocator: std.mem.Allocator, io: std.Io, source: []const u8, checkout: []const u8, private_git: []const u8, empty_template: []const u8) !CloneOutcome {
        try git.validate();
        try validateAbsolutePath(source);
        try validateAbsolutePath(checkout);
        try validateAbsolutePath(private_git);
        try validateAbsolutePath(empty_template);
        if (overlaps(checkout, source) or overlaps(checkout, private_git) or overlaps(checkout, empty_template) or
            overlaps(source, private_git) or overlaps(source, empty_template) or overlaps(private_git, empty_template)) return error.OverlappingPaths;

        var env = try git.environment(allocator);
        defer env.deinit();
        const template_arg = try std.fmt.allocPrint(allocator, "--template={s}", .{empty_template});
        defer allocator.free(template_arg);
        const upload_arg = try std.fmt.allocPrint(allocator, "--upload-pack={s}", .{git.upload_pack});
        defer allocator.free(upload_arg);
        const args = [_][]const u8{
            git.executable, "-c",         "protocol.allow=never", "-c",                      "protocol.file.allow=always",
            "clone",        "--no-local", "--no-checkout",        "--no-recurse-submodules", "--separate-git-dir",
            private_git,    template_arg, upload_arg,             "--",                      source,
            checkout,
        };
        const outcome = raw_process.run(allocator, io, .{
            .argv = &args,
            .cwd = git.home,
            .env = &env,
            .stdout_limit = output_limit,
            .stderr_limit = output_limit,
            .timeout = .{ .raw = .fromMilliseconds(30_000), .clock = .awake },
        });
        const run = switch (outcome) {
            .completed => |result| result,
            .failed => |failure| {
                return .{ .failed = failure };
            },
        };
        defer allocator.free(run.stdout);
        defer allocator.free(run.stderr);
        switch (run.term) {
            .exited => |code| if (code != 0) return .{ .failed = .{ .cause = error.GitCommandFailed } },
            else => return .{ .failed = .{ .cause = error.GitCommandFailed } },
        }
        return .completed;
    }
};

pub const CloneOutcome = union(enum) {
    completed,
    failed: raw_process.Failure,
};

pub const Layout = struct {
    checkout_path: []const u8,
    private_git_dir: []const u8,
    controls_path: []const u8,

    pub fn deinit(paths: Layout, allocator: std.mem.Allocator) void {
        allocator.free(paths.checkout_path);
        allocator.free(paths.private_git_dir);
        allocator.free(paths.controls_path);
    }
};

pub const FilesystemContextInput = struct {
    canonical_home: []const u8,
    source_worktree: []const u8,
    source_git_dir: ?[]const u8 = null,
    protected_roots: []const []const u8,
    owner_id: []const u8,
    trusted_git: TrustedGit,
};

pub const CanonicalContext = struct {
    home: []const u8,
    source_worktree: []const u8,
    source_git_dir: ?[]const u8,
    checkout_path: []const u8,
    private_git_dir: []const u8,
    controls_path: []const u8,
    git_executable: []const u8,
    upload_pack: []const u8,
    git_exec_path: []const u8,
    git_home: []const u8,
    xdg_config_home: []const u8,
    temp_dir: []const u8,
    empty_template: []const u8,

    pub fn deinit(context: CanonicalContext, allocator: std.mem.Allocator) void {
        inline for (.{ context.home, context.source_worktree, context.checkout_path, context.private_git_dir, context.controls_path, context.git_executable, context.upload_pack, context.git_exec_path, context.git_home, context.xdg_config_home, context.temp_dir, context.empty_template }) |path| allocator.free(path);
        if (context.source_git_dir) |path| allocator.free(path);
    }
};

pub fn canonicalContext(allocator: std.mem.Allocator, io: std.Io, input: FilesystemContextInput) !CanonicalContext {
    try validateRunId(input.owner_id);
    try validateAbsolutePath(input.canonical_home);
    try validateAbsolutePath(input.source_worktree);
    if (input.source_git_dir) |path| try validateAbsolutePath(path) else return error.SourceGitIdentityPending;
    try input.trusted_git.validate();
    inline for (.{ input.trusted_git.exec_path, input.trusted_git.home, input.trusted_git.xdg_config_home, input.trusted_git.temp_dir, input.trusted_git.template_dir }) |path| try requireNoSymlinkComponents(io, path);

    const home = try canonicalExisting(allocator, io, input.canonical_home, .directory, false);
    errdefer allocator.free(home);
    const source = try canonicalExisting(allocator, io, input.source_worktree, .directory, false);
    errdefer allocator.free(source);
    const source_git = try canonicalExisting(allocator, io, input.source_git_dir.?, .directory, false);
    errdefer allocator.free(source_git);
    const git_executable = try canonicalExisting(allocator, io, input.trusted_git.executable, .file, true);
    errdefer allocator.free(git_executable);
    const upload_pack = try canonicalExisting(allocator, io, input.trusted_git.upload_pack, .file, true);
    errdefer allocator.free(upload_pack);
    const git_exec_path = try canonicalExisting(allocator, io, input.trusted_git.exec_path, .directory, false);
    errdefer allocator.free(git_exec_path);
    const git_home = try canonicalExisting(allocator, io, input.trusted_git.home, .directory, false);
    errdefer allocator.free(git_home);
    const xdg = try canonicalExisting(allocator, io, input.trusted_git.xdg_config_home, .directory, false);
    errdefer allocator.free(xdg);
    const temp = try canonicalExisting(allocator, io, input.trusted_git.temp_dir, .directory, false);
    errdefer allocator.free(temp);
    const template = try canonicalExisting(allocator, io, input.trusted_git.template_dir, .directory, false);
    errdefer allocator.free(template);

    try requireExecutable(io, git_executable);
    try requireExecutable(io, upload_pack);
    try requireEmptyDirectory(io, template);
    var paths = try layout(allocator, home, input.owner_id);
    errdefer paths.deinit(allocator);
    try validateDerivedParents(allocator, io, home, paths);
    const writable = .{ paths.checkout_path, paths.private_git_dir, paths.controls_path };
    inline for (writable) |path| {
        if (overlaps(path, source) or overlaps(path, source_git) or overlaps(path, git_exec_path) or overlaps(path, git_home) or overlaps(path, xdg) or overlaps(path, temp) or overlaps(path, template) or overlaps(path, git_executable) or overlaps(path, upload_pack)) return error.OverlappingPaths;
        for (input.protected_roots) |protected| {
            try validateAbsolutePath(protected);
            const canonical = try canonicalExisting(allocator, io, protected, null, false);
            defer allocator.free(canonical);
            if (overlaps(path, canonical)) return error.OverlappingPaths;
        }
    }
    return .{
        .home = home,
        .source_worktree = source,
        .source_git_dir = source_git,
        .checkout_path = paths.checkout_path,
        .private_git_dir = paths.private_git_dir,
        .controls_path = paths.controls_path,
        .git_executable = git_executable,
        .upload_pack = upload_pack,
        .git_exec_path = git_exec_path,
        .git_home = git_home,
        .xdg_config_home = xdg,
        .temp_dir = temp,
        .empty_template = template,
    };
}

fn canonicalExisting(allocator: std.mem.Allocator, io: std.Io, path: []const u8, expected: ?std.Io.File.Kind, allow_final_symlink: bool) ![]u8 {
    const resolved = try std.Io.Dir.realPathFileAbsoluteAlloc(io, path, allocator);
    defer allocator.free(resolved);
    if (expected) |kind| {
        const stat = try std.Io.Dir.cwd().statFile(io, resolved, .{ .follow_symlinks = false });
        if (stat.kind != kind) return error.UntrustedFilesystemEntry;
    }
    _ = allow_final_symlink;
    try requireNoSymlinkComponents(io, resolved);
    return allocator.dupe(u8, resolved);
}

fn requireNoSymlinkComponents(io: std.Io, path: []const u8) !void {
    var prefix: [std.Io.Dir.max_path_bytes]u8 = undefined;
    prefix[0] = '/';
    var prefix_len: usize = 1;
    var components = std.mem.tokenizeScalar(u8, path[1..], '/');
    while (components.next()) |component| {
        if (prefix_len > 1) {
            if (prefix_len == prefix.len) return error.InvalidPath;
            prefix[prefix_len] = '/';
            prefix_len += 1;
        }
        if (component.len > prefix.len - prefix_len) return error.InvalidPath;
        @memcpy(prefix[prefix_len .. prefix_len + component.len], component);
        prefix_len += component.len;
        const stat = try std.Io.Dir.cwd().statFile(io, prefix[0..prefix_len], .{ .follow_symlinks = false });
        if (stat.kind == .sym_link) return error.UntrustedFilesystemEntry;
    }
}

fn requireExecutable(io: std.Io, path: []const u8) !void {
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.permissions.toMode() & 0o111 == 0) return error.UntrustedFilesystemEntry;
}

fn requireEmptyDirectory(io: std.Io, path: []const u8) !void {
    var dir = try std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true });
    defer dir.close(io);
    var iter = dir.iterateAssumeFirstIteration();
    if (try iter.next(io) != null) return error.NonemptyTemplate;
}

fn validateDerivedParents(allocator: std.mem.Allocator, io: std.Io, home: []const u8, paths: Layout) !void {
    for ([_][]const u8{ "worktrees", "private-git" }) |leaf| {
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ home, leaf });
        defer allocator.free(path);
        const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (stat.kind != .directory) return error.UntrustedFilesystemEntry;
        try requireNoSymlinkComponents(io, path);
    }
    const owner_worktree = try std.fmt.allocPrint(allocator, "{s}/worktrees/{s}", .{ home, std.fs.path.basename(paths.checkout_path) });
    defer allocator.free(owner_worktree);
    const owner_private = try std.fmt.allocPrint(allocator, "{s}/private-git/{s}", .{ home, std.fs.path.basename(paths.checkout_path) });
    defer allocator.free(owner_private);
    for ([_][]const u8{ owner_worktree, owner_private, paths.checkout_path, paths.private_git_dir, paths.controls_path }) |path| {
        _ = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        return error.UntrustedFilesystemEntry;
    }
}

pub fn validateRunId(run_id: []const u8) Error!void {
    if (run_id.len != 36) return error.InvalidRunId;
    for (run_id, 0..) |ch, index| {
        if (index == 8 or index == 13 or index == 18 or index == 23) {
            if (ch != '-') return error.InvalidRunId;
        } else if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) {
            return error.InvalidRunId;
        }
    }
}

pub fn validateAbsolutePath(path: []const u8) Error!void {
    if (path.len == 0 or path[0] != '/' or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    if (std.mem.eql(u8, path, "/")) return;
    var components = std.mem.tokenizeScalar(u8, path[1..], '/');
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return error.InvalidPath;
    }
}

pub fn overlaps(a: []const u8, b: []const u8) bool {
    return pathPrefix(a, b) or pathPrefix(b, a);
}

fn pathPrefix(parent: []const u8, child: []const u8) bool {
    if (parent.len == 0) return false;
    if (parent.len > child.len or !std.mem.startsWith(u8, child, parent)) return false;
    return parent.len == child.len or parent[parent.len - 1] == '/' or child[parent.len] == '/';
}

pub fn layout(allocator: std.mem.Allocator, canonical_home: []const u8, owner_id: []const u8) !Layout {
    try validateAbsolutePath(canonical_home);
    try validateRunId(owner_id);
    const root = std.mem.trimEnd(u8, canonical_home, "/");
    const checkout_path = try std.fmt.allocPrint(allocator, "{s}/worktrees/{s}", .{ root, owner_id });
    errdefer allocator.free(checkout_path);
    const private_git_dir = try std.fmt.allocPrint(allocator, "{s}/private-git/{s}/repository.git", .{ root, owner_id });
    errdefer allocator.free(private_git_dir);
    const controls_path = try std.fmt.allocPrint(allocator, "{s}/private-git/{s}/controls", .{ root, owner_id });
    return .{ .checkout_path = checkout_path, .private_git_dir = private_git_dir, .controls_path = controls_path };
}

test "private checkout: validates strict lowercase run UUIDs" {
    try std.testing.expectError(error.InvalidRunId, validateRunId("../../bad"));
    try std.testing.expectError(error.InvalidRunId, validateRunId("018E1234-5678-7abc-8def-0123456789ab"));
    try validateRunId("018e1234-5678-7abc-8def-0123456789ab");
}

test "private checkout: path overlap uses component boundaries" {
    try std.testing.expect(overlaps("/a/b", "/a/b/c"));
    try std.testing.expect(overlaps("/a/b", "/a/b"));
    try std.testing.expect(!overlaps("/a/b", "/a/bc"));
    try std.testing.expect(!overlaps("", "/a"));
    try std.testing.expect(!overlaps("/a", ""));
    try std.testing.expect(!overlaps("", ""));
}

test "private checkout: layout is deterministic and keeps controls outside checkout" {
    const allocator = std.testing.allocator;
    var paths = try layout(allocator, "/srv/harness", "018e1234-5678-7abc-8def-0123456789ab");
    defer paths.deinit(allocator);
    try std.testing.expectEqualStrings("/srv/harness/worktrees/018e1234-5678-7abc-8def-0123456789ab", paths.checkout_path);
    try std.testing.expectEqualStrings("/srv/harness/private-git/018e1234-5678-7abc-8def-0123456789ab/repository.git", paths.private_git_dir);
    try std.testing.expect(!overlaps(paths.checkout_path, paths.controls_path));
}

test "private checkout: layout frees earlier paths when a later allocation fails" {
    for (0..3) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        try std.testing.expectError(error.OutOfMemory, layout(failing.allocator(), "/srv/harness", "018e1234-5678-7abc-8def-0123456789ab"));
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try std.testing.expectEqual(failing.allocations, failing.deallocations);
    }
}

test "private checkout: validates canonical filesystem context before trusted Git clone" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base);
    const root = try std.fmt.allocPrint(allocator, "{s}/fixture with spaces", .{base[0..base_len]});
    defer allocator.free(root);
    const source = try std.fmt.allocPrint(allocator, "{s}/source repo", .{root});
    defer allocator.free(source);
    const checkout = try std.fmt.allocPrint(allocator, "{s}/worker tree", .{root});
    defer allocator.free(checkout);
    const private_git = try std.fmt.allocPrint(allocator, "{s}/private.git", .{root});
    defer allocator.free(private_git);
    const overflow_checkout = try std.fmt.allocPrint(allocator, "{s}/worker tree overflow", .{root});
    defer allocator.free(overflow_checkout);
    const overflow_private_git = try std.fmt.allocPrint(allocator, "{s}/private overflow.git", .{root});
    defer allocator.free(overflow_private_git);
    const template = try std.fmt.allocPrint(allocator, "{s}/empty-template", .{root});
    defer allocator.free(template);
    const trace = try std.fmt.allocPrint(allocator, "{s}/trace", .{root});
    defer allocator.free(trace);
    const tools_dir = try std.fmt.allocPrint(allocator, "{s}/trusted-tools", .{base[0..base_len]});
    defer allocator.free(tools_dir);
    const client = try std.fmt.allocPrint(allocator, "{s}/client", .{tools_dir});
    defer allocator.free(client);
    const upload = try std.fmt.allocPrint(allocator, "{s}/upload-pack", .{tools_dir});
    defer allocator.free(upload);
    const sentinel = try std.fmt.allocPrint(allocator, "{s}/sentinel-ran", .{root});
    defer allocator.free(sentinel);
    const hook_script_path = try std.fmt.allocPrint(allocator, "{s}/sentinel", .{root});
    defer allocator.free(hook_script_path);
    try tmp.dir.createDirPath(io, "fixture with spaces/empty-template");
    try tmp.dir.createDirPath(io, "fixture with spaces/source repo");
    try tmp.dir.createDirPath(io, "trusted-tools");
    const git_exec = try allocator.dupe(u8, "/usr/bin/git");
    defer allocator.free(git_exec);
    try testGit(allocator, io, git_exec, &.{ "init", "--quiet", "--", source });
    try testGit(allocator, io, git_exec, &.{ "-C", source, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "base" });
    const sentinel_script = try std.fmt.allocPrint(allocator, "#!/bin/sh\ntouch '{s}'\n", .{sentinel});
    defer allocator.free(sentinel_script);
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture with spaces/sentinel", .data = sentinel_script });
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture with spaces/post-checkout", .data = sentinel_script });
    try testGit(allocator, io, "/bin/chmod", &.{ "+x", hook_script_path });
    try testGit(allocator, io, "/bin/sh", &.{hook_script_path});
    const sentinel_proof = try tmp.dir.readFileAlloc(io, "fixture with spaces/sentinel-ran", allocator, .limited(1));
    defer allocator.free(sentinel_proof);
    try std.testing.expectEqual(@as(usize, 0), sentinel_proof.len);
    try tmp.dir.deleteFile(io, "fixture with spaces/sentinel-ran");
    const checkout_hook = try std.fmt.allocPrint(allocator, "{s}/post-checkout", .{root});
    defer allocator.free(checkout_hook);
    try testGit(allocator, io, "/bin/chmod", &.{ "+x", checkout_hook });
    try testGit(allocator, io, git_exec, &.{ "-C", source, "config", "core.hooksPath", root });
    try testGit(allocator, io, git_exec, &.{ "-C", source, "config", "core.fsmonitor", hook_script_path });
    const source_config_before = try tmp.dir.readFileAlloc(io, "fixture with spaces/source repo/.git/config", allocator, .limited(4096));
    defer allocator.free(source_config_before);

    const client_script = try std.fmt.allocPrint(allocator, "#!/bin/sh\nprintf 'client\\nclient-pid:%s\\n' \"$$\" >> '{s}'\nenv | sed 's/=.*//' >> '{s}'\nfor arg do printf 'argv:%s\\n' \"$arg\" >> '{s}'; done\nexec /usr/bin/git \"$@\"\n", .{ trace, trace, trace });
    defer allocator.free(client_script);
    const upload_script = try std.fmt.allocPrint(allocator, "#!/bin/sh\nprintf 'upload-pack\\nupload-pack-pid:%s\\n' \"$$\" >> '{s}'\nenv | sed 's/=.*//' >> '{s}'\nif [ -f '{s}/overflow-upload' ]; then sleep 30 >/dev/null 2>&1 & printf 'upload-descendant-pid:%s\\n' \"$!\" >> '{s}'; /usr/bin/head -c 1048577 /dev/zero >&2; fi\nexec /usr/bin/git-upload-pack \"$@\"\n", .{ trace, trace, root, trace });
    defer allocator.free(upload_script);
    try tmp.dir.writeFile(io, .{ .sub_path = "trusted-tools/client", .data = client_script });
    try tmp.dir.writeFile(io, .{ .sub_path = "trusted-tools/upload-pack", .data = upload_script });
    try testGit(allocator, io, "/bin/chmod", &.{ "+x", client, upload });

    var git = TrustedGit{
        .executable = client,
        .upload_pack = upload,
        .exec_path = "/Applications/Xcode.app/Contents/Developer/usr/libexec/git-core",
        .home = tools_dir,
        .xdg_config_home = tools_dir,
        .temp_dir = tools_dir,
        .template_dir = template,
    };
    const source_git_dir = try std.fmt.allocPrint(allocator, "{s}/.git", .{source});
    defer allocator.free(source_git_dir);
    const valid_context = FilesystemContextInput{
        .canonical_home = root,
        .source_worktree = source,
        .source_git_dir = source_git_dir,
        .protected_roots = &.{},
        .owner_id = "018e1234-5678-7abc-8def-0123456789ab",
        .trusted_git = git,
    };
    var invalid_context = valid_context;
    invalid_context.owner_id = "018E1234-5678-7abc-8def-0123456789ab";
    try std.testing.expectError(error.InvalidRunId, canonicalContext(allocator, io, invalid_context));
    try expectMissing(tmp.dir, io, "fixture with spaces/trace");
    var canonical = try canonicalContext(allocator, io, valid_context);
    defer canonical.deinit(allocator);
    try std.testing.expectEqualStrings(root, canonical.home);
    try std.testing.expectEqualStrings(source, canonical.source_worktree);
    try std.testing.expectEqualStrings(client, canonical.git_executable);
    try std.testing.expectEqualStrings(upload, canonical.upload_pack);
    try std.testing.expectEqualStrings(template, canonical.empty_template);
    try std.testing.expectEqualStrings("/worktrees/018e1234-5678-7abc-8def-0123456789ab", canonical.checkout_path[root.len..]);
    try std.testing.expect(!overlaps(canonical.checkout_path, canonical.controls_path));
    try expectMissing(std.Io.Dir.cwd(), io, canonical.checkout_path);
    const alias = try std.fmt.allocPrint(allocator, "{s}/home-alias", .{base[0..base_len]});
    defer allocator.free(alias);
    try std.Io.Dir.symLinkAbsolute(io, root, alias, .{});
    var alias_context_input = valid_context;
    alias_context_input.canonical_home = alias;
    var alias_context = try canonicalContext(allocator, io, alias_context_input);
    defer alias_context.deinit(allocator);
    try std.testing.expectEqualStrings(root, alias_context.home);
    var colliding_context = valid_context;
    colliding_context.source_worktree = root;
    try std.testing.expectError(error.OverlappingPaths, canonicalContext(allocator, io, colliding_context));
    const worktrees = try std.fmt.allocPrint(allocator, "{s}/worktrees", .{root});
    defer allocator.free(worktrees);
    try std.Io.Dir.createDirAbsolute(io, worktrees, .default_dir);
    colliding_context = valid_context;
    colliding_context.protected_roots = &.{worktrees};
    try std.testing.expectError(error.OverlappingPaths, canonicalContext(allocator, io, colliding_context));
    const owner_tree = try std.fmt.allocPrint(allocator, "{s}/worktrees/{s}", .{ root, valid_context.owner_id });
    defer allocator.free(owner_tree);
    try std.Io.Dir.symLinkAbsolute(io, source, owner_tree, .{});
    try std.testing.expectError(error.UntrustedFilesystemEntry, canonicalContext(allocator, io, valid_context));
    try std.Io.Dir.cwd().deleteFile(io, owner_tree);
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture with spaces/empty-template/marker", .data = "" });
    try std.testing.expectError(error.NonemptyTemplate, canonicalContext(allocator, io, valid_context));
    try tmp.dir.deleteFile(io, "fixture with spaces/empty-template/marker");
    const executable_alias = try std.fmt.allocPrint(allocator, "{s}/client-alias", .{tools_dir});
    defer allocator.free(executable_alias);
    try std.Io.Dir.symLinkAbsolute(io, client, executable_alias, .{});
    var linked_tool_context = valid_context;
    linked_tool_context.trusted_git.executable = executable_alias;
    var resolved_tool_context = try canonicalContext(allocator, io, linked_tool_context);
    defer resolved_tool_context.deinit(allocator);
    try std.testing.expectEqualStrings(client, resolved_tool_context.git_executable);
    var wrong_type_context = valid_context;
    wrong_type_context.trusted_git.executable = root;
    try std.testing.expectError(error.UntrustedFilesystemEntry, canonicalContext(allocator, io, wrong_type_context));
    for (0..40) |fail_index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        if (canonicalContext(failing.allocator(), io, valid_context)) |context| {
            context.deinit(failing.allocator());
        } else |err| if (err != error.OutOfMemory) return err;
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try std.testing.expectEqual(failing.allocations, failing.deallocations);
    }
    var isolated_env = try git.environment(allocator);
    defer isolated_env.deinit();
    try std.testing.expectEqualStrings("0", isolated_env.get("GIT_CONFIG_COUNT").?);
    inline for (.{ "GIT_DIR", "GIT_CONFIG_PARAMETERS", "GIT_SSH", "SSH_AUTH_SOCK", "DYLD_INSERT_LIBRARIES", "LD_PRELOAD", "AWS_ACCESS_KEY_ID", "PARENT_GIT_DIR", "PARENT_PROVIDER_MARKER", "PARENT_SSH_MARKER", "PARENT_LOADER_MARKER" }) |key| {
        try std.testing.expect(isolated_env.get(key) == null);
    }
    var invalid_git = git;
    invalid_git.exec_path = "relative/path";
    try std.testing.expectError(error.InvalidTrustedGit, invalid_git.cloneLocal(allocator, io, source, checkout, private_git, template));
    try expectMissing(tmp.dir, io, "fixture with spaces/trace");
    invalid_git = git;
    invalid_git.upload_pack = "/trusted tools/upload-pack";
    try std.testing.expectError(error.InvalidTrustedGit, invalid_git.cloneLocal(allocator, io, source, checkout, private_git, template));
    try expectMissing(tmp.dir, io, "fixture with spaces/trace");
    try expectCloneCompleted(try git.cloneLocal(allocator, io, source, checkout, private_git, template));
    const trace_bytes = try tmp.dir.readFileAlloc(io, "fixture with spaces/trace", allocator, .limited(4096));
    defer allocator.free(trace_bytes);
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes, "client\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes, "upload-pack\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes, "argv:--no-local") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes, "argv:--no-checkout") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes, "argv:--no-recurse-submodules") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes, "argv:--separate-git-dir") != null);
    const client_start = std.mem.indexOf(u8, trace_bytes, "client\n").?;
    const upload_start = std.mem.indexOf(u8, trace_bytes, "upload-pack\n").?;
    try std.testing.expect(upload_start > client_start);
    try expectRecordedPidGone(trace_bytes, "client-pid:");
    try expectRecordedPidGone(trace_bytes, "upload-pack-pid:");
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes[client_start..upload_start], "GIT_CONFIG_NOSYSTEM") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes[upload_start..], "GIT_CONFIG_NOSYSTEM") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes, "GIT_DIR") == null);
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes, "GIT_CONFIG_PARAMETERS") == null);
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes, "PARENT_GIT_DIR") == null);
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes, "PARENT_PROVIDER_MARKER") == null);
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes, "PARENT_SSH_MARKER") == null);
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes, "PARENT_LOADER_MARKER") == null);
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes, "SSH_AUTH_SOCK") == null);
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes, "DYLD_INSERT_LIBRARIES") == null);
    try std.testing.expect(std.mem.indexOf(u8, trace_bytes, "AWS_ACCESS_KEY_ID") == null);
    try expectMissing(tmp.dir, io, "fixture with spaces/sentinel-ran");
    const pointer = try testGitOutput(allocator, io, git_exec, &.{ "-C", checkout, "rev-parse", "--git-dir" });
    defer allocator.free(pointer);
    try std.testing.expect(std.mem.indexOf(u8, pointer, "private.git") != null);
    const source_config_after = try tmp.dir.readFileAlloc(io, "fixture with spaces/source repo/.git/config", allocator, .limited(4096));
    defer allocator.free(source_config_after);
    try std.testing.expectEqualStrings(source_config_before, source_config_after);
    const alternates = try std.fmt.allocPrint(allocator, "{s}/objects/info/alternates", .{private_git});
    defer allocator.free(alternates);
    try expectMissing(std.Io.Dir.cwd(), io, alternates);

    try tmp.dir.deleteFile(io, "fixture with spaces/trace");
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture with spaces/overflow-upload", .data = "" });
    const failed_clone = try git.cloneLocal(allocator, io, source, overflow_checkout, overflow_private_git, template);
    switch (failed_clone) {
        .completed => return error.ExpectedFailure,
        .failed => |failure| {
            try std.testing.expect(failure.cause == error.StderrTooLong);
            try std.testing.expect(failure.cleanup_error == null);
            try std.testing.expect(failure.survivor == null);
            try expectPidGone(failure.leader_pid.?);
        },
    }
    const overflow_trace = try tmp.dir.readFileAlloc(io, "fixture with spaces/trace", allocator, .limited(4096));
    defer allocator.free(overflow_trace);
    try expectRecordedPidGone(overflow_trace, "client-pid:");
    try expectRecordedPidGone(overflow_trace, "upload-pack-pid:");
    try expectRecordedPidGone(overflow_trace, "upload-descendant-pid:");
}

fn expectCloneCompleted(outcome: CloneOutcome) !void {
    switch (outcome) {
        .completed => {},
        .failed => |failure| {
            var owned_failure = failure;
            if (owned_failure.survivor != null) _ = owned_failure.retryCleanup();
            return owned_failure.cleanup_error orelse owned_failure.cause;
        },
    }
}

fn expectMissing(dir: std.Io.Dir, io: std.Io, path: []const u8) !void {
    const file = dir.openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    file.close(io);
    return error.UnexpectedFile;
}

fn expectRecordedPidGone(output: []const u8, marker: []const u8) !void {
    const start = (std.mem.indexOf(u8, output, marker) orelse return error.MissingRecordedPid) + marker.len;
    const end = std.mem.indexOfScalarPos(u8, output, start, '\n') orelse return error.MissingRecordedPid;
    const pid = try std.fmt.parseInt(std.posix.pid_t, output[start..end], 10);
    try expectPidGone(pid);
}

fn expectPidGone(pid: std.posix.pid_t) !void {
    var attempts: usize = 0;
    while (pidExists(pid) and attempts < 200) : (attempts += 1) {
        try std.testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(!pidExists(pid));
}

fn pidExists(pid: std.posix.pid_t) bool {
    std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| return err != error.ProcessNotFound;
    return true;
}

fn testGit(allocator: std.mem.Allocator, io: std.Io, executable: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, executable);
    try argv.appendSlice(allocator, args);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("HOME", "/dev/null");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    const result = try std.process.run(allocator, io, .{ .argv = argv.items, .environ_map = &env, .stdout_limit = .limited(output_limit), .stderr_limit = .limited(output_limit), .timeout = .{ .duration = .{ .raw = .fromMilliseconds(30_000), .clock = .awake } } });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) {
            return error.GitCommandFailed;
        },
        else => return error.GitCommandFailed,
    }
}

fn testGitOutput(allocator: std.mem.Allocator, io: std.Io, executable: []const u8, args: []const []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, executable);
    try argv.appendSlice(allocator, args);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("HOME", "/dev/null");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    const result = try std.process.run(allocator, io, .{ .argv = argv.items, .environ_map = &env, .stdout_limit = .limited(output_limit), .stderr_limit = .limited(output_limit), .timeout = .{ .duration = .{ .raw = .fromMilliseconds(30_000), .clock = .awake } } });
    allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code == 0) return result.stdout else {
            allocator.free(result.stdout);
            return error.GitCommandFailed;
        },
        else => {
            allocator.free(result.stdout);
            return error.GitCommandFailed;
        },
    }
}
