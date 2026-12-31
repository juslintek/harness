const std = @import("std");
const proc = @import("proc.zig");

const Allocator = std.mem.Allocator;

pub const Change = @import("classify.zig").Change;

pub fn isObjectId(bytes: []const u8) bool {
    if (bytes.len != 40 and bytes.len != 64) return false;
    for (bytes) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

fn validStatus(status: []const u8) bool {
    if (status.len == 0) return false;
    switch (status[0]) {
        'A', 'D', 'T', 'U', 'X', 'B' => return status.len == 1,
        'M' => if (status.len == 1) return true,
        'R', 'C' => {},
        else => return false,
    }
    if (status.len < 2 or status.len > 4) return false;
    for (status[1..]) |digit| if (!std.ascii.isDigit(digit)) return false;
    const score = std.fmt.parseInt(u8, status[1..], 10) catch return false;
    return score <= 100;
}

pub fn freeChanges(allocator: Allocator, changes: []const Change) void {
    for (changes) |change| {
        allocator.free(change.status);
        allocator.free(change.path);
        if (change.old_path) |old_path| allocator.free(old_path);
    }
    allocator.free(changes);
}

pub fn parseNameStatus(allocator: Allocator, raw: []const u8) ![]Change {
    var changes: std.array_list.Managed(Change) = .init(allocator);
    errdefer {
        for (changes.items) |change| {
            allocator.free(change.status);
            allocator.free(change.path);
            if (change.old_path) |old_path| allocator.free(old_path);
        }
        changes.deinit();
    }
    if (raw.len == 0) return changes.toOwnedSlice();
    if (raw[raw.len - 1] != 0) return error.BadDiffOutput;
    var fields = std.mem.splitScalar(u8, raw[0 .. raw.len - 1], 0);
    while (fields.next()) |status| {
        if (!validStatus(status)) return error.BadDiffOutput;
        const first = fields.next() orelse return error.BadDiffOutput;
        if (first.len == 0) return error.BadDiffOutput;
        const moved = status[0] == 'R' or status[0] == 'C';
        const next_path = if (moved) fields.next() orelse return error.BadDiffOutput else first;
        if (next_path.len == 0) return error.BadDiffOutput;
        const owned_status = try allocator.dupe(u8, status);
        errdefer allocator.free(owned_status);
        const path = try allocator.dupe(u8, next_path);
        errdefer allocator.free(path);
        const old_path = if (moved) try allocator.dupe(u8, first) else null;
        errdefer if (old_path) |old| allocator.free(old);
        try changes.append(.{ .status = owned_status, .path = path, .old_path = old_path });
    }
    return changes.toOwnedSlice();
}

fn validatePath(path: []const u8) !void {
    if (!std.fs.path.isAbsolute(path) or std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
    if (path.len == 1) return;
    var components = std.mem.splitScalar(u8, path[1..], '/');
    while (components.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidPath;
    }
}

fn validateTreePath(path: []const u8) !void {
    if (path.len == 0 or std.fs.path.isAbsolute(path) or std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidPath;
    }
}

test "selfupdate git: NUL name status preserves names and both rename and copy paths" {
    const allocator = std.testing.allocator;
    const changes = try parseNameStatus(allocator, "A\x00tab\tfile\x00R100\x00old\nname\x00new\nname\x00C75\x00source\x00copied\x00D\x00deleted\x00T\x00changed-type\x00M80\x00rewritten\x00");
    defer freeChanges(allocator, changes);
    try std.testing.expectEqual(@as(usize, 6), changes.len);
    try std.testing.expectEqualStrings("tab\tfile", changes[0].path);
    try std.testing.expectEqualStrings("R100", changes[1].status);
    try std.testing.expectEqualStrings("old\nname", changes[1].old_path.?);
    try std.testing.expectEqualStrings("new\nname", changes[1].path);
    try std.testing.expectEqualStrings("source", changes[2].old_path.?);
    try std.testing.expectEqualStrings("copied", changes[2].path);
    try std.testing.expectEqualStrings("D", changes[3].status);
    try std.testing.expectEqualStrings("T", changes[4].status);
    try std.testing.expect(changes[4].old_path == null);
}

test "selfupdate git: NUL name status rejects incomplete and invalid records" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "M", "M\x00", "M\x00path", "R100\x00old\x00", "C101\x00old\x00new\x00", "Q\x00path\x00", "\x00", "M\x00\x00", "R\x00old\x00new\x00", "M\x00ok\x00D\x00" }) |raw| {
        try std.testing.expectError(error.BadDiffOutput, parseNameStatus(allocator, raw));
    }
    const changes = try parseNameStatus(allocator, "");
    defer freeChanges(allocator, changes);
    try std.testing.expectEqual(@as(usize, 0), changes.len);
}

