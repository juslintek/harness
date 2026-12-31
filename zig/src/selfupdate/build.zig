const std = @import("std");
const proc = @import("proc.zig");
const git_mod = @import("git.zig");
const owned_mod = @import("owned_directory.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    worktree: []const u8,
    commit: []const u8,
    version_directory: []const u8,
    fresh_linux_runs: bool,
};

pub const Bundle = struct {
    directory: []const u8,
    executable: []const u8,
    hook: []const u8,
    mcp_helper: []const u8,
    ui: []const u8,
    adapters: []const u8,
    version: []const u8,

    pub fn deinit(bundle: Bundle, allocator: Allocator) void {
        inline for (@typeInfo(Bundle).@"struct".field_names) |field| allocator.free(@field(bundle, field));
    }
};

pub const Failure = struct {
    step: []const u8 = "",
    code: ?i32 = null,
    cause: ?anyerror = null,
    stderr: [4096]u8 = undefined,
    stderr_len: usize = 0,

    pub fn stderrText(failure: *const Failure) []const u8 {
        return failure.stderr[0..failure.stderr_len];
    }
};

pub const Builder = struct {
    runner: *proc.Runner,
    allocator: Allocator,
    git: git_mod.Git,
    abort: ?*std.Io.Event = null,
    bun: []const u8 = "bun",
    zig: []const u8 = "zig",
    timeout_ms: i64 = 600_000,
    failure: Failure = .{},
    owned_directory: ?[]const u8 = null,
    owner: ?owned_mod.OwnedDirectory = null,

    pub fn build(self: *Builder, options: Options) !Bundle {
        if (self.owned_directory != null) return error.BuildAlreadyStarted;
        if (!git_mod.isObjectId(options.commit)) return error.InvalidCommit;
        const io = self.runner.io;
        var temporary = std.heap.ArenaAllocator.init(self.allocator);
        defer temporary.deinit();
        const arena = temporary.allocator();
        const worktree = try std.Io.Dir.cwd().realPathFileAlloc(io, options.worktree, arena);
        if (!std.fs.path.isAbsolute(options.version_directory)) return error.InvalidBundlePath;
        const parent = std.fs.path.dirname(options.version_directory) orelse return error.InvalidBundlePath;
        const basename = std.fs.path.basename(options.version_directory);
        if (basename.len == 0 or std.mem.eql(u8, basename, ".") or std.mem.eql(u8, basename, "..")) return error.InvalidBundlePath;
        const real_parent = try std.Io.Dir.cwd().realPathFileAlloc(io, parent, arena);
        const directory = try std.fs.path.join(arena, &.{ real_parent, basename });
        if (within(worktree, directory) or within(directory, worktree)) return error.OverlappingPaths;
        try self.assertPinned(worktree, options.commit);
        const owned = try self.allocator.dupe(u8, directory);
        errdefer if (self.owned_directory == null) self.allocator.free(owned);
        try std.Io.Dir.cwd().createDir(io, directory, .fromMode(0o700));
        self.owned_directory = owned;
        self.owner = try owned_mod.openOwned(self.allocator, io, directory);
        const code = try checkoutDirectory(arena, io, worktree, "code");
        const ui = try checkoutDirectory(arena, io, worktree, "ui");
        const zig = try checkoutDirectory(arena, io, worktree, "zig");
        _ = try self.step(arena, "install adapters", code, &.{ self.bun, "install", "--frozen-lockfile" });
        _ = try self.step(arena, "install UI", ui, &.{ self.bun, "install", "--frozen-lockfile" });
        _ = try self.step(arena, "check UI", ui, &.{ self.bun, "run", "check" });
        _ = try self.step(arena, "build UI", ui, &.{ self.bun, "run", "build" });
        _ = try self.step(arena, "format native", zig, &.{ self.zig, "fmt", "--check", "src", "build.zig" });
        const commit_flag = try std.fmt.allocPrint(arena, "-Dcommit={s}", .{options.commit});
        const fresh_flag = if (options.fresh_linux_runs) "-Dfresh-linux-runs=true" else "-Dfresh-linux-runs=false";
        _ = try self.step(arena, "test native", zig, &.{ self.zig, "build", "test", "-Doptimize=ReleaseSafe", commit_flag, fresh_flag });
        try self.assertPinned(worktree, options.commit);
        _ = try self.step(arena, "build native", zig, &.{ self.zig, "build", "-Doptimize=ReleaseSafe", commit_flag, fresh_flag, "--prefix", directory });
        try self.assertPinned(worktree, options.commit);
        try self.assertOwned();
        const executable = try std.fs.path.join(arena, &.{ directory, "bin", "harness" });
        const hook = try std.fs.path.join(arena, &.{ directory, "bin", "harness-hook" });
        const mcp_helper = try std.fs.path.join(arena, &.{ directory, "bin", "harness-mcp-stdio" });
        const bin = try std.fs.path.join(arena, &.{ directory, "bin" });
        if ((try std.Io.Dir.cwd().statFile(io, bin, .{ .follow_symlinks = false })).kind != .directory) return error.InvalidBundleExecutable;
        const installed_bin = try self.owner.?.directory.openDir(io, "bin", .{ .iterate = true, .follow_symlinks = false });
        defer installed_bin.close(io);
        try installed_bin.setPermissions(io, .fromMode(0o700));
        for ([_][]const u8{ executable, hook, mcp_helper }) |path| try executableFile(io, path);
        const metadata = try self.step(arena, "candidate metadata", directory, &.{ executable, "version", "--json" });
        const version = try validateMetadata(arena, metadata.stdout, options.commit, options.fresh_linux_runs);
        const retained_ui = try std.fs.path.join(arena, &.{ directory, "ui" });
        const retained_adapters = try std.fs.path.join(arena, &.{ directory, "adapters" });
        try copyTree(arena, io, try std.fs.path.join(arena, &.{ ui, "dist" }), retained_ui);
        try copyTree(arena, io, try std.fs.path.join(arena, &.{ code, "node_modules" }), retained_adapters);
        try self.assertPinned(worktree, options.commit);
        try self.assertOwned();
        const receipt = try self.owner.?.directory.createFile(io, "version.json", .{ .exclusive = true, .permissions = .fromMode(0o600) });
        defer receipt.close(io);
        var receipt_buffer: [1024]u8 = undefined;
        var receipt_writer = receipt.writer(io, &receipt_buffer);
        try receipt_writer.interface.writeAll(metadata.stdout);
        try receipt_writer.interface.flush();
        var bundle: Bundle = undefined;
        var initialized: usize = 0;
        errdefer inline for (@typeInfo(Bundle).@"struct".field_names, 0..) |field, index| {
            if (index < initialized) self.allocator.free(@field(bundle, field));
        };
        const values = .{ directory, executable, hook, mcp_helper, retained_ui, retained_adapters, version };
        inline for (@typeInfo(Bundle).@"struct".field_names, values) |field, value| {
            @field(bundle, field) = try self.allocator.dupe(u8, value);
            initialized += 1;
        }
        return bundle;
    }

    pub fn cleanup(self: *Builder) !void {
        if (self.runner.hasPending()) return error.ProcessCleanupPending;
        if (self.owner) |*owner| {
            try owned_mod.removeOwned(self.allocator, self.runner.io, owner);
        } else if (self.owned_directory != null) return error.BundleOwnershipUnknown;
    }

    pub fn deinit(self: *Builder) void {
        if (self.owner) |owner| owner.deinit(self.allocator, self.runner.io);
        self.owner = null;
        if (self.owned_directory) |directory| self.allocator.free(directory);
        self.owned_directory = null;
    }

    fn assertOwned(self: *Builder) !void {
        const owner = self.owner orelse return error.BundleOwnershipUnknown;
        const identity = try owned_mod.directoryIdentity(self.runner.io, self.owned_directory.?);
        if (!owned_mod.sameIdentity(identity, owner.identity)) return error.BundleIdentityChanged;
    }

    fn assertPinned(self: *Builder, worktree: []const u8, commit: []const u8) !void {
        var git = self.git;
        git.abort = self.abort;
        const head = try git.headSha(worktree);
        defer git.allocator.free(head);
        if (!std.mem.eql(u8, head, commit)) return error.WorktreeCommitChanged;
        try git.assertCleanTree(worktree);
    }

    fn step(self: *Builder, arena: Allocator, label: []const u8, cwd: []const u8, argv: []const []const u8) !proc.Result {
        self.failure = .{ .step = label };
        const captured = self.runner.run(arena, .{ .argv = argv, .cwd = cwd, .timeout_ms = self.timeout_ms, .abort = self.abort }) catch |err| {
            self.failure.cause = err;
            return err;
        };
        self.failure.code = captured.code;
        self.failure.stderr_len = @min(captured.stderr.len, self.failure.stderr.len);
        @memcpy(self.failure.stderr[0..self.failure.stderr_len], captured.stderr[0..self.failure.stderr_len]);
        if (captured.code != 0) return error.BuildCommandFailed;
        return captured;
    }
};

