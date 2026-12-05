const std = @import("std");
const git = @import("../git.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Error = error{
    InvalidRunId,
    InvalidRepo,
    GitFailed,
    UnsafeGitLayout,
};

pub const Worktree = struct {
    gpa: Allocator,
    io: Io,
    repo: []const u8,
    path: []const u8,
    branch: []const u8,
    base: []const u8,
    common_dir: []const u8,
    admin_dir: []const u8,

    pub fn deinit(tree: *Worktree) void {
        tree.gpa.free(tree.repo);
        tree.gpa.free(tree.path);
        tree.gpa.free(tree.branch);
        tree.gpa.free(tree.base);
        tree.gpa.free(tree.common_dir);
        tree.gpa.free(tree.admin_dir);
    }

    pub fn remove(tree: Worktree, arena: Allocator, env: *const std.process.Environ.Map) !void {
        try validateOwned(tree, arena, env);
        const git_dir = try std.fmt.allocPrint(arena, "--git-dir={s}", .{tree.common_dir});
        var out = try run(arena, tree.io, env, &.{ "git", git_dir, "worktree", "remove", tree.path });
        defer out.deinit();
        if (out.term != .exited or out.term.exited != 0) return error.GitFailed;
    }
};

const Command = struct {
    gpa: Allocator,
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,

    fn deinit(command: *Command) void {
        command.gpa.free(command.stdout);
        command.gpa.free(command.stderr);
    }
};

fn gitEnv(gpa: Allocator, parent: *const std.process.Environ.Map) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(gpa);
    errdefer env.deinit();
    var it = parent.iterator();
    while (it.next()) |entry| {
        if (!git.isRepoLocating(entry.key_ptr.*)) try env.put(entry.key_ptr.*, entry.value_ptr.*);
    }
    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("GIT_PAGER", "cat");
    try env.put("PAGER", "cat");
    return env;
}

fn run(arena: Allocator, io: Io, parent: *const std.process.Environ.Map, argv: []const []const u8) !Command {
    var env = try gitEnv(arena, parent);
    defer env.deinit();
    const result = try std.process.run(arena, io, .{
        .argv = argv,
        .environ_map = &env,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = .{ .duration = .{ .raw = .{ .nanoseconds = 10_000_000_000 }, .clock = .awake } },
    });
    return .{ .gpa = arena, .term = result.term, .stdout = result.stdout, .stderr = result.stderr };
}

fn gitOutput(arena: Allocator, io: Io, env: *const std.process.Environ.Map, repo: []const u8, args: []const []const u8) ![]const u8 {
    const argv = try arena.alloc([]const u8, args.len + 3);
    argv[0] = "git";
    argv[1] = "-C";
    argv[2] = repo;
    @memcpy(argv[3..], args);
    const out = try run(arena, io, env, argv);
    if (out.term != .exited or out.term.exited != 0) return error.GitFailed;
    return std.mem.trim(u8, out.stdout, "\r\n \t");
}

fn validRunId(value: []const u8) bool {
    if (value.len != 36) return false;
    for (value) |c| if (!std.ascii.isHex(c) and c != '-') return false;
    return true;
}

fn absoluteRealPath(io: Io, path: []const u8, buffer: []u8) ![]const u8 {
    if (path.len == 0 or path[0] != '/' or std.mem.findScalar(u8, path, 0) != null) return error.InvalidRepo;
    const size = try Io.Dir.realPathFileAbsolute(io, path, buffer);
    return buffer[0..size];
}

fn assertNotSymlink(io: Io, path: []const u8) !void {
    const stat = try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    if (stat.kind == .sym_link) return error.UnsafeGitLayout;
}

fn assertNoSymlinkAncestors(io: Io, path: []const u8) !void {
    var cursor: []const u8 = "/";
    defer if (cursor.len > 1) std.heap.page_allocator.free(cursor);
    var components = std.mem.tokenizeScalar(u8, path[1..], '/');
    while (components.next()) |component| {
        const next = try std.fs.path.join(std.heap.page_allocator, &.{ cursor, component });
        if (cursor.len > 1) std.heap.page_allocator.free(cursor);
        cursor = next;
        const stat = Io.Dir.cwd().statFile(io, cursor, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        if (stat.kind == .sym_link) return error.UnsafeGitLayout;
    }
}

fn readPointer(arena: Allocator, io: Io, path: []const u8, prefix: []const u8) ![]const u8 {
    try assertNotSymlink(io, path);
    const text = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4096));
    const line = std.mem.trim(u8, text, "\r\n \t");
    if (!std.mem.startsWith(u8, line, prefix) or line.len == prefix.len) return error.UnsafeGitLayout;
    return line[prefix.len..];
}