test "selfupdate git: accepts full lowercase object ids and rejects paths outside pinned tree" {
    try std.testing.expect(isObjectId("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
    try std.testing.expect(isObjectId("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"));
    try std.testing.expect(!isObjectId("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
    try std.testing.expect(!isObjectId("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"));
    try std.testing.expect(!isObjectId("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"));
    try validateTreePath("dir/:file\nname");
    for ([_][]const u8{ "", "/absolute", "../outside", "dir/../outside", "dir/./file", "dir//file", "bad\x00name" }) |path| {
        try std.testing.expectError(error.InvalidPath, validateTreePath(path));
    }
}

fn regularBlob(raw: []const u8, path: []const u8) !bool {
    if (raw.len == 0) return false;
    if (raw[raw.len - 1] != 0) return error.BadTreeOutput;
    if (std.mem.findScalar(u8, raw[0 .. raw.len - 1], 0) != null) return error.BadTreeOutput;
    const record = raw[0 .. raw.len - 1];
    const tab = std.mem.findScalar(u8, record, '\t') orelse return error.BadTreeOutput;
    if (!std.mem.eql(u8, record[tab + 1 ..], path)) return error.BadTreeOutput;
    var header = std.mem.splitScalar(u8, record[0..tab], ' ');
    const mode = header.next() orelse return error.BadTreeOutput;
    const kind = header.next() orelse return error.BadTreeOutput;
    const object = header.next() orelse return error.BadTreeOutput;
    if (header.next() != null or !isObjectId(object)) return error.BadTreeOutput;
    return std.mem.eql(u8, kind, "blob") and (std.mem.eql(u8, mode, "100644") or std.mem.eql(u8, mode, "100755"));
}

fn allocationProbe(allocator: Allocator) !void {
    const changes = try parseNameStatus(allocator, "M\x00ordinary\x00R100\x00old\x00new\x00C50\x00source\x00copy\x00");
    defer freeChanges(allocator, changes);
}

test "selfupdate git: NUL parser frees partial records on every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationProbe, .{});
}

pub const Worktree = struct {
    allocator: Allocator,
    repo: []const u8,
    path: []const u8,
    commit: []const u8,
    state: enum { reserved, adding, ready, removed } = .reserved,
    identity: ?DirectoryIdentity = null,
    io: ?std.Io = null,
    checkout: ?OwnedDirectory = null,
    registration: ?OwnedDirectory = null,
    registration_known: bool = false,

    pub fn init(allocator: Allocator, repo: []const u8, path: []const u8, commit: []const u8) !Worktree {
        try validatePath(repo);
        try validatePath(path);
        if (!isObjectId(commit)) return error.InvalidCommit;
        if (overlaps(repo, path)) return error.OverlappingPaths;
        const owned_repo = try allocator.dupe(u8, repo);
        errdefer allocator.free(owned_repo);
        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);
        const owned_commit = try allocator.dupe(u8, commit);
        return .{ .allocator = allocator, .repo = owned_repo, .path = owned_path, .commit = owned_commit };
    }

    pub fn deinit(tree: Worktree, allocator: Allocator) void {
        if (tree.io) |io| {
            if (tree.checkout) |owned| owned.deinit(allocator, io);
            if (tree.registration) |owned| owned.deinit(allocator, io);
        }
        allocator.free(tree.repo);
        allocator.free(tree.path);
        allocator.free(tree.commit);
    }
};

const directory_owner = @import("owned_directory.zig");
const DirectoryIdentity = directory_owner.DirectoryIdentity;
const OwnedDirectory = directory_owner.OwnedDirectory;
const directoryIdentity = directory_owner.directoryIdentity;
const openOwned = directory_owner.openOwned;
const stageOwned = directory_owner.stageOwned;
const removeOwned = directory_owner.removeOwned;

fn readControl(allocator: Allocator, io: std.Io, directory: std.Io.Dir, name: []const u8) ![]const u8 {
    const file = try directory.openFile(io, name, .{ .follow_symlinks = false });
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.UnknownWorktreeRegistration;
    var buffer: [8192]u8 = undefined;
    const count = try file.readPositionalAll(io, &buffer, 0);
    if (count == buffer.len or count == 0 or buffer[count - 1] != '\n') return error.UnknownWorktreeRegistration;
    return allocator.dupe(u8, buffer[0 .. count - 1]);
}

fn overlaps(first: []const u8, second: []const u8) bool {
    return inside(first, second) or inside(second, first);
}

fn inside(parent: []const u8, child: []const u8) bool {
    if (std.mem.eql(u8, parent, child)) return true;
    return std.mem.startsWith(u8, child, parent) and (parent[parent.len - 1] == '/' or child[parent.len] == '/');
}

fn exists(io: std.Io, path: []const u8) !bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn registeredWorktree(raw: []const u8, path: []const u8) !bool {
    if (raw.len == 0 or raw[raw.len - 1] != 0) return error.BadWorktreeOutput;
    var fields = std.mem.splitScalar(u8, raw[0 .. raw.len - 1], 0);
    while (fields.next()) |field| {
        if (std.mem.startsWith(u8, field, "worktree ") and std.mem.eql(u8, field[9..], path)) return true;
    }
    return false;
}

test "selfupdate git: worktree handle rejects overlap and preserves NUL-listed paths" {
    const allocator = std.testing.allocator;
    const commit = "0123456789012345678901234567890123456789";
    try std.testing.expectError(error.OverlappingPaths, Worktree.init(allocator, "/repo", "/repo", commit));
    try std.testing.expectError(error.OverlappingPaths, Worktree.init(allocator, "/repo", "/repo/work", commit));
    try std.testing.expectError(error.OverlappingPaths, Worktree.init(allocator, "/repo", "/", commit));
    try std.testing.expectError(error.InvalidPath, Worktree.init(allocator, "/repo", "/owned/../repo", commit));
    const tree = try Worktree.init(allocator, "/repo", "/repo-other/work\nname", commit);
    defer tree.deinit(allocator);
    try std.testing.expect(try registeredWorktree("worktree /repo\x00HEAD x\x00branch refs/heads/main\x00\x00worktree /repo-other/work\nname\x00HEAD x\x00detached\x00\x00", tree.path));
    try std.testing.expect(!try registeredWorktree("worktree /repo\x00HEAD x\x00branch refs/heads/main\x00\x00", tree.path));
}

pub const Diagnostic = struct {
    code: ?i32 = null,
    cause: ?anyerror = null,
    command: [512]u8 = undefined,
    command_len: usize = 0,
    stdout: [2048]u8 = undefined,
    stdout_len: usize = 0,
    stderr: [4096]u8 = undefined,
    stderr_len: usize = 0,
    command_truncated: bool = false,
    stdout_truncated: bool = false,
    stderr_truncated: bool = false,

    pub fn commandText(diagnostic: *const Diagnostic) []const u8 {
        return diagnostic.command[0..diagnostic.command_len];
    }

    pub fn stdoutText(diagnostic: *const Diagnostic) []const u8 {
        return diagnostic.stdout[0..diagnostic.stdout_len];
    }

    pub fn stderrText(diagnostic: *const Diagnostic) []const u8 {
        return diagnostic.stderr[0..diagnostic.stderr_len];
    }

    fn record(diagnostic: *Diagnostic, arguments: []const []const u8, code: ?i32, cause: ?anyerror, stdout: []const u8, stderr: []const u8) void {
        diagnostic.* = .{ .code = code, .cause = cause };
        for (arguments, 0..) |argument, index| {
            if (index != 0) diagnostic.appendCommand(" ");
            diagnostic.appendCommand(argument);
        }
        diagnostic.stdout_len = @min(stdout.len, diagnostic.stdout.len);
        diagnostic.stderr_len = @min(stderr.len, diagnostic.stderr.len);
        @memcpy(diagnostic.stdout[0..diagnostic.stdout_len], stdout[0..diagnostic.stdout_len]);
        @memcpy(diagnostic.stderr[0..diagnostic.stderr_len], stderr[0..diagnostic.stderr_len]);
        diagnostic.stdout_truncated = stdout.len > diagnostic.stdout_len;
        diagnostic.stderr_truncated = stderr.len > diagnostic.stderr_len;
    }

    fn appendCommand(diagnostic: *Diagnostic, bytes: []const u8) void {
        const count = @min(bytes.len, diagnostic.command.len - diagnostic.command_len);
        @memcpy(diagnostic.command[diagnostic.command_len..][0..count], bytes[0..count]);
        diagnostic.command_len += count;
        diagnostic.command_truncated = diagnostic.command_truncated or count != bytes.len;
    }
};

pub const CleanupHook = struct {
    context: ?*anyopaque,
    run: *const fn (?*anyopaque, *Worktree) anyerror!void,
};

pub const Git = struct {
    runner: *proc.Runner,
    allocator: Allocator,
    timeout_ms: i64 = 30_000,
    output_limit: usize = 8 * 1024 * 1024,
    abort: ?*std.Io.Event = null,
    diagnostic: ?*Diagnostic = null,
    test_before_staging: ?CleanupHook = null,
    test_after_staging: ?CleanupHook = null,

    fn command(git: Git, repo: []const u8, arguments: []const []const u8) !proc.Result {
        try validatePath(repo);
        var argv: std.array_list.Managed([]const u8) = .init(git.allocator);
        defer argv.deinit();
        try argv.appendSlice(&.{ "/usr/bin/git", "--no-pager", "--literal-pathspecs", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "core.quotePath=false" });
        try argv.appendSlice(arguments);
        const result = git.runner.run(git.allocator, .{
            .argv = argv.items,
            .cwd = repo,
            .stdout_limit = git.output_limit,
            .stderr_limit = 16 * 1024,
            .timeout_ms = git.timeout_ms,
            .abort = git.abort,
        }) catch |err| {
            if (git.diagnostic) |diagnostic| diagnostic.record(arguments, null, err, "", "");
            return err;
        };
        if (result.code != 0) {
            if (git.diagnostic) |diagnostic| diagnostic.record(arguments, result.code, null, result.stdout, result.stderr);
        }
        return result;
    }

    fn output(git: Git, repo: []const u8, arguments: []const []const u8) ![]const u8 {
        const result = try git.command(repo, arguments);
        defer git.allocator.free(result.stderr);
        if (result.code != 0) {
            git.allocator.free(result.stdout);
            return error.GitCommandFailed;
        }
        return result.stdout;
    }

    pub fn resolveCommit(git: Git, repo: []const u8, ref: []const u8) ![]const u8 {
        if (ref.len == 0 or std.mem.findScalar(u8, ref, 0) != null) return error.InvalidReference;
        const peeled = try std.fmt.allocPrint(git.allocator, "{s}^{{commit}}", .{ref});
        defer git.allocator.free(peeled);
        const raw = try git.output(repo, &.{ "rev-parse", "--verify", "--end-of-options", peeled });
        defer git.allocator.free(raw);
        const commit = std.mem.trimEnd(u8, raw, "\r\n");
        if (!isObjectId(commit)) return error.InvalidCommit;
        return git.allocator.dupe(u8, commit);
    }

    pub fn headSha(git: Git, repo: []const u8) ![]const u8 {
        return git.resolveCommit(repo, "HEAD");
    }

    pub fn assertCleanTree(git: Git, repo: []const u8) !void {
        const raw = try git.output(repo, &.{ "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none" });
        defer git.allocator.free(raw);
        if (raw.len != 0) return error.DirtyWorktree;
    }

    pub fn changedFiles(git: Git, repo: []const u8, base: []const u8, target: []const u8) ![]Change {
        if (!isObjectId(base) or !isObjectId(target)) return error.InvalidCommit;
        const raw = try git.output(repo, &.{ "diff", "--name-status", "-M", "-C", "--find-copies-harder", "-z", "--no-color", "--no-ext-diff", "--no-textconv", base, target, "--" });
        defer git.allocator.free(raw);
        return parseNameStatus(git.allocator, raw);
    }

    pub fn diffStat(git: Git, repo: []const u8, base: []const u8, target: []const u8) ![]const u8 {
        if (!isObjectId(base) or !isObjectId(target)) return error.InvalidCommit;
        const raw = try git.output(repo, &.{ "diff", "--stat", "--no-color", "--no-ext-diff", "--no-textconv", base, target, "--" });
        defer git.allocator.free(raw);
        return git.allocator.dupe(u8, raw[0..@min(raw.len, 20_000)]);
    }

    pub fn readNew(git: Git, repo: []const u8, target: []const u8, path: []const u8) !?[]const u8 {
        if (!isObjectId(target)) return error.InvalidCommit;
        try validateTreePath(path);
        const entry = try git.output(repo, &.{ "ls-tree", "--full-tree", "-z", target, "--", path });
        defer git.allocator.free(entry);
        if (!try regularBlob(entry, path)) return null;
        const object = try std.fmt.allocPrint(git.allocator, "{s}:{s}", .{ target, path });
        defer git.allocator.free(object);
        const result = try git.command(repo, &.{ "show", "--no-ext-diff", "--no-textconv", object, "--" });
        defer git.allocator.free(result.stderr);
        if (result.code != 0) {
            git.allocator.free(result.stdout);
            return null;
        }
        return result.stdout;
    }

    pub fn addWorktree(git: Git, tree: *Worktree) !void {
        if (git.runner.hasPending()) return error.ProcessCleanupPending;
        if (tree.state != .reserved) return error.InvalidWorktreeState;
        try git.reserve(tree);
        const raw = try git.output(tree.repo, &.{ "worktree", "add", "--detach", "--", tree.path, tree.commit });
        defer git.allocator.free(raw);
        try git.checkIdentity(tree);
        const head = try git.headSha(tree.path);
        defer git.allocator.free(head);
        if (!std.mem.eql(u8, head, tree.commit)) return error.WorktreeCommitChanged;
        try git.captureRegistration(tree, true);
        tree.state = .ready;
    }

    fn reserve(git: Git, tree: *Worktree) !void {
        const protection = git.runner.io.swapCancelProtection(.blocked);
        defer _ = git.runner.io.swapCancelProtection(protection);
        try git.canonicalize(tree);
        try std.Io.Dir.cwd().createDir(git.runner.io, tree.path, .fromMode(0o700));
        tree.state = .adding;
        tree.io = git.runner.io;
        tree.checkout = try openOwned(tree.allocator, git.runner.io, tree.path);
        tree.identity = tree.checkout.?.identity;
    }

    fn canonicalize(git: Git, tree: *Worktree) !void {
        const canonical_repo = try std.Io.Dir.realPathFileAbsoluteAlloc(git.runner.io, tree.repo, tree.allocator);
        defer tree.allocator.free(canonical_repo);
        const parent = std.fs.path.dirname(tree.path) orelse return error.InvalidPath;
        const canonical_parent = try std.Io.Dir.realPathFileAbsoluteAlloc(git.runner.io, parent, tree.allocator);
        defer tree.allocator.free(canonical_parent);
        const canonical_path = try std.fs.path.join(tree.allocator, &.{ canonical_parent, std.fs.path.basename(tree.path) });
        errdefer tree.allocator.free(canonical_path);
        if (overlaps(canonical_repo, canonical_path)) return error.OverlappingPaths;
        const owned_repo = try tree.allocator.dupe(u8, canonical_repo);
        tree.allocator.free(tree.repo);
        tree.repo = owned_repo;
        tree.allocator.free(tree.path);
        tree.path = canonical_path;
    }

    fn checkIdentity(git: Git, tree: *const Worktree) !void {
        const expected = tree.identity orelse return error.WorktreeIdentityUnknown;
        const identity = directoryIdentity(git.runner.io, tree.path) catch return error.WorktreeIdentityChanged;
        if (identity.device != expected.device or identity.inode != expected.inode) return error.WorktreeIdentityChanged;
    }

    fn captureRegistration(git: Git, tree: *Worktree, registered: bool) !void {
        if (tree.registration_known) return;
        const checkout = tree.checkout orelse return error.WorktreeIdentityUnknown;
        const pointer = readControl(git.allocator, git.runner.io, checkout.directory, ".git") catch |err| {
            if (err == error.FileNotFound and !registered) {
                tree.registration_known = true;
                return;
            }
            return error.UnknownWorktreeRegistration;
        };
        defer git.allocator.free(pointer);
        if (!std.mem.startsWith(u8, pointer, "gitdir: ")) return error.UnknownWorktreeRegistration;
        const admin_path = pointer[8..];
        try validatePath(admin_path);
        const raw_common = try git.output(tree.repo, &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" });
        defer git.allocator.free(raw_common);
        if (raw_common.len == 0 or raw_common[raw_common.len - 1] != '\n') return error.UnknownWorktreeRegistration;
        const common = try std.Io.Dir.realPathFileAbsoluteAlloc(git.runner.io, raw_common[0 .. raw_common.len - 1], git.allocator);
        defer git.allocator.free(common);
        const expected_parent = try std.fs.path.join(git.allocator, &.{ common, "worktrees" });
        defer git.allocator.free(expected_parent);
        if (!std.mem.eql(u8, std.fs.path.dirname(admin_path) orelse "", expected_parent)) return error.UnknownWorktreeRegistration;
        const registration = try openOwned(tree.allocator, git.runner.io, admin_path);
        errdefer registration.deinit(tree.allocator, git.runner.io);
        const backpointer = try readControl(git.allocator, git.runner.io, registration.directory, "gitdir");
        defer git.allocator.free(backpointer);
        const expected_pointer = try std.fs.path.join(git.allocator, &.{ tree.path, ".git" });
        defer git.allocator.free(expected_pointer);
        const relative_common = try readControl(git.allocator, git.runner.io, registration.directory, "commondir");
        defer git.allocator.free(relative_common);
        if (!std.mem.eql(u8, backpointer, expected_pointer) or !std.mem.eql(u8, relative_common, "../..")) return error.UnknownWorktreeRegistration;
        tree.registration = registration;
        tree.registration_known = true;
    }

    pub fn removeWorktree(git: Git, tree: *Worktree) !void {
        if (git.runner.hasPending()) return error.ProcessCleanupPending;
        if (tree.state == .removed) return;
        if (tree.state == .reserved) return error.InvalidWorktreeState;
        if (!tree.registration_known) {
            const listed = try git.output(tree.repo, &.{ "worktree", "list", "--porcelain", "-z" });
            defer git.allocator.free(listed);
            try git.captureRegistration(tree, try registeredWorktree(listed, tree.path));
        }
        const checkout = if (tree.checkout) |*owned| owned else return error.WorktreeIdentityUnknown;
        const newly_staged = checkout.stage == null and !checkout.removed;
        if (newly_staged) {
            if (try exists(git.runner.io, tree.path)) try git.checkIdentity(tree);
            if (git.test_before_staging) |hook| try hook.run(hook.context, tree);
        }
        try stageOwned(tree.allocator, git.runner.io, checkout);
        if (newly_staged and !checkout.removed) {
            if (git.test_after_staging) |hook| try hook.run(hook.context, tree);
        }
        if (tree.registration) |*registration| try stageOwned(tree.allocator, git.runner.io, registration);
        try removeOwned(tree.allocator, git.runner.io, checkout);
        if (tree.registration) |*registration| try removeOwned(tree.allocator, git.runner.io, registration);
        tree.state = .removed;
    }
};

fn testCommand(git: Git, repo: []const u8, arguments: []const []const u8) !void {
    const raw = try git.output(repo, arguments);
    git.allocator.free(raw);
}

fn testCommit(git: Git, repo: []const u8) !void {
    try testCommand(git, repo, &.{ "add", "--all", "--", "." });
    try testCommand(git, repo, &.{ "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgSign=false", "commit", "--quiet", "-m", "fixture" });
}

fn testWrite(git: Git, repo: []const u8, name: []const u8, bytes: []const u8) !void {
    const path = try std.fs.path.join(git.allocator, &.{ repo, name });
    defer git.allocator.free(path);
    try std.Io.Dir.cwd().writeFile(git.runner.io, .{ .sub_path = path, .data = bytes });
}

fn findChange(changes: []const Change, path: []const u8) !Change {
    for (changes) |change| if (std.mem.eql(u8, path, change.path)) return change;
    return error.MissingExpectedChange;
}

const ReplacementFixture = struct {
    git: Git,
    relocated: []const u8,

    fn before(context: ?*anyopaque, tree: *Worktree) !void {
        const fixture: *ReplacementFixture = @ptrCast(@alignCast(context.?));
        try std.Io.Dir.renameAbsolute(tree.path, fixture.relocated, fixture.git.runner.io);
        try fixture.replace(tree.path);
    }

    fn after(context: ?*anyopaque, tree: *Worktree) !void {
        const fixture: *ReplacementFixture = @ptrCast(@alignCast(context.?));
        try fixture.replace(tree.path);
    }

    fn replace(fixture: ReplacementFixture, path: []const u8) !void {
        try std.Io.Dir.cwd().createDir(fixture.git.runner.io, path, .fromMode(0o700));
        try testWrite(fixture.git, path, "replacement-marker", "replacement must survive");
    }

    fn expectMarker(fixture: ReplacementFixture, path: []const u8) !void {
        const marker_path = try std.fs.path.join(fixture.git.allocator, &.{ path, "replacement-marker" });
        const marker = try std.Io.Dir.cwd().readFileAlloc(fixture.git.runner.io, marker_path, fixture.git.allocator, .limited(128));
        try std.testing.expectEqualStrings("replacement must survive", marker);
    }
};

test "selfupdate git: pinned Git operations and detached worktrees in both object formats" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    var runner = proc.Runner.init(allocator, io, &env);
    defer runner.cleanup() catch {};
    var diagnostic: Diagnostic = .{};
    const git: Git = .{ .runner = &runner, .allocator = arena, .diagnostic = &diagnostic };
    for ([_][]const u8{ "sha1", "sha256" }) |format| {
        const repo = try std.fs.path.join(arena, &.{ root, format });
        const object_format = try std.fmt.allocPrint(arena, "--object-format={s}", .{format});
        const init = try git.command(root, &.{ "init", "--quiet", "--initial-branch=main", object_format, "--", repo });
        if (init.code != 0 and std.mem.eql(u8, format, "sha256")) continue;
        try std.testing.expectEqual(@as(i32, 0), init.code);
        const original = "distinct original rename contents\n";
        const copy_source = "distinct copy source contents\n";
        const binary = "binary\x00\xff\r\n";
        try testWrite(git, repo, "old\tname\nfile", original);
        try testWrite(git, repo, "copy-source", copy_source);
        try testWrite(git, repo, "delete-me", "delete contents\n");
        try testWrite(git, repo, "type-change", "ordinary file\n");
        try testWrite(git, repo, "binary-file", binary);
        try testWrite(git, repo, "literal[sql].sql", "CREATE TABLE ordinary(value TEXT);\n");
        try std.Io.Dir.cwd().symLink(io, "literal[sql].sql", try std.fs.path.join(arena, &.{ repo, "symlink.sql" }), .{});
        try testCommit(git, repo);
        const base = try git.headSha(repo);
        try std.testing.expectEqual(if (std.mem.eql(u8, format, "sha256")) @as(usize, 64) else @as(usize, 40), base.len);
        try std.testing.expectEqualStrings(base, try git.resolveCommit(repo, "main"));
        try testCommand(git, repo, &.{ "update-ref", "refs/heads/--option-ref", base });
        try std.testing.expectEqualStrings(base, try git.resolveCommit(repo, "--option-ref"));
        try std.testing.expectError(error.GitCommandFailed, git.resolveCommit(repo, "--help"));
        try std.testing.expectError(error.GitCommandFailed, git.resolveCommit(repo, "missing-branch"));
        try std.testing.expect(diagnostic.code.? != 0);
        try std.testing.expect(diagnostic.cause == null);
        try std.testing.expect(std.mem.find(u8, diagnostic.commandText(), "rev-parse --verify --end-of-options missing-branch^{commit}") != null);
        try std.testing.expect(diagnostic.stderrText().len != 0);
        try std.testing.expectError(error.InvalidReference, git.resolveCommit(repo, "bad\x00ref"));
        try std.testing.expectError(error.InvalidReference, git.resolveCommit(repo, ""));
        try git.assertCleanTree(repo);
        try testWrite(git, repo, "untracked\nfile", "untracked");
        try std.testing.expectError(error.DirtyWorktree, git.assertCleanTree(repo));
        try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(arena, &.{ repo, "untracked\nfile" }));
        try testWrite(git, repo, "binary-file", "changed in working tree");
        try std.testing.expectError(error.DirtyWorktree, git.assertCleanTree(repo));
        const pinned_blob = (try git.readNew(repo, base, "binary-file")).?;
        try std.testing.expectEqualSlices(u8, binary, pinned_blob);
        try std.testing.expectEqualStrings("CREATE TABLE ordinary(value TEXT);\n", (try git.readNew(repo, base, "literal[sql].sql")).?);
        try std.testing.expect((try git.readNew(repo, base, "symlink.sql")) == null);
        try std.testing.expect((try git.readNew(repo, base, "literal*")) == null);
        try std.testing.expect((try git.readNew(repo, base, "absent")) == null);
        try std.testing.expectError(error.InvalidCommit, git.readNew(repo, "main", "binary-file"));
        try std.testing.expectError(error.InvalidPath, git.readNew(repo, base, "../binary-file"));
        try testWrite(git, repo, "binary-file", binary);
        try std.Io.Dir.renameAbsolute(try std.fs.path.join(arena, &.{ repo, "old\tname\nfile" }), try std.fs.path.join(arena, &.{ repo, "new\tname\nfile" }), io);
        try testWrite(git, repo, "copied\nfile", copy_source);
        try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(arena, &.{ repo, "delete-me" }));
        try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(arena, &.{ repo, "type-change" }));
        try std.Io.Dir.cwd().symLink(io, "copy-source", try std.fs.path.join(arena, &.{ repo, "type-change" }), .{});
        try testCommit(git, repo);
        const target = try git.headSha(repo);
        const changes = try git.changedFiles(repo, base, target);
        const stat = try git.diffStat(repo, base, target);
        try std.testing.expect(std.mem.find(u8, stat, "4 files changed") != null);
        try std.testing.expectEqual(@as(usize, 4), changes.len);
        const rename = try findChange(changes, "new\tname\nfile");
        try std.testing.expectEqualStrings("R100", rename.status);
        try std.testing.expectEqualStrings("old\tname\nfile", rename.old_path.?);
        const copy = try findChange(changes, "copied\nfile");
        try std.testing.expectEqualStrings("C100", copy.status);
        try std.testing.expectEqualStrings("copy-source", copy.old_path.?);
        try std.testing.expectEqualStrings("D", (try findChange(changes, "delete-me")).status);
        try std.testing.expectEqualStrings("T", (try findChange(changes, "type-change")).status);
        try std.testing.expectEqualStrings(base, try git.resolveCommit(repo, "--option-ref"));
        try std.testing.expectEqualStrings(target, try git.resolveCommit(repo, "main"));
        try std.testing.expectEqualStrings(original, (try git.readNew(repo, target, "new\tname\nfile")).?);
        try std.testing.expectError(error.InvalidCommit, git.changedFiles(repo, "--help", target));
        const worktree_path = try std.fmt.allocPrint(arena, "{s}/{s}-worktree\nowned", .{ root, format });
        var tree = try Worktree.init(arena, repo, worktree_path, base);
        defer tree.deinit(arena);
        try git.addWorktree(&tree);
        try std.testing.expectEqual(.ready, tree.state);
        try std.testing.expectEqualStrings(base, try git.headSha(tree.path));
        const detached = try git.command(tree.path, &.{ "symbolic-ref", "--quiet", "HEAD" });
        try std.testing.expectEqual(@as(i32, 1), detached.code);
        try git.assertCleanTree(tree.path);
        try testWrite(git, tree.path, "untracked", "generated file");
        try std.testing.expectError(error.DirtyWorktree, git.assertCleanTree(tree.path));
        runner.pending = .{ .cause = error.FixturePending };
        try std.testing.expectError(error.ProcessCleanupPending, git.removeWorktree(&tree));
        try std.testing.expect(try exists(io, tree.path));
        runner.pending = null;
        const relocated = try std.fmt.allocPrint(arena, "{s}.relocated", .{tree.path});
        try std.Io.Dir.renameAbsolute(tree.path, relocated, io);
        try std.Io.Dir.cwd().createDir(io, tree.path, .default_dir);
        try std.testing.expectError(error.WorktreeIdentityChanged, git.removeWorktree(&tree));
        try std.Io.Dir.deleteDirAbsolute(io, tree.path);
        try std.Io.Dir.renameAbsolute(relocated, tree.path, io);
        try git.removeWorktree(&tree);
        try git.removeWorktree(&tree);
        try std.testing.expectEqual(.removed, tree.state);
        try std.testing.expect(!try exists(io, tree.path));
        try std.testing.expectEqualStrings(target, try git.headSha(repo));
        try git.assertCleanTree(repo);
        const alias = try std.fmt.allocPrint(arena, "{s}/{s}-alias", .{ root, format });
        try std.Io.Dir.cwd().symLink(io, root, alias, .{});
        const aliased_path = try std.fmt.allocPrint(arena, "{s}/{s}-alias-worktree", .{ alias, format });
        var aliased = try Worktree.init(arena, repo, aliased_path, base);
        defer aliased.deinit(arena);
        try git.addWorktree(&aliased);
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}/{s}-alias-worktree", .{ root, format }), aliased.path);
        try git.removeWorktree(&aliased);
        try std.testing.expect(!try exists(io, aliased.path));
        const before_path = try std.fmt.allocPrint(arena, "{s}/{s}-before-stage", .{ root, format });
        var before = try Worktree.init(arena, repo, before_path, base);
        defer before.deinit(arena);
        try git.addWorktree(&before);
        var before_fixture: ReplacementFixture = .{ .git = git, .relocated = try std.fmt.allocPrint(arena, "{s}.original", .{before.path}) };
        var before_git = git;
        before_git.test_before_staging = .{ .context = &before_fixture, .run = ReplacementFixture.before };
        try std.testing.expectError(error.WorktreeIdentityChanged, before_git.removeWorktree(&before));
        try before_fixture.expectMarker(before.path);
        const preserved = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ before_fixture.relocated, "binary-file" }), arena, .limited(128));
        try std.testing.expectEqualSlices(u8, binary, preserved);
        try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(arena, &.{ before.path, "replacement-marker" }));
        try std.Io.Dir.deleteDirAbsolute(io, before.path);
        try std.Io.Dir.renameAbsolute(before_fixture.relocated, before.path, io);
        try git.removeWorktree(&before);
        const after_path = try std.fmt.allocPrint(arena, "{s}/{s}-after-stage", .{ root, format });
        var after = try Worktree.init(arena, repo, after_path, base);
        defer after.deinit(arena);
        try git.addWorktree(&after);
        const unrelated_path = try std.fmt.allocPrint(arena, "{s}/{s}-unrelated", .{ root, format });
        var unrelated = try Worktree.init(arena, repo, unrelated_path, base);
        defer unrelated.deinit(arena);
        try git.addWorktree(&unrelated);
        var after_fixture: ReplacementFixture = .{ .git = git, .relocated = "" };
        var after_git = git;
        after_git.test_after_staging = .{ .context = &after_fixture, .run = ReplacementFixture.after };
        try after_git.removeWorktree(&after);
        try after_fixture.expectMarker(after.path);
        try std.testing.expectEqual(.removed, after.state);
        const registrations = try git.output(repo, &.{ "worktree", "list", "--porcelain", "-z" });
        try std.testing.expect(!try registeredWorktree(registrations, after.path));
        try std.testing.expect(try registeredWorktree(registrations, unrelated.path));
        try std.testing.expectEqualStrings(base, try git.headSha(unrelated.path));
        try git.removeWorktree(&unrelated);
        const canceled_path = try std.fmt.allocPrint(arena, "{s}/{s}-canceled-worktree", .{ root, format });
        var canceled = try Worktree.init(arena, repo, canceled_path, base);
        defer canceled.deinit(arena);
        var abort: std.Io.Event = .unset;
        abort.set(io);
        var canceled_git = git;
        canceled_git.abort = &abort;
        try std.testing.expectError(error.Canceled, canceled_git.addWorktree(&canceled));
        if (runner.hasPending()) {
            try std.testing.expectError(error.ProcessCleanupPending, git.removeWorktree(&canceled));
            try runner.cleanup();
        }
        try git.removeWorktree(&canceled);
        try std.testing.expect(!try exists(io, canceled.path));
        const failed_path = try std.fmt.allocPrint(arena, "{s}/{s}-failed-worktree", .{ root, format });
        const missing = try arena.alloc(u8, base.len);
        @memset(missing, '0');
        var failed = try Worktree.init(arena, repo, failed_path, missing);
        defer failed.deinit(arena);
        try std.testing.expectError(error.GitCommandFailed, git.addWorktree(&failed));
        try git.removeWorktree(&failed);
        try std.testing.expect(!try exists(io, failed.path));
        const existing_path = try std.fmt.allocPrint(arena, "{s}/{s}-preexisting", .{ root, format });
        try std.Io.Dir.cwd().createDir(io, existing_path, .default_dir);
        try testWrite(git, existing_path, "preserved", "preserve this file");
        var existing = try Worktree.init(arena, repo, existing_path, base);
        defer existing.deinit(arena);
        try std.testing.expectError(error.PathAlreadyExists, git.addWorktree(&existing));
        try std.testing.expectError(error.InvalidWorktreeState, git.removeWorktree(&existing));
        try std.testing.expect(try exists(io, try std.fs.path.join(arena, &.{ existing_path, "preserved" })));
    }
}