pub fn validateMetadata(allocator: Allocator, encoded: []const u8, commit: []const u8, fresh_linux_runs: bool) ![]const u8 {
    if (!git_mod.isObjectId(commit)) return error.InvalidCommit;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, encoded, .{}) catch return error.InvalidCandidateMetadata;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidCandidateMetadata;
    const fields = parsed.value.object;
    const backend = fields.get("backend") orelse return error.InvalidCandidateMetadata;
    const pin = fields.get("commit") orelse return error.InvalidCandidateMetadata;
    const fresh = fields.get("freshLinuxRuns") orelse return error.InvalidCandidateMetadata;
    const version = fields.get("version") orelse return error.InvalidCandidateMetadata;
    if (backend != .string or !std.mem.eql(u8, backend.string, "zig")) return error.CandidateBackendMismatch;
    if (pin != .string or !std.mem.eql(u8, pin.string, commit)) return error.CandidateCommitMismatch;
    if (fresh != .bool or fresh.bool != fresh_linux_runs) return error.CandidateBuildSettingMismatch;
    if (version != .string or version.string.len == 0) return error.InvalidCandidateMetadata;
    return allocator.dupe(u8, version.string);
}

fn within(root: []const u8, path: []const u8) bool {
    return std.mem.eql(u8, root, path) or (std.mem.startsWith(u8, path, root) and path.len > root.len and path[root.len] == '/');
}