fn resolvedPointer(io: Io, arena: Allocator, base: []const u8, target: []const u8) ![]const u8 {
    const candidate = if (std.fs.path.isAbsolute(target)) target else try std.fmt.allocPrint(arena, "{s}/{s}", .{ base, target });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return try arena.dupe(u8, try absoluteRealPath(io, candidate, &buffer));
}

pub fn create(
    gpa: Allocator,
    io: Io,
    arena: Allocator,
    env: *const std.process.Environ.Map,
    repo_path: []const u8,
    home_path: []const u8,
    run_id: []const u8,
) !Worktree {
    if (!validRunId(run_id)) return error.InvalidRunId;
    var repo_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const repo = try gpa.dupe(u8, try absoluteRealPath(io, repo_path, &repo_buf));
    errdefer gpa.free(repo);
    const top = gitOutput(arena, io, env, repo, &.{ "rev-parse", "--path-format=absolute", "--show-toplevel" }) catch |err| switch (err) {
        error.GitFailed => return error.InvalidRepo,
        else => return err,
    };
    if (!std.mem.eql(u8, top, repo)) return error.InvalidRepo;
    const bare = try gitOutput(arena, io, env, repo, &.{ "rev-parse", "--is-bare-repository" });
    if (std.mem.eql(u8, bare, "true")) return error.InvalidRepo;

    const common_text = try gitOutput(arena, io, env, repo, &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" });
    var common_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const common = try gpa.dupe(u8, try absoluteRealPath(io, common_text, &common_buf));
    errdefer gpa.free(common);
    try assertNoSymlinkAncestors(io, common_text);
    const admin_root = try std.fs.path.join(arena, &.{ common, "worktrees" });
    try assertNoSymlinkAncestors(io, admin_root);
    var home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = try absoluteRealPath(io, home_path, &home_buf);
    const parent_path = try std.fs.path.join(arena, &.{ home, "worktrees" });
    try assertNoSymlinkAncestors(io, parent_path);
    Io.Dir.cwd().createDirPath(io, parent_path) catch |err| switch (err) {
        error.NotDir => return error.UnsafeGitLayout,
        else => return err,
    };
    var parent_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const parent_real = try absoluteRealPath(io, parent_path, &parent_buf);
    if (!std.mem.eql(u8, parent_real, parent_path)) return error.UnsafeGitLayout;
    const path = try gpa.dupe(u8, try std.fs.path.join(arena, &.{ parent_real, run_id }));
    errdefer gpa.free(path);
    const branch = try gpa.dupe(u8, try std.fmt.allocPrint(arena, "harness/{s}", .{run_id}));
    errdefer gpa.free(branch);
    const base = try gpa.dupe(u8, try gitOutput(arena, io, env, repo, &.{ "rev-parse", "HEAD" }));
    errdefer gpa.free(base);
    var add_out = try run(arena, io, env, &.{ "git", "-C", repo, "-c", "core.hooksPath=/dev/null", "worktree", "add", "-b", branch, path, base });
    defer add_out.deinit();
    if (add_out.term != .exited or add_out.term.exited != 0) {
        std.log.warn("git worktree add failed; preserving state for inspection: {s}", .{add_out.stderr});
        return error.GitFailed;
    }
    errdefer rollback(arena, io, env, common, branch, path, base) catch |err| {
        std.log.err("failed to roll back incomplete run worktree: {t}", .{err});
    };
    const admin_text = try gitOutput(arena, io, env, path, &.{ "rev-parse", "--path-format=absolute", "--absolute-git-dir" });
    var admin_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const admin = try gpa.dupe(u8, try absoluteRealPath(io, admin_text, &admin_buf));
    errdefer gpa.free(admin);
    const expected_admin = try std.fs.path.join(arena, &.{ admin_root, run_id });
    if (!std.mem.eql(u8, admin, expected_admin)) return error.UnsafeGitLayout;
    try assertNotSymlink(io, path);
    try assertNotSymlink(io, admin);
    const worktree_pointer = try std.fs.path.join(arena, &.{ path, ".git" });
    const admin_from_worktree = try resolvedPointer(io, arena, path, try readPointer(arena, io, worktree_pointer, "gitdir: "));
    if (!std.mem.eql(u8, admin_from_worktree, admin)) return error.UnsafeGitLayout;
    const common_pointer = try std.fs.path.join(arena, &.{ admin, "commondir" });
    const common_from_admin = try resolvedPointer(io, arena, admin, try readPointer(arena, io, common_pointer, ""));
    if (!std.mem.eql(u8, common_from_admin, common)) return error.UnsafeGitLayout;
    const gitdir_pointer = try std.fs.path.join(arena, &.{ admin, "gitdir" });
    const worktree_from_admin = try resolvedPointer(io, arena, admin, try readPointer(arena, io, gitdir_pointer, ""));
    if (!std.mem.eql(u8, worktree_from_admin, worktree_pointer)) return error.UnsafeGitLayout;
    const worktree_config = try std.fs.path.join(arena, &.{ admin, "config.worktree" });
    const config_stat = Io.Dir.cwd().statFile(io, worktree_config, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (config_stat) |stat| if (stat.kind == .sym_link) return error.UnsafeGitLayout;
    return .{ .gpa = gpa, .io = io, .repo = repo, .path = path, .branch = branch, .base = base, .common_dir = common, .admin_dir = admin };
}

fn rollback(arena: Allocator, io: Io, env: *const std.process.Environ.Map, common: []const u8, branch: []const u8, path: []const u8, base: []const u8) !void {
    const git_dir = try std.fmt.allocPrint(arena, "--git-dir={s}", .{common});
    const registered = try gitOutput(arena, io, env, common, &.{ "worktree", "list", "--porcelain" });
    const expected = try std.fmt.allocPrint(arena, "worktree {s}", .{path});
    var found = false;
    var branch_matches = false;
    var head_matches = false;
    var lines = std.mem.splitScalar(u8, registered, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, expected)) found = true;
        if (found and std.mem.startsWith(u8, line, "branch ")) branch_matches = std.mem.eql(u8, line["branch ".len..], try std.fmt.allocPrint(arena, "refs/heads/{s}", .{branch}));
        if (found and std.mem.startsWith(u8, line, "HEAD ")) head_matches = std.mem.eql(u8, line["HEAD ".len..], base);
        if (found and line.len == 0) break;
    }
    if (!found or !branch_matches or !head_matches) return error.UnsafeGitLayout;
    var removed = try run(arena, io, env, &.{ "git", git_dir, "worktree", "remove", path });
    defer removed.deinit();
    if (removed.term != .exited or removed.term.exited != 0) {
        std.log.err("failed to remove incomplete run worktree: {s}", .{removed.stderr});
        return error.GitFailed;
    }
    const current = try gitOutput(arena, io, env, common, &.{ "rev-parse", try std.fmt.allocPrint(arena, "refs/heads/{s}", .{branch}) });
    if (!std.mem.eql(u8, current, base)) return error.UnsafeGitLayout;
    var deleted = try run(arena, io, env, &.{ "git", git_dir, "update-ref", "-d", try std.fmt.allocPrint(arena, "refs/heads/{s}", .{branch}), base });
    defer deleted.deinit();
    if (deleted.term != .exited or deleted.term.exited != 0) {
        std.log.err("failed to remove incomplete run branch: {s}", .{deleted.stderr});
        return error.GitFailed;
    }
}