test "selfupdate git: pinned tree entries accept only exact regular blobs" {
    const regular = "100644 blob 0123456789012345678901234567890123456789\todd\tname.sql\x00";
    try std.testing.expect(try regularBlob(regular, "odd\tname.sql"));
    try std.testing.expect(try regularBlob("100755 blob 0123456789012345678901234567890123456789\tscript\x00", "script"));
    try std.testing.expect(!try regularBlob("120000 blob 0123456789012345678901234567890123456789\tlink.sql\x00", "link.sql"));
    try std.testing.expect(!try regularBlob("040000 tree 0123456789012345678901234567890123456789\tdir\x00", "dir"));
    try std.testing.expect(!try regularBlob("160000 commit 0123456789012345678901234567890123456789\tmodule\x00", "module"));
    try std.testing.expect(!try regularBlob("", "missing"));
    try std.testing.expectError(error.BadTreeOutput, regularBlob(regular, "another.sql"));
    try std.testing.expectError(error.BadTreeOutput, regularBlob("100644 blob bad\tfile\x00", "file"));
    try std.testing.expectError(error.BadTreeOutput, regularBlob("100644 blob 0123456789012345678901234567890123456789\tfile", "file"));
    try std.testing.expectError(error.BadTreeOutput, regularBlob("100644 blob 0123456789012345678901234567890123456789\tfile\x00\x00", "file"));
}