fn checkoutDirectory(allocator: Allocator, io: std.Io, worktree: []const u8, name: []const u8) ![]const u8 {
    const path = try std.fs.path.join(allocator, &.{ worktree, name });
    defer allocator.free(path);
    const resolved = try std.Io.Dir.cwd().realPathFileAlloc(io, path, allocator);
    errdefer allocator.free(resolved);
    if (!within(worktree, resolved)) return error.CheckoutDirectoryEscape;
    return resolved;
}

fn executableFile(io: std.Io, path: []const u8) !void {
    if ((try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })).kind != .file) return error.InvalidBundleExecutable;
    try std.Io.Dir.cwd().access(io, path, .{ .execute = true });
}

pub fn copyTree(allocator: Allocator, io: std.Io, source: []const u8, destination: []const u8) !void {
    const real_source = try std.Io.Dir.cwd().realPathFileAlloc(io, source, allocator);
    defer allocator.free(real_source);
    if ((try std.Io.Dir.cwd().statFile(io, source, .{ .follow_symlinks = false })).kind != .directory) return error.InvalidBundleSource;
    try copyDirectory(allocator, io, real_source, real_source, destination, 0);
}

fn copyDirectory(allocator: Allocator, io: std.Io, root: []const u8, source: []const u8, destination: []const u8, depth: usize) anyerror!void {
    if (depth > 128) return error.BundleDepthExceeded;
    const directory = try std.Io.Dir.openDirAbsolute(io, source, .{ .iterate = true, .follow_symlinks = false });
    defer directory.close(io);
    try std.Io.Dir.cwd().createDir(io, destination, .fromMode(0o700));
    var entries = directory.iterate();
    while (try entries.next(io)) |entry| {
        const origin = try std.fs.path.join(allocator, &.{ source, entry.name });
        defer allocator.free(origin);
        const target = try std.fs.path.join(allocator, &.{ destination, entry.name });
        defer allocator.free(target);
        const stat = try directory.statFile(io, entry.name, .{ .follow_symlinks = false });
        switch (stat.kind) {
            .directory => try copyDirectory(allocator, io, root, origin, target, depth + 1),
            .file => try directory.copyFile(entry.name, .cwd(), target, io, .{ .replace = false }),
            .sym_link => {
                var link_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const link_len = try directory.readLink(io, entry.name, &link_buffer);
                const link = link_buffer[0..link_len];
                if (std.fs.path.isAbsolute(link)) return error.BundleSymlinkEscape;
                const resolved = try std.Io.Dir.cwd().realPathFileAlloc(io, origin, allocator);
                defer allocator.free(resolved);
                if (!within(root, resolved)) return error.BundleSymlinkEscape;
                try std.Io.Dir.cwd().symLink(io, link, target, .{});
            },
            else => return error.InvalidBundleEntry,
        }
    }
}