fn validateOwned(tree: Worktree, arena: Allocator, env: *const std.process.Environ.Map) !void {
    const registered = try gitOutput(arena, tree.io, env, tree.common_dir, &.{ "worktree", "list", "--porcelain" });
    const expected_registration = try std.fmt.allocPrint(arena, "worktree {s}", .{tree.path});
    var found = false;
    var lines = std.mem.splitScalar(u8, registered, '\n');
    while (lines.next()) |line| if (std.mem.eql(u8, line, expected_registration)) {
        found = true;
        break;
    };
    if (!found) return error.UnsafeGitLayout;
    const id = std.fs.path.basename(tree.path);
    const expected_branch = try std.fmt.allocPrint(arena, "harness/{s}", .{id});
    if (!std.mem.eql(u8, expected_branch, tree.branch)) return error.UnsafeGitLayout;
    const parent = std.fs.path.dirname(tree.path) orelse return error.UnsafeGitLayout;
    if (!std.mem.eql(u8, std.fs.path.basename(parent), "worktrees")) return error.UnsafeGitLayout;
    const expected_admin = try std.fs.path.join(arena, &.{ tree.common_dir, "worktrees", id });
    if (!std.mem.eql(u8, expected_admin, tree.admin_dir)) return error.UnsafeGitLayout;
    try assertNotSymlink(tree.io, tree.path);
    try assertNotSymlink(tree.io, tree.admin_dir);
    const branch = try gitOutput(arena, tree.io, env, tree.path, &.{ "branch", "--show-current" });
    if (!std.mem.eql(u8, branch, tree.branch)) return error.UnsafeGitLayout;
    const current_common = try gitOutput(arena, tree.io, env, tree.path, &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" });
    if (!std.mem.eql(u8, current_common, tree.common_dir)) return error.UnsafeGitLayout;
    const current_admin = try gitOutput(arena, tree.io, env, tree.path, &.{ "rev-parse", "--path-format=absolute", "--absolute-git-dir" });
    if (!std.mem.eql(u8, current_admin, tree.admin_dir)) return error.UnsafeGitLayout;
    const pointer_path = try std.fs.path.join(arena, &.{ tree.path, ".git" });
    const admin_from_worktree = try resolvedPointer(tree.io, arena, tree.path, try readPointer(arena, tree.io, pointer_path, "gitdir: "));
    if (!std.mem.eql(u8, admin_from_worktree, tree.admin_dir)) return error.UnsafeGitLayout;
    const common_pointer = try std.fs.path.join(arena, &.{ tree.admin_dir, "commondir" });
    const common_from_admin = try resolvedPointer(tree.io, arena, tree.admin_dir, try readPointer(arena, tree.io, common_pointer, ""));
    if (!std.mem.eql(u8, common_from_admin, tree.common_dir)) return error.UnsafeGitLayout;
    const gitdir_pointer = try std.fs.path.join(arena, &.{ tree.admin_dir, "gitdir" });
    const worktree_from_admin = try resolvedPointer(tree.io, arena, tree.admin_dir, try readPointer(arena, tree.io, gitdir_pointer, ""));
    if (!std.mem.eql(u8, worktree_from_admin, pointer_path)) return error.UnsafeGitLayout;
}

test "worktree: validates a real repository and creates an isolated run branch" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const repo = try std.fs.path.join(arena, &.{ root, "repo" });
    const home = try std.fs.path.join(arena, &.{ root, "harness" });
    try tmp.dir.createDirPath(testing.io, "repo");
    try tmp.dir.createDirPath(testing.io, "harness");
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("HOME", root);
    try env.put("GIT_DIR", "/attacker/repo");
    var init = try run(arena, testing.io, &env, &.{ "git", "-C", repo, "init", "-q", "-b", "main" });
    defer init.deinit();
    try testing.expectEqual(@as(i32, 0), init.term.exited);
    var seed = try run(arena, testing.io, &env, &.{ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "--allow-empty", "-q", "-m", "seed" });
    defer seed.deinit();
    try testing.expectEqual(@as(i32, 0), seed.term.exited);
    const run_id = "01930000-0000-7000-8000-000000000001";
    var tree = try create(testing.allocator, testing.io, arena, &env, repo, home, run_id);
    defer tree.deinit();
    try testing.expectEqualStrings(repo, tree.repo);
    try testing.expectEqualStrings("harness/01930000-0000-7000-8000-000000000001", tree.branch);
    try testing.expect(std.mem.startsWith(u8, tree.admin_dir, tree.common_dir));
    try testing.expectError(error.GitFailed, create(testing.allocator, testing.io, arena, &env, repo, home, run_id));
    try validateOwned(tree, arena, &env);
    const original_tip = try gitOutput(arena, testing.io, &env, repo, &.{ "rev-parse", tree.branch });
    try testing.expectEqualStrings(tree.base, original_tip);
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ tree.path, "unrelated" }), .data = "keep" });
    try testing.expectError(error.GitFailed, tree.remove(arena, &env));
    try Io.Dir.cwd().deleteFile(testing.io, try std.fs.path.join(arena, &.{ tree.path, "unrelated" }));
    try tree.remove(arena, &env);
    var lookup = try run(arena, testing.io, &env, &.{ "git", "-C", repo, "rev-parse", tree.branch });
    defer lookup.deinit();
    try testing.expectEqual(@as(i32, 0), lookup.term.exited);
    var missing: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectError(error.FileNotFound, Io.Dir.realPathFileAbsolute(testing.io, tree.path, &missing));
    try testing.expectError(error.InvalidRepo, create(testing.allocator, testing.io, arena, &env, root, home, "01930000-0000-7000-8000-000000000002"));
    try testing.expectError(error.InvalidRunId, create(testing.allocator, testing.io, arena, &env, repo, home, "../../bad"));
    try tmp.dir.createDirPath(testing.io, "unsafe-home");
    try tmp.dir.createDirPath(testing.io, "outside-worktrees");
    try tmp.dir.symLink(testing.io, try std.fs.path.join(arena, &.{ root, "outside-worktrees" }), "unsafe-home/worktrees", .{});
    const unsafe_home = try std.fs.path.join(arena, &.{ root, "unsafe-home" });
    try testing.expectError(error.UnsafeGitLayout, create(testing.allocator, testing.io, arena, &env, repo, unsafe_home, "01930000-0000-7000-8000-000000000004"));
}