fn worktreeAllocationProbe(allocator: Allocator) !void {
    const tree = try Worktree.init(allocator, "/source", "/owned/work", "0123456789012345678901234567890123456789");
    defer tree.deinit(allocator);
}

test "selfupdate git: worktree handle frees partial ownership on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, worktreeAllocationProbe, .{});
}

test "selfupdate git: canonical paths retain their exact allocator ownership" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "repo", .fromMode(0o700));
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const repo = try std.fs.path.join(allocator, &.{ root, "repo" });
    defer allocator.free(repo);
    const path = try std.fs.path.join(allocator, &.{ root, "checkout" });
    defer allocator.free(path);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var runner = proc.Runner.init(allocator, io, &env);
    var git: Git = .{ .allocator = allocator, .runner = &runner };
    var tree = try Worktree.init(allocator, repo, path, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    defer tree.deinit(allocator);
    try git.canonicalize(&tree);
    try std.testing.expectEqualStrings(repo, tree.repo);
    try std.testing.expectEqualStrings(path, tree.path);
}

test "selfupdate git: failure diagnostics retain bounded output without allocations" {
    var diagnostic: Diagnostic = .{};
    const long: [5000]u8 = @splat('x');
    diagnostic.record(&.{ "diff", &long }, 128, null, &long, &long);
    try std.testing.expectEqual(@as(?i32, 128), diagnostic.code);
    try std.testing.expect(diagnostic.command_truncated);
    try std.testing.expect(diagnostic.stdout_truncated);
    try std.testing.expect(diagnostic.stderr_truncated);
    try std.testing.expectEqual(@as(usize, 512), diagnostic.commandText().len);
    try std.testing.expectEqual(@as(usize, 2048), diagnostic.stdoutText().len);
    try std.testing.expectEqual(@as(usize, 4096), diagnostic.stderrText().len);
    diagnostic.record(&.{"status"}, null, error.Timeout, "", "");
    try std.testing.expect(diagnostic.code == null);
    try std.testing.expectEqual(error.Timeout, diagnostic.cause.?);
    try std.testing.expectEqualStrings("status", diagnostic.commandText());
}

test "selfupdate git: conflicting restoration retains foreign quarantine and original" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const owned_path = try std.fs.path.join(allocator, &.{ root_buffer[0..root_len], "owned" });
    defer allocator.free(owned_path);
    try tmp.dir.createDir(io, "owned", .fromMode(0o700));
    try tmp.dir.writeFile(io, .{ .sub_path = "owned/original-marker", .data = "original" });
    var owned = try openOwned(allocator, io, owned_path);
    defer owned.deinit(allocator, io);
    try tmp.dir.rename("owned", tmp.dir, "relocated", io);
    try tmp.dir.createDir(io, "quarantine", .fromMode(0o700));
    try tmp.dir.createDir(io, "quarantine/tree", .fromMode(0o700));
    try tmp.dir.writeFile(io, .{ .sub_path = "quarantine/tree/foreign-marker", .data = "foreign" });
    try tmp.dir.createDir(io, "owned", .fromMode(0o700));
    try tmp.dir.writeFile(io, .{ .sub_path = "owned/occupied-marker", .data = "occupied" });
    owned.stage = .{
        .name = try allocator.dupe(u8, "quarantine"),
        .directory = try tmp.dir.openDir(io, "quarantine", .{ .follow_symlinks = false }),
        .moved = true,
    };
    try std.testing.expectError(error.WorktreeCleanupConflict, stageOwned(allocator, io, &owned));
    for ([_][]const u8{ "relocated/original-marker", "quarantine/tree/foreign-marker", "owned/occupied-marker" }) |path| {
        _ = try tmp.dir.statFile(io, path, .{ .follow_symlinks = false });
    }
    try std.testing.expect(owned.stage != null);
    try tmp.dir.deleteFile(io, "owned/occupied-marker");
    try tmp.dir.deleteDir(io, "owned");
    try std.testing.expectError(error.WorktreeIdentityChanged, stageOwned(allocator, io, &owned));
    try std.testing.expect(owned.stage == null);
    _ = try tmp.dir.statFile(io, "owned/foreign-marker", .{ .follow_symlinks = false });
    _ = try tmp.dir.statFile(io, "relocated/original-marker", .{ .follow_symlinks = false });
}
