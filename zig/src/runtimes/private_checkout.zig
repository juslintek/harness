const std = @import("std");
const builtin = @import("builtin");
const checkout_owners = @import("checkout_owners.zig");
const raw_process = @import("raw_process.zig");

pub const Error = error{
    InvalidCheckoutOwner,
    UnsupportedSourceRepository,
    IncompletePrivateCheckout,
    PreparationCleanupFailed,
    InvalidRunId,
    InvalidPath,
    OverlappingPaths,
    InvalidTrustedGit,
    GitCommandFailed,
    UnconfirmedGitPublication,
    GitTimeout,
    GitCanceled,
    GitStdoutTooLong,
    GitStderrTooLong,
    GitCleanupFailed,
    GitCleanupPending,
    SourceReferenceConflict,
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

    fn uploadPackArg(git: TrustedGit, allocator: std.mem.Allocator, strict_source: bool) ![]u8 {
        const subcommand = if (std.mem.eql(u8, git.upload_pack, git.executable)) " upload-pack" else "";
        return std.fmt.allocPrint(allocator, "--upload-pack={s}{s}{s}", .{ git.upload_pack, subcommand, if (strict_source) " --strict" else "" });
    }

    pub fn cloneLocal(git: TrustedGit, allocator: std.mem.Allocator, io: std.Io, source: []const u8, checkout: []const u8, private_git: []const u8, empty_template: []const u8) !CloneOutcome {
        return git.cloneLocalImpl(allocator, io, source, checkout, private_git, empty_template, false);
    }

    fn cloneLocalImpl(git: TrustedGit, allocator: std.mem.Allocator, io: std.Io, source: []const u8, checkout: []const u8, private_git: []const u8, empty_template: []const u8, strict_source: bool) !CloneOutcome {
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
        const upload_arg = try git.uploadPackArg(allocator, strict_source);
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
    interview_revision: ?[]const u8 = null,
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

    fn trustedGit(context: CanonicalContext) TrustedGit {
        return .{
            .executable = context.git_executable,
            .upload_pack = context.upload_pack,
            .exec_path = context.git_exec_path,
            .home = context.git_home,
            .xdg_config_home = context.xdg_config_home,
            .temp_dir = context.temp_dir,
            .template_dir = context.empty_template,
        };
    }

    pub fn deinit(context: CanonicalContext, allocator: std.mem.Allocator) void {
        inline for (.{ context.home, context.source_worktree, context.checkout_path, context.private_git_dir, context.controls_path, context.git_executable, context.upload_pack, context.git_exec_path, context.git_home, context.xdg_config_home, context.temp_dir, context.empty_template }) |path| allocator.free(path);
        if (context.source_git_dir) |path| allocator.free(path);
    }
};

pub fn canonicalContext(allocator: std.mem.Allocator, io: std.Io, input: FilesystemContextInput) !CanonicalContext {
    return resolveContext(allocator, io, input, false);
}

fn resolveContext(allocator: std.mem.Allocator, io: std.Io, input: FilesystemContextInput, existing_owner: bool) !CanonicalContext {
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
    try validateDerivedParents(allocator, io, home, paths, existing_owner);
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

pub const LinuxOwnerProposal = union(enum) {
    proposed: struct {
        owner: checkout_owners.NewOwner,
        default_branch: ?[]const u8,
    },
    failed: raw_process.Failure,
};

pub fn proposeLinuxOwnerWithSourceLockHeld(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, input: FilesystemContextInput) !LinuxOwnerProposal {
    return inspectLinuxOwner(arena, allocator, io, input);
}

fn inspectLinuxOwner(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, input: FilesystemContextInput) !LinuxOwnerProposal {
    var failure: ?raw_process.Failure = null;
    return proposeLinuxOwnerImpl(arena, allocator, io, input, &failure) catch |err| {
        if (failure) |failed| return .{ .failed = failed };
        return err;
    };
}

pub fn inspectInterviewSource(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, input: FilesystemContextInput) !LinuxOwnerProposal {
    if (input.interview_revision == null) return error.InvalidInterviewSource;
    return inspectLinuxOwner(arena, allocator, io, input);
}

fn requireEmptyInterviewRepo(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, git: TrustedGit, git_dir: []const u8, revision: []const u8, failure: *?raw_process.Failure) !void {
    const head = try runGit(arena, allocator, io, git, &.{ "--no-replace-objects", "--git-dir", git_dir, "rev-list", "--parents", "-n", "1", "HEAD" }, failure);
    if (!std.mem.eql(u8, head, revision)) return error.InvalidInterviewSource;
    const entries = try runGit(arena, allocator, io, git, &.{ "--no-replace-objects", "--git-dir", git_dir, "ls-tree", "--name-only", revision }, failure);
    if (entries.len != 0) return error.InvalidInterviewSource;
    const tree_ref = try std.fmt.allocPrint(arena, "{s}^{{tree}}", .{revision});
    const tree = try runGit(arena, allocator, io, git, &.{ "--no-replace-objects", "--git-dir", git_dir, "rev-parse", "--verify", tree_ref }, failure);
    const objects = try runGit(arena, allocator, io, git, &.{ "--no-replace-objects", "--git-dir", git_dir, "cat-file", "--batch-all-objects", "--batch-check=%(objectname)" }, failure);
    var lines = std.mem.tokenizeScalar(u8, objects, '\n');
    const first = lines.next() orelse return error.InvalidInterviewSource;
    const second = lines.next() orelse return error.InvalidInterviewSource;
    const eql = std.mem.eql;
    if (lines.next() != null or !((eql(u8, first, revision) and eql(u8, second, tree)) or
        (eql(u8, second, revision) and eql(u8, first, tree)))) return error.InvalidInterviewSource;
}

fn proposeLinuxOwnerImpl(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, input: FilesystemContextInput, failure: *?raw_process.Failure) !LinuxOwnerProposal {
    const context = try canonicalContext(arena, io, input);
    const source_git = try standaloneSourceGit(arena, io, context);
    if (std.mem.findAny(u8, context.private_git_dir, "\r\n") != null) return error.InvalidPath;
    const git = context.trustedGit();
    _ = try readSourceConfig(arena, allocator, io, git, context.source_worktree, source_git, null, failure);
    const format = try verifySourceTopology(arena, allocator, io, git, source_git, null, failure);
    const bare = try runGit(arena, allocator, io, git, &.{ "--git-dir", source_git, "rev-parse", "--is-bare-repository" }, failure);
    if (!std.mem.eql(u8, bare, "false")) return error.UnsupportedSourceRepository;
    const base = try runGit(arena, allocator, io, git, &.{ "--no-replace-objects", "--git-dir", source_git, "rev-parse", "--verify", "HEAD" }, failure);
    if (!validOid(base, format)) return error.UnsupportedSourceRepository;
    const kind = try runGit(arena, allocator, io, git, &.{ "--no-replace-objects", "--git-dir", source_git, "cat-file", "-t", base }, failure);
    if (!std.mem.eql(u8, kind, "commit")) return error.UnsupportedSourceRepository;
    if (input.interview_revision) |revision|
        try requireEmptyInterviewRepo(arena, allocator, io, git, source_git, revision, failure);
    const default_branch = sourceDefaultBranch(arena, allocator, io, git, source_git, format, failure) catch |err| blk: {
        if (err == error.Canceled or err == error.OutOfMemory) return err;
        if (failure.*) |failed| {
            if (failed.survivor != null or failed.cleanup_error != null) return err;
            failure.* = null;
        }
        std.log.warn("source default branch could not be verified: {t}", .{err});
        break :blk null;
    };
    return .{ .proposed = .{
        .owner = .{
            .ownerId = try arena.dupe(u8, input.owner_id),
            .canonicalSourceRepo = context.source_worktree,
            .sourceGitDir = source_git,
            .checkoutPath = context.checkout_path,
            .privateGitDir = context.private_git_dir,
            .objectFormat = format,
            .baseOid = base,
            .storageMode = .@"linux-srt-v1",
        },
        .default_branch = default_branch,
    } };
}

fn sourceDefaultBranch(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, git: TrustedGit, git_dir: []const u8, format: checkout_owners.ObjectFormat, failure: *?raw_process.Failure) !?[]const u8 {
    const origin_prefix = "refs/remotes/origin/";
    const origin_head = try readLooseSourceRef(arena, io, git_dir, origin_prefix ++ "HEAD");
    const origin_target = if (origin_head) |head| std.mem.cutPrefix(u8, head, "ref: ") else null;
    if (origin_head != null and origin_target == null and !validOid(origin_head.?, format)) return null;

    const ref = origin_target orelse blk: {
        const head = (try readLooseSourceRef(arena, io, git_dir, "HEAD")) orelse return null;
        break :blk std.mem.cutPrefix(u8, head, "ref: ") orelse return null;
    };
    const branch = std.mem.cutPrefix(u8, ref, if (origin_target != null) origin_prefix else "refs/heads/") orelse return null;
    if (branch.len == 0 or !std.unicode.utf8ValidateSlice(ref) or std.mem.findScalar(u8, ref, 0) != null) return null;
    _ = try runGit(arena, allocator, io, git, &.{ "check-ref-format", ref }, failure);
    _ = try runGit(arena, allocator, io, git, &.{ "--git-dir", git_dir, "check-ref-format", "--branch", branch }, failure);

    const loose = try readLooseSourceRef(arena, io, git_dir, ref);
    if (loose) |oid| if (!validOid(oid, format)) return null;
    const oid = try runGit(arena, allocator, io, git, &.{ "--no-replace-objects", "--git-dir", git_dir, "show-ref", "--verify", "--hash", "--", ref }, failure);
    if (!validOid(oid, format) or (loose != null and !std.mem.eql(u8, oid, loose.?))) return null;
    const kind = try runGit(arena, allocator, io, git, &.{ "--no-replace-objects", "--git-dir", git_dir, "cat-file", "-t", oid }, failure);
    return if (std.mem.eql(u8, kind, "commit")) branch else null;
}

fn readLooseSourceRef(arena: std.mem.Allocator, io: std.Io, git_dir: []const u8, ref: []const u8) !?[]const u8 {
    const path = try std.fs.path.join(arena, &.{ git_dir, ref });
    requireNoSymlinkComponents(io, path) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    try requireSingleLinkFile(io, path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(std.Io.Dir.max_path_bytes));
    return std.mem.trimEnd(u8, bytes, "\n");
}

pub const Preparation = enum { created, reused };

pub const PreparationOutcome = union(enum) {
    prepared: Preparation,
    failed: raw_process.Failure,
    deferred_cleanup: DeferredPreparationCleanup,
};

pub const DeferredPreparationCleanup = struct {
    cause: anyerror,
    failure: ?raw_process.Failure,
    stage: DeferredStageCleanup,
};

pub const DeferredStageCleanup = struct {
    path: []u8,
    identity: DirectoryIdentity,
    cleanup_error: ?anyerror = null,
};

// Only plain standalone sources are supported. The caller must protect both repositories
// throughout this operation and exclude active workers for this owner.
pub fn prepareOwned(allocator: std.mem.Allocator, io: std.Io, input: FilesystemContextInput, owner: checkout_owners.Owner) !PreparationOutcome {
    if (owner.storageMode != .legacy) return error.InvalidCheckoutOwner;
    return prepareWithLayout(allocator, io, input, owner, null);
}

pub fn prepareLinuxOwned(allocator: std.mem.Allocator, io: std.Io, input: FilesystemContextInput, owner: checkout_owners.Owner) !PreparationOutcome {
    if (owner.storageMode != .@"linux-srt-v1") return error.InvalidCheckoutOwner;
    if (builtin.os.tag != .linux or std.c.geteuid() == 0) return error.UnsupportedSandboxLayout;
    var deferred_stage: ?DeferredStageCleanup = null;
    return prepareWithLayout(allocator, io, input, owner, &deferred_stage);
}

fn prepareWithLayout(allocator: std.mem.Allocator, io: std.Io, input: FilesystemContextInput, owner: checkout_owners.Owner, deferred_stage: ?*?DeferredStageCleanup) !PreparationOutcome {
    var failure: ?raw_process.Failure = null;
    const prepared = prepareOwnedImpl(allocator, io, input, owner, &failure, deferred_stage) catch |err| {
        if (deferred_stage) |stage_owner| if (stage_owner.*) |stage| return .{ .deferred_cleanup = .{ .cause = err, .failure = failure, .stage = stage } };
        if (failure) |failed| return .{ .failed = failed };
        return err;
    };
    return .{ .prepared = prepared };
}

fn prepareOwnedImpl(allocator: std.mem.Allocator, io: std.Io, input: FilesystemContextInput, owner: checkout_owners.Owner, failure: *?raw_process.Failure, deferred_stage: ?*?DeferredStageCleanup) !Preparation {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const context = try resolveContext(arena, io, input, true);
    const branch = try std.fmt.allocPrint(arena, "harness/{s}", .{input.owner_id});
    const branch_ref = try std.fmt.allocPrint(arena, "refs/heads/{s}", .{branch});
    if (!std.mem.eql(u8, owner.ownerId, input.owner_id) or !std.mem.eql(u8, owner.branch, branch) or
        !std.mem.eql(u8, owner.publicRef, branch_ref) or !std.mem.eql(u8, owner.canonicalSourceRepo, context.source_worktree) or
        !std.mem.eql(u8, owner.sourceGitDir, context.source_git_dir.?) or !std.mem.eql(u8, owner.checkoutPath, context.checkout_path) or
        !std.mem.eql(u8, owner.privateGitDir, context.private_git_dir) or
        (owner.state != .preparing and owner.state != .ready) or
        !validOid(owner.baseOid, owner.objectFormat)) return error.InvalidCheckoutOwner;

    const source_git = try standaloneSourceGit(arena, io, context);
    const git = context.trustedGit();
    if (input.interview_revision) |revision|
        if (!std.mem.eql(u8, revision, owner.baseOid)) return error.InvalidInterviewSource;
    const dir = std.Io.Dir.cwd();
    const owner_dir = std.fs.path.dirname(owner.privateGitDir).?;
    if (std.mem.findAny(u8, owner.privateGitDir, "\r\n") != null) return error.InvalidPath;
    const pointer_path = try std.fs.path.join(arena, &.{ owner.checkoutPath, ".git" });
    const config_path = try std.fs.path.join(arena, &.{ owner.privateGitDir, "config" });
    const seal_path = try std.fs.path.join(arena, &.{ context.controls_path, "prepared" });
    const intent_path = try std.fs.path.join(arena, &.{ context.controls_path, "preparation" });
    const staged_checkout = try std.fs.path.join(arena, &.{ owner_dir, "checkout" });
    const pointer = try std.fmt.allocPrint(arena, "gitdir: {s}\n", .{owner.privateGitDir});
    const seal = try sourceSeal(arena, io, owner);
    const base_commit = try std.fmt.allocPrint(arena, "{s}^{{commit}}", .{owner.baseOid});

    const private_parent = std.fs.path.dirname(owner_dir).?;
    const checkout_parent = std.fs.path.dirname(owner.checkoutPath).?;
    try dir.createDirPath(io, private_parent);
    const lock_path = try std.fmt.allocPrint(arena, "{s}/.prepare-{s}.lock", .{ private_parent, owner.ownerId });
    if (dir.createFile(io, lock_path, .{ .exclusive = true, .permissions = .fromMode(0o600) })) |created| {
        created.close(io);
    } else |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    }
    try requireSingleLinkFile(io, lock_path);
    const lock = try dir.openFile(io, lock_path, .{ .follow_symlinks = false, .lock = .exclusive });
    defer lock.close(io);

    if (!try pathExists(io, owner_dir)) {
        if (owner.state != .preparing or try pathExists(io, owner.checkoutPath)) return error.IncompletePrivateCheckout;
        const private_config = try sourcePrivateConfig(arena, allocator, io, git, owner, failure);
        _ = try verifySourceTopology(arena, allocator, io, git, source_git, owner.objectFormat, failure);
        try dir.createDirPath(io, checkout_parent);
        const private_parent_identity = try directoryIdentity(io, private_parent);
        const checkout_parent_identity = try directoryIdentity(io, checkout_parent);
        if (!private_parent_identity.sameMount(checkout_parent_identity)) return error.InvalidFilesystemContext;
        var nonce: [16]u8 = undefined;
        try io.randomSecure(&nonce);
        const stage = try std.fmt.allocPrint(arena, "{s}/.prepare-{x}", .{ private_parent, &nonce });
        const owned_stage = if (deferred_stage != null) try allocator.dupe(u8, stage) else null;
        var stage_transferred = false;
        defer if (!stage_transferred) if (owned_stage) |path| allocator.free(path);
        try std.Io.Dir.createDirAbsolute(io, stage, .fromMode(0o700));
        const identity = try directoryIdentity(io, stage);
        materializeOwned(arena, allocator, io, git, owner, stage, seal, private_config, input.interview_revision, failure) catch |err|
            return cleanupPreparation(io, stage, identity, failure, deferred_stage, owned_stage, &stage_transferred, err);
        if (pathExists(io, owner.checkoutPath) catch |err| return cleanupPreparation(io, stage, identity, failure, deferred_stage, owned_stage, &stage_transferred, err))
            return cleanupPreparation(io, stage, identity, failure, deferred_stage, owned_stage, &stage_transferred, error.IncompletePrivateCheckout);
        dir.renamePreserve(stage, dir, owner_dir, io) catch |err|
            return cleanupPreparation(io, stage, identity, failure, deferred_stage, owned_stage, &stage_transferred, err);
        if (owned_stage) |path| allocator.free(path);
        stage_transferred = true;
    }

    if (!try pathExists(io, seal_path)) return error.IncompletePrivateCheckout;
    try expectPrivateFile(arena, io, seal_path, seal);
    const pending = try pathExists(io, staged_checkout);
    const recovering = owner.state == .preparing and try pathExists(io, intent_path);
    var checkout = owner;
    if (pending) {
        if (!recovering or try pathExists(io, owner.checkoutPath)) return error.IncompletePrivateCheckout;
        checkout.checkoutPath = staged_checkout;
        const candidate = try directoryIdentity(io, staged_checkout);
        if (!candidate.sameMount(try directoryIdentity(io, checkout_parent))) return error.InvalidFilesystemContext;
    }
    if (recovering)
        try expectPrivateFile(arena, io, intent_path, try preparationIntent(arena, io, owner, seal, checkout.checkoutPath, owner.privateGitDir));
    try expectPrivateFile(arena, io, if (pending) try std.fs.path.join(arena, &.{ staged_checkout, ".git" }) else pointer_path, pointer);
    const private_config = try sourcePrivateConfig(arena, allocator, io, git, owner, failure);
    try expectPrivateFile(arena, io, config_path, private_config.bytes);
    try expectOwnedTopology(arena, io, .{ .private_git_dir = owner.privateGitDir, .checkout_path = owner.checkoutPath, .controls_path = context.controls_path }, checkout.checkoutPath, owner.storageMode);
    const loose_oid = try inspectOwnerRef(arena, io, owner.privateGitDir, branch_ref, owner.objectFormat);
    const base = try ownedGit(arena, allocator, io, git, checkout, &.{ "rev-parse", "--verify", base_commit }, failure);
    if (!std.mem.eql(u8, base, owner.baseOid)) return error.InvalidCheckoutOwner;
    const head = try ownedGit(arena, allocator, io, git, checkout, &.{ "show-ref", "--verify", "--hash", branch_ref }, failure);
    if (!validOid(head, owner.objectFormat) or
        (loose_oid != null and !std.mem.eql(u8, head, loose_oid.?)) or
        (recovering and !std.mem.eql(u8, head, owner.baseOid))) return error.InvalidCheckoutOwner;
    const head_kind = try ownedGit(arena, allocator, io, git, checkout, &.{ "cat-file", "-t", head }, failure);
    if (!std.mem.eql(u8, head_kind, "commit")) return error.InvalidCheckoutOwner;
    if (recovering) {
        const status = try ownedGit(arena, allocator, io, git, checkout, &.{ "--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored" }, failure);
        if (status.len != 0) return error.IncompletePrivateCheckout;
    }
    if (!pending) return .reused;
    try dir.renamePreserve(staged_checkout, dir, owner.checkoutPath, io);
    return .created;
}

fn materializeOwned(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, git: TrustedGit, owner: checkout_owners.Owner, stage: []const u8, seal: []const u8, private_config: PrivateConfig, interview_revision: ?[]const u8, failure: *?raw_process.Failure) !void {
    const dir = std.Io.Dir.cwd();
    const pointer = try std.fmt.allocPrint(arena, "gitdir: {s}\n", .{owner.privateGitDir});
    const base_commit = try std.fmt.allocPrint(arena, "{s}^{{commit}}", .{owner.baseOid});
    var staged = owner;
    staged.checkoutPath = try std.fs.path.join(arena, &.{ stage, "checkout" });
    staged.privateGitDir = try std.fs.path.join(arena, &.{ stage, "repository.git" });
    switch (try git.cloneLocalImpl(allocator, io, owner.sourceGitDir, staged.checkoutPath, staged.privateGitDir, git.template_dir, true)) {
        .completed => {},
        .failed => |failed| {
            failure.* = failed;
            return failed.cause;
        },
    }
    const stage_pointer = try std.fs.path.join(arena, &.{ staged.checkoutPath, ".git" });
    const initial_pointer = try std.fmt.allocPrint(arena, "gitdir: {s}\n", .{staged.privateGitDir});
    try expectPrivateFile(arena, io, stage_pointer, initial_pointer);
    try expectRepoTopology(arena, io, staged.privateGitDir);
    const initial_format = try ownedGit(arena, allocator, io, git, staged, &.{ "rev-parse", "--show-object-format" }, failure);
    if (!std.mem.eql(u8, initial_format, @tagName(owner.objectFormat))) return error.InvalidCheckoutOwner;
    if (interview_revision) |revision|
        try requireEmptyInterviewRepo(arena, allocator, io, git, staged.privateGitDir, revision, failure);
    const stage_config = try std.fs.path.join(arena, &.{ staged.privateGitDir, "config" });
    try requireSingleLinkFile(io, stage_config);
    if (private_config.has_remotes) _ = try ownedGit(arena, allocator, io, git, staged, &.{ "remote", "remove", "origin" }, failure);
    try dir.writeFile(io, .{ .sub_path = stage_config, .data = private_config.bytes });
    const base = try ownedGit(arena, allocator, io, git, staged, &.{ "rev-parse", "--verify", base_commit }, failure);
    if (!std.mem.eql(u8, base, owner.baseOid)) return error.InvalidCheckoutOwner;
    _ = try ownedGit(arena, allocator, io, git, staged, &.{ "read-tree", "--reset", "-u", owner.baseOid }, failure);
    const missing_oid = if (owner.objectFormat == .sha1) "0000000000000000000000000000000000000000" else "0000000000000000000000000000000000000000000000000000000000000000";
    _ = try ownedGit(arena, allocator, io, git, staged, &.{ "update-ref", "--no-deref", owner.publicRef, owner.baseOid, missing_oid }, failure);
    _ = try ownedGit(arena, allocator, io, git, staged, &.{ "symbolic-ref", "HEAD", owner.publicRef }, failure);

    const stage_controls = try std.fs.path.join(arena, &.{ stage, "controls" });
    try std.Io.Dir.createDirAbsolute(io, stage_controls, .fromMode(0o700));
    if (owner.storageMode == .@"linux-srt-v1") {
        try createLinuxCheckoutGuards(arena, allocator, io, git, staged, failure);
        try checkLinuxMetadata(arena, io, staged.privateGitDir, owner.checkoutPath, true);
        const manifest = try checkoutGuardIdentity(arena, io, staged.checkoutPath);
        const marker = try std.fs.path.join(arena, &.{ stage_controls, linux_seal });
        try writeReservation(io, marker, manifest);
        try expectLinuxLayout(arena, io, .{ .private_git_dir = staged.privateGitDir, .checkout_path = owner.checkoutPath, .controls_path = stage_controls }, staged.checkoutPath);
    }
    try dir.writeFile(io, .{ .sub_path = stage_pointer, .data = pointer });
    const stage_seal = try std.fs.path.join(arena, &.{ stage_controls, "prepared" });
    try dir.writeFile(io, .{ .sub_path = stage_seal, .data = seal, .flags = .{ .exclusive = true, .permissions = .fromMode(0o600) } });
    const stage_intent = try std.fs.path.join(arena, &.{ stage_controls, "preparation" });
    const intent = try preparationIntent(arena, io, owner, seal, staged.checkoutPath, staged.privateGitDir);
    const intent_file = try dir.createFile(io, stage_intent, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer intent_file.close(io);
    try intent_file.writeStreamingAll(io, intent);
    try intent_file.sync(io);
}

fn cleanupPreparation(io: std.Io, stage: []const u8, identity: DirectoryIdentity, failure: *?raw_process.Failure, deferred_stage: ?*?DeferredStageCleanup, owned_stage: ?[]u8, stage_transferred: *bool, cause: anyerror) anyerror {
    if (failure.*) |failed| if (failed.survivor != null or failed.cleanup_error != null) {
        if (deferred_stage) |stage_owner| {
            stage_owner.* = .{ .path = owned_stage.?, .identity = identity };
            stage_transferred.* = true;
        }
        return cause;
    };
    const cleanup_error = failed_cleanup: {
        const observed = directoryIdentity(io, stage) catch |err| break :failed_cleanup err;
        if (!observed.sameMount(identity) or observed.ino != identity.ino) break :failed_cleanup error.UntrustedFilesystemEntry;
        std.Io.Dir.cwd().deleteTree(io, stage) catch |err| break :failed_cleanup err;
        return cause;
    };
    if (deferred_stage) |stage_owner| {
        stage_owner.* = .{ .path = owned_stage.?, .identity = identity, .cleanup_error = cleanup_error };
        stage_transferred.* = true;
        return error.PreparationCleanupFailed;
    }
    if (failure.*) |*failed| failed.cleanup_error = cleanup_error;
    return error.PreparationCleanupFailed;
}

pub fn retryPreparationCleanup(io: std.Io, allocator: std.mem.Allocator, stage: *DeferredStageCleanup) !void {
    const observed = directoryIdentity(io, stage.path) catch |err| {
        stage.cleanup_error = err;
        return err;
    };
    if (!observed.sameMount(stage.identity) or observed.ino != stage.identity.ino) {
        stage.cleanup_error = error.UntrustedFilesystemEntry;
        return error.UntrustedFilesystemEntry;
    }
    std.Io.Dir.cwd().deleteTree(io, stage.path) catch |err| {
        stage.cleanup_error = err;
        return err;
    };
    allocator.free(stage.path);
    stage.* = undefined;
}

test "private checkout: deferred stage cleanup removes only the owned directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "stage", .fromMode(0o700));
    var stage_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const stage_len = try tmp.dir.realPath(io, &stage_buffer);
    const stage_path = try std.fs.path.join(allocator, &.{ stage_buffer[0..stage_len], "stage" });
    var stage = DeferredStageCleanup{ .path = try allocator.dupe(u8, stage_path), .identity = try directoryIdentity(io, stage_path) };
    defer allocator.free(stage_path);
    try retryPreparationCleanup(io, allocator, &stage);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "stage", .{}));

    try tmp.dir.createDir(io, "stage", .fromMode(0o700));
    const replacement_path = try std.fs.path.join(allocator, &.{ stage_buffer[0..stage_len], "stage" });
    var replacement_stage = DeferredStageCleanup{ .path = try allocator.dupe(u8, replacement_path), .identity = try directoryIdentity(io, replacement_path) };
    defer allocator.free(replacement_path);
    try tmp.dir.rename("stage", tmp.dir, "original-stage", io);
    try tmp.dir.createDir(io, "stage", .fromMode(0o700));
    try tmp.dir.writeFile(io, .{ .sub_path = "stage/marker", .data = "keep\n" });
    try std.testing.expectError(error.UntrustedFilesystemEntry, retryPreparationCleanup(io, allocator, &replacement_stage));
    const marker = try tmp.dir.readFileAlloc(io, "stage/marker", allocator, .limited(16));
    defer allocator.free(marker);
    try std.testing.expectEqualStrings("keep\n", marker);
    allocator.free(replacement_stage.path);
}

test "private checkout: preparation cleanup retains replaced stage without raw failure" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "stage", .fromMode(0o700));
    var stage_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const stage_len = try tmp.dir.realPath(io, &stage_buffer);
    const stage_path = try std.fs.path.join(allocator, &.{ stage_buffer[0..stage_len], "stage" });
    defer allocator.free(stage_path);
    const identity = try directoryIdentity(io, stage_path);
    try tmp.dir.rename("stage", tmp.dir, "original-stage", io);
    try tmp.dir.createDir(io, "stage", .fromMode(0o700));
    try tmp.dir.writeFile(io, .{ .sub_path = "stage/marker", .data = "keep\n" });
    var failure: ?raw_process.Failure = null;
    var deferred_stage: ?DeferredStageCleanup = null;
    const owned_stage = try allocator.dupe(u8, stage_path);
    var transferred = false;
    defer if (!transferred) allocator.free(owned_stage);
    try std.testing.expect(cleanupPreparation(io, stage_path, identity, &failure, &deferred_stage, owned_stage, &transferred, error.InjectedPreparationFailure) == error.PreparationCleanupFailed);
    try std.testing.expect(failure == null);
    try std.testing.expect(transferred);
    try std.testing.expect(deferred_stage != null);
    try std.testing.expectError(error.UntrustedFilesystemEntry, retryPreparationCleanup(io, allocator, &deferred_stage.?));
    try std.testing.expect(deferred_stage.?.cleanup_error.? == error.UntrustedFilesystemEntry);
    const marker = try tmp.dir.readFileAlloc(io, "stage/marker", allocator, .limited(16));
    defer allocator.free(marker);
    try std.testing.expectEqualStrings("keep\n", marker);
    allocator.free(deferred_stage.?.path);
}

const DirectoryIdentity = struct {
    dev: u64,
    ino: u64,
    mount: u64 = 0,

    fn sameMount(a: DirectoryIdentity, b: DirectoryIdentity) bool {
        return a.dev == b.dev and a.mount == b.mount;
    }
};

fn directoryIdentity(io: std.Io, path: []const u8) !DirectoryIdentity {
    try requireNoSymlinkComponents(io, path);
    const directory = try std.Io.Dir.openDirAbsolute(io, path, .{ .follow_symlinks = false });
    defer directory.close(io);
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stat: linux.Statx = undefined;
        if (linux.errno(linux.statx(directory.handle, "", linux.AT.EMPTY_PATH, .{ .INO = true, .MNT_ID = true }, &stat)) != .SUCCESS or !stat.mask.INO)
            return error.InvalidFilesystemContext;
        return .{ .dev = (@as(u64, stat.dev_major) << 32) | stat.dev_minor, .ino = stat.ino, .mount = if (stat.mask.MNT_ID) stat.mnt_id else 0 };
    }
    var stat: std.c.Stat = undefined;
    if (std.c.fstat(directory.handle, &stat) != 0) return error.InvalidFilesystemContext;
    return .{ .dev = @as(@Int(.unsigned, @bitSizeOf(std.c.dev_t)), @bitCast(stat.dev)), .ino = stat.ino };
}

fn preparationIntent(arena: std.mem.Allocator, io: std.Io, owner: checkout_owners.Owner, seal: []const u8, checkout_path: []const u8, git_path: []const u8) ![]const u8 {
    const source = try directoryIdentity(io, owner.sourceGitDir);
    const checkout = try directoryIdentity(io, checkout_path);
    const git = try directoryIdentity(io, git_path);
    return std.fmt.allocPrint(arena, "{s}\x00{s}\x00{s}\x00{s}\x00{d}\x00{d}\x00{d}\x00{d}\x00{d}\x00{d}\x00{d}", .{
        seal, owner.checkoutPath, owner.privateGitDir, owner.publicRef, owner.createdAt, owner.revision, source.dev, checkout.dev, checkout.ino, git.dev, git.ino,
    });
}

pub const PublicationOutcome = union(enum) {
    published,
    failed: raw_process.Failure,
};

pub const ImportOutcome = union(enum) {
    imported,
    already_imported,
    already_published,
    failed: raw_process.Failure,
};

// Recovers or pins the exact journaled commit, regardless of later changes to the private branch.
pub fn importPendingOwned(allocator: std.mem.Allocator, io: std.Io, input: FilesystemContextInput, owner: checkout_owners.Owner) !ImportOutcome {
    var failure: ?raw_process.Failure = null;
    return importPendingOwnedImpl(allocator, io, input, owner, &failure) catch |err| {
        if (failure) |failed| return .{ .failed = failed };
        return err;
    };
}

fn importPendingOwnedImpl(allocator: std.mem.Allocator, io: std.Io, input: FilesystemContextInput, owner: checkout_owners.Owner, failure: *?raw_process.Failure) !ImportOutcome {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const context = try resolveContext(arena, io, input, true);
    const branch = try std.fmt.allocPrint(arena, "harness/{s}", .{input.owner_id});
    const public_ref = try std.fmt.allocPrint(arena, "refs/heads/{s}", .{branch});
    const generation = owner.publicationGeneration orelse return error.InvalidCheckoutOwner;
    const expected = owner.pendingExpectedOid orelse return error.InvalidCheckoutOwner;
    const next = owner.pendingNewOid orelse return error.InvalidCheckoutOwner;
    if (owner.state != .publishing or generation < 1 or generation != owner.revision or generation > 9007199254740991 or
        !std.mem.eql(u8, owner.ownerId, input.owner_id) or !std.mem.eql(u8, owner.branch, branch) or
        !std.mem.eql(u8, owner.publicRef, public_ref) or !std.mem.eql(u8, owner.canonicalSourceRepo, context.source_worktree) or
        !std.mem.eql(u8, owner.sourceGitDir, context.source_git_dir.?) or !std.mem.eql(u8, owner.checkoutPath, context.checkout_path) or
        !std.mem.eql(u8, owner.privateGitDir, context.private_git_dir) or !validOid(owner.baseOid, owner.objectFormat) or
        !validOid(expected, owner.objectFormat) or std.mem.allEqual(u8, expected, '0') or !std.mem.eql(u8, expected, owner.publishedOid) or
        !validOid(next, owner.objectFormat) or std.mem.allEqual(u8, next, '0') or std.mem.eql(u8, next, expected)) return error.InvalidCheckoutOwner;

    const source_git = try std.fs.path.join(arena, &.{ context.source_worktree, ".git" });
    if (!std.mem.eql(u8, source_git, owner.sourceGitDir)) return error.UnsupportedSourceRepository;
    try requireNoSymlinkComponents(io, source_git);
    const git = TrustedGit{
        .executable = context.git_executable,
        .upload_pack = context.upload_pack,
        .exec_path = context.git_exec_path,
        .home = context.git_home,
        .xdg_config_home = context.xdg_config_home,
        .temp_dir = context.temp_dir,
        .template_dir = context.empty_template,
    };
    const private_config = try sourcePrivateConfig(arena, allocator, io, git, owner, failure);
    _ = try verifySourceTopology(arena, allocator, io, git, source_git, owner.objectFormat, failure);

    const pointer_path = try std.fs.path.join(arena, &.{ owner.checkoutPath, ".git" });
    const pointer = try std.fmt.allocPrint(arena, "gitdir: {s}\n", .{owner.privateGitDir});
    try expectPrivateFile(arena, io, pointer_path, pointer);
    try expectPrivateFile(arena, io, try std.fs.path.join(arena, &.{ context.controls_path, "prepared" }), try sourceSeal(arena, io, owner));
    try expectOwnedTopology(arena, io, .{ .private_git_dir = owner.privateGitDir, .checkout_path = owner.checkoutPath, .controls_path = context.controls_path }, owner.checkoutPath, owner.storageMode);
    try expectPrivateFile(arena, io, try std.fs.path.join(arena, &.{ owner.privateGitDir, "config" }), private_config.bytes);

    const pin_ref = try std.fmt.allocPrint(arena, "refs/harness/pending/{s}/{d}", .{ input.owner_id, generation });
    const expected_public = try std.fmt.allocPrint(arena, "{s}\x00{s}\x00", .{ public_ref, expected });
    const next_public = try std.fmt.allocPrint(arena, "{s}\x00{s}\x00", .{ public_ref, next });
    const next_pin = try std.fmt.allocPrint(arena, "{s}\x00{s}\x00", .{ pin_ref, next });
    const public_record = try readPublicationRef(arena, allocator, io, git, source_git, public_ref, failure);
    const pin_record = try readPublicationRef(arena, allocator, io, git, source_git, pin_ref, failure);
    const public_at_next = std.mem.eql(u8, public_record, next_public);
    if (!public_at_next and !std.mem.eql(u8, public_record, expected_public)) return error.SourceReferenceConflict;
    if (pin_record.len != 0 and !std.mem.eql(u8, pin_record, next_pin)) return error.SourceReferenceConflict;
    if (public_at_next or pin_record.len != 0) {
        const source_kind = try runGit(arena, allocator, io, git, &.{ "--no-replace-objects", "--git-dir", source_git, "cat-file", "-t", next }, failure);
        if (!std.mem.eql(u8, source_kind, "commit")) return error.InvalidCheckoutOwner;
        return if (pin_record.len == 0) .already_published else .already_imported;
    }

    const loose_tip = try inspectOwnerRef(arena, io, owner.privateGitDir, public_ref, owner.objectFormat);
    const head_ref = try ownedGit(arena, allocator, io, git, owner, &.{ "symbolic-ref", "HEAD" }, failure);
    if (!std.mem.eql(u8, head_ref, public_ref)) return error.InvalidCheckoutOwner;
    const private_tip = try ownedGit(arena, allocator, io, git, owner, &.{ "show-ref", "--verify", "--hash", public_ref }, failure);
    if (!validOid(private_tip, owner.objectFormat) or
        (loose_tip != null and !std.mem.eql(u8, loose_tip.?, private_tip))) return error.InvalidCheckoutOwner;
    const kind = try ownedGit(arena, allocator, io, git, owner, &.{ "cat-file", "-t", next }, failure);
    if (!std.mem.eql(u8, kind, "commit")) return error.InvalidCheckoutOwner;

    const upload = try git.uploadPackArg(arena, false);
    _ = try runGit(arena, allocator, io, git, &.{ "-c", "core.hooksPath=/dev/null", "-c", "uploadpack.packObjectsHook=", "--git-dir", source_git, "fetch", "--refmap=", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--no-auto-maintenance", upload, owner.privateGitDir, next }, failure);
    const imported_kind = try runGit(arena, allocator, io, git, &.{ "--no-replace-objects", "--git-dir", source_git, "cat-file", "-t", next }, failure);
    if (!std.mem.eql(u8, imported_kind, "commit")) return error.InvalidCheckoutOwner;
    const transaction = try std.fmt.allocPrint(arena, "start\noption no-deref\nverify {s} {s}\noption no-deref\ncreate {s} {s}\nprepare\ncommit\n", .{ public_ref, expected, pin_ref, next });
    try runPublicationTransaction(arena, allocator, io, git, source_git, context.controls_path, transaction, import_hook, failure);
    return .imported;
}

// The caller must keep the source repository and owner controls outside all worker write roots.
// A pending row, the source commit object and its generation-specific pin must already exist.
pub fn publishPinnedOwned(allocator: std.mem.Allocator, io: std.Io, input: FilesystemContextInput, owner: checkout_owners.Owner) !PublicationOutcome {
    var failure: ?raw_process.Failure = null;
    publishPinnedOwnedImpl(allocator, io, input, owner, &failure) catch |err| {
        if (failure) |failed| return .{ .failed = failed };
        return err;
    };
    return .published;
}

fn publishPinnedOwnedImpl(allocator: std.mem.Allocator, io: std.Io, input: FilesystemContextInput, owner: checkout_owners.Owner, failure: *?raw_process.Failure) !void {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const context = try resolveContext(arena, io, input, true);
    const branch = try std.fmt.allocPrint(arena, "harness/{s}", .{input.owner_id});
    const public_ref = try std.fmt.allocPrint(arena, "refs/heads/{s}", .{branch});
    const generation = owner.publicationGeneration orelse return error.InvalidCheckoutOwner;
    const expected = owner.pendingExpectedOid orelse return error.InvalidCheckoutOwner;
    const next = owner.pendingNewOid orelse return error.InvalidCheckoutOwner;
    if (owner.state != .publishing or generation < 1 or generation != owner.revision or generation > 9007199254740991 or
        !std.mem.eql(u8, owner.ownerId, input.owner_id) or !std.mem.eql(u8, owner.branch, branch) or
        !std.mem.eql(u8, owner.publicRef, public_ref) or !std.mem.eql(u8, owner.canonicalSourceRepo, context.source_worktree) or
        !std.mem.eql(u8, owner.sourceGitDir, context.source_git_dir.?) or !std.mem.eql(u8, owner.checkoutPath, context.checkout_path) or
        !std.mem.eql(u8, owner.privateGitDir, context.private_git_dir) or !validOid(owner.baseOid, owner.objectFormat) or
        !validOid(expected, owner.objectFormat) or std.mem.allEqual(u8, expected, '0') or !std.mem.eql(u8, expected, owner.publishedOid) or
        !validOid(next, owner.objectFormat) or std.mem.allEqual(u8, next, '0') or std.mem.eql(u8, next, expected)) return error.InvalidCheckoutOwner;

    const source_git = try std.fs.path.join(arena, &.{ context.source_worktree, ".git" });
    if (!std.mem.eql(u8, source_git, owner.sourceGitDir)) return error.UnsupportedSourceRepository;
    try requireNoSymlinkComponents(io, source_git);
    const pointer_path = try std.fs.path.join(arena, &.{ owner.checkoutPath, ".git" });
    const pointer = try std.fmt.allocPrint(arena, "gitdir: {s}\n", .{owner.privateGitDir});
    try expectPrivateFile(arena, io, pointer_path, pointer);
    const seal_path = try std.fs.path.join(arena, &.{ context.controls_path, "prepared" });
    try expectPrivateFile(arena, io, seal_path, try sourceSeal(arena, io, owner));
    try expectOwnedTopology(arena, io, .{ .private_git_dir = owner.privateGitDir, .checkout_path = owner.checkoutPath, .controls_path = context.controls_path }, owner.checkoutPath, owner.storageMode);
    const config_path = try std.fs.path.join(arena, &.{ owner.privateGitDir, "config" });

    const git = TrustedGit{
        .executable = context.git_executable,
        .upload_pack = context.upload_pack,
        .exec_path = context.git_exec_path,
        .home = context.git_home,
        .xdg_config_home = context.xdg_config_home,
        .temp_dir = context.temp_dir,
        .template_dir = context.empty_template,
    };
    const private_config = try sourcePrivateConfig(arena, allocator, io, git, owner, failure);
    try expectPrivateFile(arena, io, config_path, private_config.bytes);
    _ = try verifySourceTopology(arena, allocator, io, git, source_git, owner.objectFormat, failure);
    const commit_kind = try runGit(arena, allocator, io, git, &.{ "--no-replace-objects", "--git-dir", source_git, "cat-file", "-t", next }, failure);
    if (!std.mem.eql(u8, commit_kind, "commit")) return error.InvalidCheckoutOwner;

    const pin_ref = try std.fmt.allocPrint(arena, "refs/harness/pending/{s}/{d}", .{ input.owner_id, generation });
    const published_record = try readPublicationRef(arena, allocator, io, git, source_git, public_ref, failure);
    const expected_record = try std.fmt.allocPrint(arena, "{s}\x00{s}\x00", .{ public_ref, next });
    const pending_record = try readPublicationRef(arena, allocator, io, git, source_git, pin_ref, failure);
    if (std.mem.eql(u8, published_record, expected_record)) {
        if (pending_record.len == 0) return;
        const expected_pin = try std.fmt.allocPrint(arena, "{s}\x00{s}\x00", .{ pin_ref, next });
        if (!std.mem.eql(u8, pending_record, expected_pin)) return error.SourceReferenceConflict;
        const transaction = try std.fmt.allocPrint(arena, "start\noption no-deref\nverify {s} {s}\noption no-deref\ndelete {s} {s}\nprepare\ncommit\n", .{ public_ref, next, pin_ref, next });
        return runPublicationTransaction(arena, allocator, io, git, source_git, context.controls_path, transaction, retry_publication_hook, failure);
    }
    const transaction = try std.fmt.allocPrint(arena, "start\noption no-deref\nupdate {s} {s} {s}\noption no-deref\ndelete {s} {s}\nprepare\ncommit\n", .{ public_ref, next, expected, pin_ref, next });
    try runPublicationTransaction(arena, allocator, io, git, source_git, context.controls_path, transaction, publication_hook, failure);
}

fn runPublicationTransaction(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, git: TrustedGit, source_git: []const u8, controls: []const u8, transaction: []const u8, guard: []const u8, failure: *?raw_process.Failure) !void {
    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    const work = try std.fmt.allocPrint(arena, "{s}/publish-{x}", .{ controls, &nonce });
    try std.Io.Dir.createDirAbsolute(io, work, .fromMode(0o700));
    // A surviving Git process must keep its guard until cleanup proves it has exited.
    defer if (failure.* == null or (failure.*.?.survivor == null and failure.*.?.cleanup_error == null)) {
        std.Io.Dir.cwd().deleteTree(io, work) catch |err| std.log.warn("private Git publication scratch cleanup failed: {s}", .{@errorName(err)});
    };
    const hook_path = try std.fs.path.join(arena, &.{ work, "reference-transaction" });
    {
        const hook = try std.Io.Dir.createFileAbsolute(io, hook_path, .{ .exclusive = true, .permissions = .fromMode(0o700) });
        defer hook.close(io);
        try hook.writeStreamingAll(io, guard);
    }
    try requireExecutable(io, hook_path);
    const input_path = try std.fs.path.join(arena, &.{ work, "transaction" });
    {
        const file = try std.Io.Dir.createFileAbsolute(io, input_path, .{ .exclusive = true, .permissions = .fromMode(0o600) });
        defer file.close(io);
        try file.writeStreamingAll(io, transaction);
    }
    const stdin = try std.Io.Dir.openFileAbsolute(io, input_path, .{});
    defer stdin.close(io);
    const hooks = try std.fmt.allocPrint(arena, "core.hooksPath={s}", .{work});
    // Require Git's hook runner and the exact installed guard before touching source refs.
    _ = try runGit(arena, allocator, io, git, &.{ "-c", hooks, "--git-dir", source_git, "hook", "run", "reference-transaction", "--", "probe" }, failure);
    const args = [_][]const u8{ "-c", hooks, "--git-dir", source_git, "update-ref", "--stdin" };
    const transcript = try runGitWithInput(arena, allocator, io, git, &args, stdin, failure);
    if (!std.mem.eql(u8, transcript, "start: ok\nprepare: ok\ncommit: ok\n")) return error.UnconfirmedGitPublication;
}

// Check symbolic refs while Git holds its locks.
const reference_guard =
    \\#!/bin/sh
    \\[ "$1" = prepared ] || exit 0
    \\count=0
    \\has_oid=0
    \\while read -r old new ref; do
    \\    [ -n "$GIT_DIR" ] && [ ! -L "$GIT_DIR/$ref" ] || exit 1
    \\    if "$HARNESS_GIT_EXECUTABLE" symbolic-ref --quiet --no-recurse "$ref" >/dev/null; then
    \\        exit 1
    \\    else
    \\        [ "$?" -eq 1 ] || exit 1
    \\    fi
    \\    case "$old$new" in *[!0]*) has_oid=1 ;; esac
    \\    count=$((count + 1))
    \\done
++ "\n";

// Import verifies the public ref without updating it. Require Git to report it along with the pin.
const import_hook = reference_guard ++ "[ \"$count\" -eq 2 ]\n";
// Deleting a packed pin also invokes the hook for the packed-refs transaction alone.
const publication_hook = reference_guard ++ "[ \"$count\" -ge 1 ]\n";
const retry_publication_hook = reference_guard ++ "[ \"$count\" -eq 2 ] || { [ \"$count\" -eq 1 ] && [ \"$has_oid\" -eq 0 ]; }\n";

fn privateConfig(arena: std.mem.Allocator, format: checkout_owners.ObjectFormat, name: ?[]const u8, email: ?[]const u8) ![]const u8 {
    const config = "[core]\n\trepositoryformatversion = 1\n\tbare = false\n[extensions]\n";
    var file = std.Io.Writer.Allocating.init(arena);
    try file.writer.print("{s}\tobjectFormat = {s}\n", .{ config, @tagName(format) });
    if (name != null or email != null) try file.writer.writeAll("[user]\n");
    inline for (.{ "name", "email" }, .{ name, email }) |key, entry| {
        if (entry) |value| {
            try file.writer.writeAll("\t" ++ key ++ " = ");
            try writeGitQuoted(&file.writer, value);
            try file.writer.writeByte('\n');
        }
    }
    return file.toOwnedSlice();
}

fn writeGitQuoted(writer: *std.Io.Writer, value: []const u8) !void {
    try writer.writeByte('"');
    for (value) |ch| {
        if (ch == '\\' or ch == '"') try writer.writeByte('\\');
        try writer.writeByte(ch);
    }
    try writer.writeByte('"');
}

fn sourceSeal(arena: std.mem.Allocator, io: std.Io, owner: checkout_owners.Owner) ![]const u8 {
    const stat = try std.Io.Dir.cwd().statFile(io, owner.sourceGitDir, .{ .follow_symlinks = false });
    return std.fmt.allocPrint(arena, "{s}\x00{d}\x00{s}\x00{s}", .{ owner.sourceGitDir, stat.inode, @tagName(owner.objectFormat), owner.baseOid });
}

fn validOid(oid: []const u8, format: checkout_owners.ObjectFormat) bool {
    if (oid.len != @as(usize, if (format == .sha1) 40 else 64)) return false;
    for (oid) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return false;
    return true;
}

fn pathExists(io: std.Io, path: []const u8) !bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn readPublicationRef(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, git: TrustedGit, git_dir: []const u8, ref: []const u8, failure: *?raw_process.Failure) ![]const u8 {
    const path = try std.fs.path.join(arena, &.{ git_dir, ref });
    var parent = std.fs.path.dirname(path).?;
    // Packed refs can exist without their loose-ref directories.
    while (!try pathExists(io, parent)) parent = std.fs.path.dirname(parent).?;
    try requireNoSymlinkComponents(io, parent);
    const dir = std.Io.Dir.cwd();
    if ((try dir.statFile(io, parent, .{ .follow_symlinks = false })).kind != .directory) return error.UntrustedFilesystemEntry;
    const has_loose = try pathExists(io, path);
    if (has_loose) {
        const stat = try dir.statFile(io, path, .{ .follow_symlinks = false });
        if (stat.kind == .directory) return error.SourceReferenceConflict;
        if (stat.kind != .file or stat.nlink != 1) return error.UntrustedFilesystemEntry;
    }

    const record = try runGit(arena, allocator, io, git, &.{ "--git-dir", git_dir, "for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)", ref }, failure);
    if (record.len == 0) {
        if (has_loose or try pathExists(io, path)) return error.SourceReferenceConflict;
    } else if (record.len <= ref.len or !std.mem.startsWith(u8, record, ref) or
        record[ref.len] != 0 or std.mem.findScalar(u8, record, '\n') != null)
    {
        return error.SourceReferenceConflict;
    }
    return record;
}

fn expectPrivateFile(arena: std.mem.Allocator, io: std.Io, path: []const u8, expected: []const u8) !void {
    const dir = std.Io.Dir.cwd();
    try requireNoSymlinkComponents(io, path);
    const stat = try dir.statFile(io, path, .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.nlink != 1 or stat.size != expected.len) return error.IncompletePrivateCheckout;
    const actual = try dir.readFileAlloc(io, path, arena, .limited(expected.len + 1));
    if (!std.mem.eql(u8, actual, expected)) return error.IncompletePrivateCheckout;
}

fn expectRepoDirectories(arena: std.mem.Allocator, io: std.Io, metadata: []const u8) !void {
    for ([_][]const u8{ "objects", "objects/info", "objects/pack", "refs", "refs/heads" }) |leaf| {
        const path = try std.fs.path.join(arena, &.{ metadata, leaf });
        try requireNoSymlinkComponents(io, path);
        if ((try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })).kind != .directory) return error.UntrustedFilesystemEntry;
    }
}

fn expectRepoTopology(arena: std.mem.Allocator, io: std.Io, metadata: []const u8) !void {
    try expectRepoDirectories(arena, io, metadata);
    for ([_][]const u8{ "objects/info/alternates", "objects/info/http-alternates", "commondir", "config.worktree", "shallow" }) |leaf| {
        if (try pathExists(io, try std.fs.path.join(arena, &.{ metadata, leaf }))) return error.UntrustedFilesystemEntry;
    }
}

pub const linux_git_guard_directories = [_][]const u8{ "hooks", "worktrees", "modules", "refs/replace" };
pub const linux_git_guard_files = [_][]const u8{ "config.lock", "config.worktree", "config.worktree.lock", "objects/info/alternates", "objects/info/http-alternates", "info/grafts", "shallow.lock" };
pub const linux_checkout_guard_dirs = [_][]const u8{ ".gitconfig", ".gitmodules", ".bashrc", ".bash_profile", ".zshrc", ".zprofile", ".profile", ".ripgreprc", ".mcp.json", ".vscode", ".idea", ".claude", ".codex", ".claude/commands", ".claude/agents" };
const linux_seal = @tagName(checkout_owners.StorageMode.@"linux-srt-v1");

fn expectOwnedTopology(arena: std.mem.Allocator, io: std.Io, paths: Layout, observed_checkout: []const u8, mode: checkout_owners.StorageMode) !void {
    switch (mode) {
        .legacy => {
            const marker = try std.fs.path.join(arena, &.{ paths.controls_path, linux_seal });
            if (try pathExists(io, marker)) return error.InvalidCheckoutOwner;
            try expectRepoTopology(arena, io, paths.private_git_dir);
        },
        .@"linux-srt-v1" => {
            if (builtin.os.tag != .linux or std.c.geteuid() == 0) return error.UnsupportedSandboxLayout;
            try expectLinuxLayout(arena, io, paths, observed_checkout);
        },
    }
}

pub const LinuxSandboxReady = struct {
    owner: checkout_owners.Owner,
    layout: Layout,
    harness_home: []const u8,
};

pub const LinuxSandboxReadiness = union(enum) {
    ready: LinuxSandboxReady,
    failed: raw_process.Failure,
};

/// Use the live Owner returned by persistence. Hold the source lock and owner lease through
/// validation and sandbox startup, and retain responsibility for any returned Git cleanup.
pub fn requireLinuxSandboxReady(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, input: FilesystemContextInput, owner: checkout_owners.Owner) !LinuxSandboxReadiness {
    if (owner.state != .ready or owner.storageMode != .@"linux-srt-v1" or
        !std.mem.eql(u8, owner.ownerId, input.owner_id) or !validOid(owner.baseOid, owner.objectFormat)) return error.InvalidCheckoutOwner;
    if (builtin.os.tag != .linux or std.c.geteuid() == 0) return error.UnsupportedSandboxLayout;
    const context = try resolveContext(arena, io, input, true);
    const branch = try std.fmt.allocPrint(arena, "harness/{s}", .{owner.ownerId});
    const public_ref = try std.fmt.allocPrint(arena, "refs/heads/{s}", .{branch});
    if (!std.mem.eql(u8, context.home, input.canonical_home) or
        !std.mem.eql(u8, context.source_worktree, input.source_worktree) or
        !std.mem.eql(u8, context.source_git_dir.?, input.source_git_dir.?) or
        !std.mem.eql(u8, owner.canonicalSourceRepo, context.source_worktree) or
        !std.mem.eql(u8, owner.sourceGitDir, context.source_git_dir.?) or
        !std.mem.eql(u8, owner.checkoutPath, context.checkout_path) or
        !std.mem.eql(u8, owner.privateGitDir, context.private_git_dir) or
        !std.mem.eql(u8, owner.branch, branch) or !std.mem.eql(u8, owner.publicRef, public_ref)) return error.InvalidCheckoutOwner;
    const source_git = try std.fs.path.join(arena, &.{ context.source_worktree, ".git" });
    if (!std.mem.eql(u8, source_git, owner.sourceGitDir)) return error.UnsupportedSourceRepository;
    const paths: Layout = .{ .checkout_path = context.checkout_path, .private_git_dir = context.private_git_dir, .controls_path = context.controls_path };
    const seal = try std.fs.path.join(arena, &.{ paths.controls_path, "prepared" });
    try expectPrivateFile(arena, io, seal, try sourceSeal(arena, io, owner));
    const pointer_path = try std.fs.path.join(arena, &.{ paths.checkout_path, ".git" });
    const pointer = try std.fmt.allocPrint(arena, "gitdir: {s}\n", .{paths.private_git_dir});
    try expectPrivateFile(arena, io, pointer_path, pointer);
    try expectLinuxLayout(arena, io, paths, paths.checkout_path);

    const git: TrustedGit = .{
        .executable = context.git_executable,
        .upload_pack = context.upload_pack,
        .exec_path = context.git_exec_path,
        .home = context.git_home,
        .xdg_config_home = context.xdg_config_home,
        .temp_dir = context.temp_dir,
        .template_dir = context.empty_template,
    };
    var failure: ?raw_process.Failure = null;
    const expected_config = sourcePrivateConfig(arena, allocator, io, git, owner, &failure) catch |err| {
        if (failure) |failed| return .{ .failed = failed };
        return err;
    };
    const config_path = try std.fs.path.join(arena, &.{ paths.private_git_dir, "config" });
    try expectPrivateFile(arena, io, config_path, expected_config.bytes);
    return .{ .ready = .{ .owner = owner, .layout = paths, .harness_home = context.home } };
}

fn expectLinuxLayout(arena: std.mem.Allocator, io: std.Io, paths: Layout, observed_checkout: []const u8) !void {
    const marker = try std.fs.path.join(arena, &.{ paths.controls_path, linux_seal });
    if (!try pathExists(io, marker)) return error.IncompletePrivateCheckout;
    try expectRepoDirectories(arena, io, paths.private_git_dir);
    try checkLinuxMetadata(arena, io, paths.private_git_dir, paths.checkout_path, false);
    const manifest = try checkoutGuardIdentity(arena, io, observed_checkout);
    try expectReservation(arena, io, marker, manifest);
}

fn checkLinuxMetadata(arena: std.mem.Allocator, io: std.Io, metadata: []const u8, final_checkout: []const u8, create: bool) !void {
    for (linux_git_guard_directories) |entry| {
        const path = try std.fs.path.join(arena, &.{ metadata, entry });
        if (create) try std.Io.Dir.createDirAbsolute(io, path, .fromMode(0o700));
        const stat = try reservationStat(io, path);
        if (stat.kind != .directory or stat.permissions.toMode() & 0o7777 != 0o700) return error.UntrustedFilesystemEntry;
        try requireEmptyDirectory(io, path);
    }
    const info = try std.fs.path.join(arena, &.{ metadata, "info" });
    if (create) try std.Io.Dir.cwd().createDirPath(io, info);
    for (linux_git_guard_files) |entry| {
        const path = try std.fs.path.join(arena, &.{ metadata, entry });
        if (create) try writeReservation(io, path, "");
        try expectReservation(arena, io, path, "");
    }

    const shallow = try std.fs.path.join(arena, &.{ metadata, "shallow" });
    if (create) {
        const file = try std.Io.Dir.createFileAbsolute(io, shallow, .{ .exclusive = true, .permissions = .fromMode(0) });
        file.close(io);
    }
    const stat = try reservationStat(io, shallow);
    if (stat.kind != .file or stat.nlink != 1 or stat.size != 0 or stat.permissions.toMode() & 0o7777 != 0) return error.UntrustedFilesystemEntry;

    for ([_][]const u8{ "commondir", "gitdir" }, [_][]const u8{ ".\n", try std.fmt.allocPrint(arena, "{s}/.git\n", .{final_checkout}) }) |entry, contents| {
        const path = try std.fs.path.join(arena, &.{ metadata, entry });
        if (create) try writeReservation(io, path, contents);
        try expectReservation(arena, io, path, contents);
    }
}

fn reservationStat(io: std.Io, path: []const u8) !std.Io.File.Stat {
    try requireNoSymlinkComponents(io, path);
    return reservationStatAt(io, .cwd(), path);
}

fn reservationStatAt(io: std.Io, dir: std.Io.Dir, path: []const u8) !std.Io.File.Stat {
    if (builtin.os.tag != .linux) return error.UnsupportedSandboxLayout;
    const linux = std.os.linux;
    const stat = try dir.statFile(io, path, .{ .follow_symlinks = false });
    const path_z = try std.posix.toPosixPath(path);
    var ownership: linux.Statx = undefined;
    if (linux.errno(linux.statx(dir.handle, &path_z, linux.AT.SYMLINK_NOFOLLOW, .{ .UID = true, .INO = true }, &ownership)) != .SUCCESS or
        !ownership.mask.UID or !ownership.mask.INO or ownership.uid != std.c.geteuid()) return error.UntrustedFilesystemEntry;
    if (stat.inode != ownership.ino) return error.UntrustedFilesystemEntry;
    return stat;
}

fn writeReservation(io: std.Io, path: []const u8, contents: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = contents, .flags = .{ .exclusive = true, .permissions = .fromMode(0o600) } });
}

fn expectReservation(arena: std.mem.Allocator, io: std.Io, path: []const u8, contents: []const u8) !void {
    const stat = try reservationStat(io, path);
    if (stat.permissions.toMode() & 0o7777 != 0o600) return error.UntrustedFilesystemEntry;
    try expectPrivateFile(arena, io, path, contents);
}

fn createLinuxCheckoutGuards(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, git: TrustedGit, staged: checkout_owners.Owner, failure: *?raw_process.Failure) !void {
    if (builtin.os.tag != .linux) return error.UnsupportedSandboxLayout;
    if (!std.fs.path.isAbsolute(staged.checkoutPath)) return error.InvalidPath;
    var checkout = try std.Io.Dir.openDirAbsolute(io, "/", .{ .follow_symlinks = false });
    defer checkout.close(io);
    var components = std.mem.tokenizeScalar(u8, staged.checkoutPath, '/');
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return error.InvalidPath;
        const child = try checkout.openDir(io, component, .{ .follow_symlinks = false });
        checkout.close(io);
        checkout = child;
    }

    for ([_]bool{ false, true }) |create| {
        for (linux_checkout_guard_dirs) |entry| {
            const parent_name = std.fs.path.dirname(entry);
            const parent = if (parent_name) |name| checkout.openDir(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => if (create) return err else continue,
                error.NotDir, error.SymLinkLoop => return error.UntrustedFilesystemEntry,
                else => return err,
            } else checkout;
            defer if (parent_name != null) parent.close(io);
            if (parent_name != null) _ = try reservationStatAt(io, parent, ".");
            const name = std.fs.path.basename(entry);
            const stat = reservationStatAt(io, parent, name) catch |err| switch (err) {
                error.FileNotFound => {
                    if (create) {
                        const tracked = try ownedGit(arena, allocator, io, git, staged, &.{ "ls-files", "-z", "--", entry }, failure);
                        if (tracked.len != 0) return error.TrackedSandboxGuardMissing;
                        try parent.createDir(io, name, .fromMode(0o700));
                    }
                    continue;
                },
                else => return err,
            };
            if (stat.kind != .directory and (stat.kind != .file or stat.nlink != 1)) return error.UntrustedFilesystemEntry;
        }
    }
}

fn checkoutGuardIdentity(arena: std.mem.Allocator, io: std.Io, checkout: []const u8) ![]const u8 {
    var manifest: std.Io.Writer.Allocating = .init(arena);
    for (linux_checkout_guard_dirs) |entry| {
        const path = try std.fs.path.join(arena, &.{ checkout, entry });
        const stat = try reservationStat(io, path);
        if (stat.kind != .directory and (stat.kind != .file or stat.nlink != 1)) return error.UntrustedFilesystemEntry;
        try manifest.writer.print("{s}\t{d}\t{o}\t{s}", .{ entry, stat.inode, stat.permissions.toMode(), @tagName(stat.kind) });
        if (stat.kind == .file) {
            const file = try std.Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false });
            defer file.close(io);
            var buffer: [4096]u8 = undefined;
            var digest = std.crypto.hash.sha2.Sha256.init(.{});
            while (true) {
                const count = file.readStreaming(io, &.{&buffer}) catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => return err,
                };
                digest.update(buffer[0..count]);
            }
            const bytes = digest.finalResult();
            try manifest.writer.print("\t{x}", .{&bytes});
        }
        try manifest.writer.writeByte('\n');
    }
    return manifest.written();
}

fn requireSingleLinkFile(io: std.Io, path: []const u8) !void {
    try requireNoSymlinkComponents(io, path);
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.nlink != 1) return error.UntrustedFilesystemEntry;
}

fn inspectOwnerRef(arena: std.mem.Allocator, io: std.Io, metadata: []const u8, branch_ref: []const u8, format: checkout_owners.ObjectFormat) !?[]const u8 {
    const dir = std.Io.Dir.cwd();
    const head_path = try std.fs.path.join(arena, &.{ metadata, "HEAD" });
    try requireSingleLinkFile(io, head_path);
    const head = try dir.readFileAlloc(io, head_path, arena, .limited(128));
    const expected_head = try std.fmt.allocPrint(arena, "ref: {s}\n", .{branch_ref});
    if (!std.mem.eql(u8, head, expected_head)) return error.InvalidCheckoutOwner;

    const packed_path = try std.fs.path.join(arena, &.{ metadata, "packed-refs" });
    const has_packed = try pathExists(io, packed_path);
    if (has_packed) try requireSingleLinkFile(io, packed_path);

    const loose = try std.fs.path.join(arena, &.{ metadata, branch_ref });
    const loose_parent = std.fs.path.dirname(loose).?;
    if (try pathExists(io, loose_parent)) {
        try requireNoSymlinkComponents(io, loose_parent);
        if ((try dir.statFile(io, loose_parent, .{ .follow_symlinks = false })).kind != .directory) return error.UntrustedFilesystemEntry;
        if (try pathExists(io, loose)) {
            try requireSingleLinkFile(io, loose);
            const ref = try dir.readFileAlloc(io, loose, arena, .limited(128));
            const oid = std.mem.trimEnd(u8, ref, "\n");
            if (!validOid(oid, format)) return error.InvalidCheckoutOwner;
            return oid;
        }
    }
    if (!has_packed) return error.IncompletePrivateCheckout;
    return null;
}

fn standaloneSourceGit(arena: std.mem.Allocator, io: std.Io, context: CanonicalContext) ![]const u8 {
    const source_git = try std.fs.path.join(arena, &.{ context.source_worktree, ".git" });
    if (!std.mem.eql(u8, source_git, context.source_git_dir.?)) return error.UnsupportedSourceRepository;
    try requireNoSymlinkComponents(io, source_git);
    return source_git;
}

fn verifySourceTopology(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, git: TrustedGit, metadata: []const u8, expected_format: ?checkout_owners.ObjectFormat, failure: *?raw_process.Failure) !checkout_owners.ObjectFormat {
    const nested_git = try std.fs.path.join(arena, &.{ metadata, ".git" });
    if (try pathExists(io, nested_git)) return error.UnsupportedSourceRepository;
    try expectRepoTopology(arena, io, metadata);
    const packed_refs = try std.fs.path.join(arena, &.{ metadata, "packed-refs" });
    if (try pathExists(io, packed_refs)) try requireSingleLinkFile(io, packed_refs);
    const head_path = try std.fs.path.join(arena, &.{ metadata, "HEAD" });
    try requireSingleLinkFile(io, head_path);
    const head_bytes = try std.Io.Dir.cwd().readFileAlloc(io, head_path, arena, .limited(1024));
    const head = std.mem.trimEnd(u8, head_bytes, "\n");
    const symbolic_head = std.mem.startsWith(u8, head, "ref: refs/");
    if (symbolic_head) {
        const ref = head["ref: ".len..];
        if (std.mem.findScalar(u8, ref, 0) != null) return error.UnsupportedSourceRepository;
        _ = try runGit(arena, allocator, io, git, &.{ "check-ref-format", ref }, failure);
    } else if (!validOid(head, expected_format orelse if (head.len == 40) .sha1 else .sha256)) {
        return error.UnsupportedSourceRepository;
    }
    // Clone's local path lookup may fall back to another repository if Git cannot open this one.
    const exact_git = try runGit(arena, allocator, io, git, &.{ "--git-dir", metadata, "rev-parse", "--absolute-git-dir" }, failure);
    if (!std.mem.eql(u8, exact_git, metadata)) return error.UnsupportedSourceRepository;
    const source_format = try runGit(arena, allocator, io, git, &.{ "--git-dir", metadata, "rev-parse", "--show-object-format" }, failure);
    const format = std.meta.stringToEnum(checkout_owners.ObjectFormat, source_format) orelse return error.UnsupportedSourceRepository;
    if (expected_format) |expected| {
        if (format != expected) return error.InvalidCheckoutOwner;
    } else if (!symbolic_head and !validOid(head, format)) {
        return error.UnsupportedSourceRepository;
    }
    return format;
}

const PrivateConfig = struct {
    bytes: []const u8,
    has_remotes: bool,
};

fn sourcePrivateConfig(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, git: TrustedGit, owner: checkout_owners.Owner, failure: *?raw_process.Failure) !PrivateConfig {
    return (try readSourceConfig(arena, allocator, io, git, owner.canonicalSourceRepo, owner.sourceGitDir, owner.objectFormat, failure)).?;
}

fn readSourceConfig(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, git: TrustedGit, source: []const u8, source_git: []const u8, private_format: ?checkout_owners.ObjectFormat, failure: *?raw_process.Failure) !?PrivateConfig {
    const config_path = try std.fs.path.join(arena, &.{ source_git, "config" });
    try requireNoSymlinkComponents(io, config_path);
    const stat = try std.Io.Dir.cwd().statFile(io, config_path, .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.nlink != 1) return error.UnsupportedSourceRepository;
    const settings = try runGit(arena, allocator, io, git, &.{ "config", "--file", config_path, "--no-includes", "--null", "--list" }, failure);
    var name: ?[]const u8 = null;
    var email: ?[]const u8 = null;
    var destinations: std.StringHashMapUnmanaged(void) = .empty;
    var required_remotes: std.ArrayList([]const u8) = .empty;
    var routing = std.Io.Writer.Allocating.init(arena);
    var entries = std.mem.tokenizeScalar(u8, settings, 0);
    while (entries.next()) |entry| {
        const key_end = std.mem.findScalar(u8, entry, '\n') orelse entry.len;
        const key = entry[0..key_end];
        const identity = if (std.mem.eql(u8, key, "user.name")) &name else if (std.mem.eql(u8, key, "user.email")) &email else null;
        if (identity) |slot| {
            if (key_end == entry.len) return error.UnsupportedSourceRepository;
            const value = entry[key_end + 1 ..];
            if (std.mem.trim(u8, value, " ").len == 0) return error.UnsupportedSourceRepository;
            for (value) |ch| if (std.ascii.isControl(ch) or ch == '<' or ch == '>') return error.UnsupportedSourceRepository;
            slot.* = value;
            continue;
        }
        if (std.mem.startsWith(u8, key, "remote.") or std.mem.startsWith(u8, key, "branch.")) {
            if (key_end == entry.len) return error.UnsupportedSourceRepository;
            const start = std.mem.findScalar(u8, key, '.').?;
            const end = std.mem.findScalarLast(u8, key, '.').?;
            if (end <= start + 1) return error.UnsupportedSourceRepository;
            const section = key[0..start];
            const subsection = key[start + 1 .. end];
            const setting = key[end + 1 ..];
            var value = entry[key_end + 1 ..];
            if (value.len == 0) return error.UnsupportedSourceRepository;
            for (subsection) |ch| if (std.ascii.isControl(ch)) return error.UnsupportedSourceRepository;
            for (value) |ch| if (std.ascii.isControl(ch)) return error.UnsupportedSourceRepository;
            if (std.mem.eql(u8, section, "remote")) {
                if (std.mem.eql(u8, setting, "url")) {
                    value = try sourceRemoteUrl(arena, source, value);
                    try destinations.put(arena, subsection, {});
                } else {
                    if (std.mem.eql(u8, setting, "pushurl")) {
                        value = try sourceRemoteUrl(arena, source, value);
                    } else if (!std.mem.eql(u8, setting, "fetch") and !std.mem.eql(u8, setting, "push")) {
                        return error.UnsupportedSourceRepository;
                    }
                    try required_remotes.append(arena, subsection);
                }
            } else if (std.mem.eql(u8, setting, "remote")) {
                if (!std.mem.eql(u8, value, ".")) try required_remotes.append(arena, value);
            } else if (!std.mem.eql(u8, setting, "merge")) {
                return error.UnsupportedSourceRepository;
            }
            try routing.writer.print("[{s} ", .{section});
            try writeGitQuoted(&routing.writer, subsection);
            try routing.writer.print("]\n\t{s} = ", .{setting});
            try writeGitQuoted(&routing.writer, value);
            try routing.writer.writeByte('\n');
            continue;
        }
        const allowed = [_][]const u8{ "core.repositoryformatversion", "core.filemode", "core.bare", "core.logallrefupdates", "core.ignorecase", "core.precomposeunicode", "core.symlinks", "extensions.objectformat" };
        for (allowed) |setting| {
            if (std.mem.eql(u8, setting, key)) break;
        } else return error.UnsupportedSourceRepository;
    }
    for (required_remotes.items) |remote| if (!destinations.contains(remote)) return error.UnsupportedSourceRepository;
    const stable = try privateConfig(arena, private_format orelse return null, name, email);
    return .{
        .bytes = try std.mem.concat(arena, u8, &.{ stable, routing.written() }),
        .has_remotes = destinations.count() != 0,
    };
}

fn sourceRemoteUrl(arena: std.mem.Allocator, source: []const u8, value: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(value)) return value;
    const first_slash = std.mem.findScalar(u8, value, '/') orelse value.len;
    if (std.mem.findScalar(u8, value[0..first_slash], ':')) |colon| {
        if (std.mem.findAny(u8, value, "?#") != null) return error.UnsupportedSourceRepository;
        for (value) |ch| if (std.ascii.isWhitespace(ch)) return error.UnsupportedSourceRepository;
        if (std.mem.startsWith(u8, value[colon + 1 ..], "//")) {
            if (std.mem.startsWith(u8, value, "file:///")) return value;
            const scheme = value[0..colon];
            const ssh = std.mem.eql(u8, scheme, "ssh");
            if (!ssh and !std.mem.eql(u8, scheme, "https")) return error.UnsupportedSourceRepository;
            const location = value[colon + 3 ..];
            var authority = location[0 .. std.mem.findScalar(u8, location, '/') orelse location.len];
            if (std.mem.cutScalar(u8, authority, '@')) |user_host| {
                if (!ssh or !validRemoteUser(user_host[0])) return error.UnsupportedSourceRepository;
                authority = user_host[1];
            }
            const end = if (std.mem.startsWith(u8, authority, "["))
                (std.mem.findScalar(u8, authority, ']') orelse return error.UnsupportedSourceRepository) + 1
            else
                std.mem.findScalar(u8, authority, ':') orelse authority.len;
            if (end > std.Io.net.HostName.max_len or !validRemoteHost(authority[0..end])) return error.UnsupportedSourceRepository;
            if (end == authority.len) return value;
            if (authority[end] != ':') return error.UnsupportedSourceRepository;
            const port = authority[end + 1 ..];
            for (port) |ch| if (!std.ascii.isDigit(ch)) return error.UnsupportedSourceRepository;
            _ = std.fmt.parseInt(u16, port, 10) catch return error.UnsupportedSourceRepository;
            return value;
        }
        const at = std.mem.findScalar(u8, value[0..colon], '@');
        const host_start = if (at) |index| index + 1 else 0;
        const end = if (std.mem.startsWith(u8, value[host_start..], "[")) (std.mem.findScalarPos(u8, value, host_start, ']') orelse return error.UnsupportedSourceRepository) + 1 else colon;
        if (end <= host_start or end + 1 >= value.len or value[end] != ':' or value[end + 1] == ':') return error.UnsupportedSourceRepository;
        if (at) |index| if (!validRemoteUser(value[0..index])) return error.UnsupportedSourceRepository;
        if (!validRemoteHost(value[host_start..end])) return error.UnsupportedSourceRepository;
        return value;
    }
    if (value[0] == '~') return error.UnsupportedSourceRepository;
    for (source) |ch| if (std.ascii.isControl(ch)) return error.UnsupportedSourceRepository;
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ source, value });
}

fn validRemoteHost(host: []const u8) bool {
    if (host.len == 0) return false;
    if (host[0] == '[' and host[host.len - 1] == ']') {
        _ = std.Io.net.Ip6Address.parse(host[1 .. host.len - 1], 0) catch return false;
        return true;
    }
    return validRemoteUser(host);
}

fn validRemoteUser(user: []const u8) bool {
    if (user.len == 0 or user[0] == '-') return false;
    for (user) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_' and ch != '-') return false;
    return true;
}

fn ownedGit(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, git: TrustedGit, owner: checkout_owners.Owner, args: []const []const u8, failure: *?raw_process.Failure) ![]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "--no-replace-objects", "-c", "core.hooksPath=/dev/null", "--git-dir", owner.privateGitDir, "--work-tree", owner.checkoutPath });
    try argv.appendSlice(arena, args);
    return runGit(arena, allocator, io, git, argv.items, failure);
}

fn runGit(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, git: TrustedGit, args: []const []const u8, failure: *?raw_process.Failure) ![]const u8 {
    return runGitWithInput(arena, allocator, io, git, args, null, failure);
}

fn runGitWithInput(arena: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, git: TrustedGit, args: []const []const u8, stdin: ?std.Io.File, failure: *?raw_process.Failure) ![]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, git.executable);
    try argv.appendSlice(arena, args);
    var env = try git.environment(arena);
    defer env.deinit();
    try env.put("HARNESS_GIT_EXECUTABLE", git.executable);
    switch (raw_process.run(allocator, io, .{
        .argv = argv.items,
        .stdin = stdin,
        .cwd = git.home,
        .env = &env,
        .stdout_limit = output_limit,
        .stderr_limit = output_limit,
        .timeout = .{ .raw = .fromMilliseconds(30_000), .clock = .awake },
    })) {
        .completed => |run| {
            defer allocator.free(run.stdout);
            defer allocator.free(run.stderr);
            if (run.term != .exited or run.term.exited != 0) return error.GitCommandFailed;
            return arena.dupe(u8, if (stdin != null) run.stdout else std.mem.trimEnd(u8, run.stdout, "\r\n"));
        },
        .failed => |failed| {
            failure.* = failed;
            return failed.cause;
        },
    }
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

fn validateDerivedParents(allocator: std.mem.Allocator, io: std.Io, home: []const u8, paths: Layout, existing_owner: bool) !void {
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
        const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (!existing_owner or stat.kind != .directory) return error.UntrustedFilesystemEntry;
        try requireNoSymlinkComponents(io, path);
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

    const git_exec_output = try testGitOutput(allocator, io, git_exec, &.{"--exec-path"});
    defer allocator.free(git_exec_output);
    const git_exec_path = try std.Io.Dir.realPathFileAbsoluteAlloc(io, std.mem.trimEnd(u8, git_exec_output, "\r\n"), allocator);
    defer allocator.free(git_exec_path);
    var git = TrustedGit{
        .executable = client,
        .upload_pack = upload,
        .exec_path = git_exec_path,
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

test "private checkout: proposes source HEAD and an optional default branch in both Git object formats" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    try tmp.dir.createDirPath(io, "harness");
    try tmp.dir.createDirPath(io, "tooling/template");
    const home = try std.fs.path.join(arena, &.{ root, "harness" });
    const tooling = try std.fs.path.join(arena, &.{ root, "tooling" });
    const template = try std.fs.path.join(arena, &.{ tooling, "template" });
    const executable = "/usr/bin/git";
    const exec_stdout = try testGitOutput(arena, io, executable, &.{"--exec-path"});
    const exec_path = try std.Io.Dir.realPathFileAbsoluteAlloc(io, std.mem.trimEnd(u8, exec_stdout, "\r\n"), arena);
    const owner_id = "018e1234-5678-7abc-8def-0123456789ab";
    for ([_]checkout_owners.ObjectFormat{ .sha1, .sha256 }) |format| {
        const source = try std.fs.path.join(arena, &.{ root, @tagName(format) });
        const source_git = try std.fs.path.join(arena, &.{ source, ".git" });
        try testGit(arena, io, executable, &.{ "init", "--quiet", "--initial-branch=maintenance/local", "--template", template, try std.fmt.allocPrint(arena, "--object-format={s}", .{@tagName(format)}), "--", source });
        var input = FilesystemContextInput{
            .canonical_home = home,
            .source_worktree = source,
            .source_git_dir = source_git,
            .protected_roots = &.{tooling},
            .owner_id = owner_id,
            .trusted_git = .{ .executable = executable, .upload_pack = executable, .exec_path = exec_path, .home = tooling, .xdg_config_home = tooling, .temp_dir = tooling, .template_dir = template },
        };
        try std.testing.expectError(error.GitCommandFailed, proposeLinuxOwnerWithSourceLockHeld(arena, allocator, io, input));
        try testGit(arena, io, executable, &.{ "-C", source, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "source base" });
        const head = std.mem.trimEnd(u8, try testGitOutput(arena, io, executable, &.{ "-C", source, "rev-parse", "HEAD" }), "\r\n");
        if (format == .sha256) try testGit(arena, io, executable, &.{ "-C", source, "checkout", "--detach", head });
        const outcome = try proposeLinuxOwnerWithSourceLockHeld(arena, allocator, io, input);
        const proposal = switch (outcome) {
            .proposed => |proposal| proposal,
            .failed => |failure| return failure.cause,
        };
        if (format == .sha1) {
            try std.testing.expectEqualStrings("maintenance/local", proposal.default_branch.?);
        } else {
            try std.testing.expectEqual(null, proposal.default_branch);
        }
        const owner = proposal.owner;
        try std.testing.expectEqualStrings(owner_id, owner.ownerId);
        try std.testing.expectEqualStrings(source, owner.canonicalSourceRepo);
        try std.testing.expectEqualStrings(source_git, owner.sourceGitDir);
        const paths = try layout(arena, home, owner_id);
        try std.testing.expectEqualStrings(paths.checkout_path, owner.checkoutPath);
        try std.testing.expectEqualStrings(paths.private_git_dir, owner.privateGitDir);
        try std.testing.expectEqual(format, owner.objectFormat);
        try std.testing.expectEqual(.@"linux-srt-v1", owner.storageMode);
        try std.testing.expectEqualStrings(head, owner.baseOid);
        try expectMissing(tmp.dir, io, "harness/worktrees");
        try expectMissing(tmp.dir, io, "harness/private-git");

        const origin_head = "refs/remotes/origin/HEAD";
        const upstream = "refs/remotes/origin/release/stable";
        try testGit(arena, io, executable, &.{ "-C", source, "update-ref", upstream, head });
        try testGit(arena, io, executable, &.{ "-C", source, "symbolic-ref", origin_head, upstream });
        try testGit(arena, io, executable, &.{ "-C", source, "pack-refs", "--all" });
        const remote = (try proposeLinuxOwnerWithSourceLockHeld(arena, allocator, io, input)).proposed;
        try std.testing.expectEqualStrings("release/stable", remote.default_branch.?);
        try std.testing.expectEqualStrings(head, remote.owner.baseOid);

        try testGit(arena, io, executable, &.{ "-C", source, "symbolic-ref", origin_head, "refs/heads/maintenance/local" });
        try std.testing.expectEqual(null, (try proposeLinuxOwnerWithSourceLockHeld(arena, allocator, io, input)).proposed.default_branch);
        try testGit(arena, io, executable, &.{ "-C", source, "symbolic-ref", origin_head, "refs/remotes/origin/missing" });
        try std.testing.expectEqual(null, (try proposeLinuxOwnerWithSourceLockHeld(arena, allocator, io, input)).proposed.default_branch);

        input.interview_revision = head;
        try std.testing.expectEqualStrings(head, (try inspectInterviewSource(arena, allocator, io, input)).proposed.owner.baseOid);
        const blob_path = try std.fs.path.join(arena, &.{ source, "fixture.txt" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = blob_path, .data = "unrelated object\n" });
        try testGit(arena, io, executable, &.{ "-C", source, "hash-object", "-w", "--", blob_path });
        try std.testing.expectError(error.InvalidInterviewSource, inspectInterviewSource(arena, allocator, io, input));
        input.protected_roots = &.{home};
        try std.testing.expectError(error.OverlappingPaths, proposeLinuxOwnerWithSourceLockHeld(arena, allocator, io, input));
    }
}

test "private checkout: recovers pinned owner preparation, publishes guarded CAS and reuses dirty work" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const home = try std.fs.path.join(arena, &.{ root, "harness" });
    const tooling = try std.fs.path.join(arena, &.{ root, "tooling" });
    const template = try std.fs.path.join(arena, &.{ tooling, "template" });
    const source = try std.fs.path.join(arena, &.{ root, "source" });
    const source_git = try std.fs.path.join(arena, &.{ source, ".git" });
    try tmp.dir.createDirPath(io, "harness");
    try tmp.dir.createDirPath(io, "tooling/template");
    try tmp.dir.createDirPath(io, "source");
    const executable = "/usr/bin/git";
    const exec_stdout = try testGitOutput(arena, io, executable, &.{"--exec-path"});
    const exec_path = try std.Io.Dir.realPathFileAbsoluteAlloc(io, std.mem.trimEnd(u8, exec_stdout, "\r\n"), arena);
    try testGit(arena, io, executable, &.{ "init", "--quiet", "--initial-branch=main", "--", source });
    try tmp.dir.writeFile(io, .{ .sub_path = "source/pinned.txt", .data = "pinned\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "source/.gitconfig", .data = "# base config\n" });
    try testGit(arena, io, executable, &.{ "-C", source, "add", "pinned.txt", ".gitconfig" });
    try testGit(arena, io, executable, &.{ "-C", source, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-m", "base" });
    const base_stdout = try testGitOutput(arena, io, executable, &.{ "-C", source, "rev-parse", "HEAD" });
    const base_oid = std.mem.trimEnd(u8, base_stdout, "\r\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "source/pinned.txt", .data = "source moved\n" });
    try testGit(arena, io, executable, &.{ "-C", source, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-am", "move source" });
    const source_head_oid = std.mem.trimEnd(u8, try testGitOutput(arena, io, executable, &.{ "-C", source, "rev-parse", "HEAD" }), "\r\n");

    const owner_id = "018e1234-5678-7abc-8def-0123456789ab";
    const paths = try layout(arena, home, owner_id);
    const upload_alias = try std.fs.path.join(arena, &.{ tooling, "git-upload-pack" });
    try std.Io.Dir.symLinkAbsolute(io, executable, upload_alias, .{});
    const input = FilesystemContextInput{
        .canonical_home = home,
        .source_worktree = source,
        .source_git_dir = source_git,
        .protected_roots = &.{},
        .owner_id = owner_id,
        .trusted_git = .{ .executable = executable, .upload_pack = upload_alias, .exec_path = exec_path, .home = tooling, .xdg_config_home = tooling, .temp_dir = tooling, .template_dir = template },
    };
    var owner: checkout_owners.Owner = .{
        .ownerId = owner_id,
        .canonicalSourceRepo = source,
        .sourceGitDir = source_git,
        .checkoutPath = paths.checkout_path,
        .privateGitDir = paths.private_git_dir,
        .objectFormat = .sha1,
        .baseOid = base_oid,
        .publishedOid = base_oid,
        .storageMode = .legacy,
        .state = .preparing,
        .pendingExpectedOid = null,
        .pendingNewOid = null,
        .conflictReason = null,
        .revision = 0,
        .publicationGeneration = null,
        .createdAt = 0,
        .updatedAt = 0,
        .publicRef = "refs/heads/harness/" ++ owner_id,
        .branch = "harness/" ++ owner_id,
    };
    var wrong = owner;
    wrong.privateGitDir = source_git;
    try std.testing.expectError(error.InvalidCheckoutOwner, prepareOwned(allocator, io, input, wrong));
    wrong = owner;
    wrong.publicRef = "refs/heads/another-owner";
    try std.testing.expectError(error.InvalidCheckoutOwner, prepareOwned(allocator, io, input, wrong));
    try std.testing.expect(!try pathExists(io, paths.checkout_path));

    try testGit(arena, io, executable, &.{ "-C", source, "config", "include.path", "/dev/null" });
    try std.testing.expectError(error.UnsupportedSourceRepository, prepareOwned(allocator, io, input, owner));
    try std.testing.expect(!try pathExists(io, paths.checkout_path));
    try testGit(arena, io, executable, &.{ "-C", source, "config", "--unset", "include.path" });
    try std.testing.expectEqualStrings("[core]\n\trepositoryformatversion = 1\n\tbare = false\n[extensions]\n\tobjectFormat = sha1\n", try privateConfig(arena, .sha1, null, null));
    const worker_name = "Fixture \"Quoted\" \\ Team #1";
    const worker_email = "fixture+worker@example.invalid";
    try testGit(arena, io, executable, &.{ "-C", source, "config", "--add", "user.name", "Old Fixture" });
    try testGit(arena, io, executable, &.{ "-C", source, "config", "--add", "user.name", worker_name });
    try testGit(arena, io, executable, &.{ "-C", source, "config", "user.email", worker_email });
    const remote_dir = "Remote \"quoted\" \\ repo.git";
    const remote_path = try std.fs.path.join(arena, &.{ root, remote_dir });
    try testGit(arena, io, executable, &.{ "clone", "--bare", "--no-local", "--quiet", "--", source, remote_path });
    try testGit(arena, io, executable, &.{ "-C", remote_path, "update-ref", "refs/heads/peer", base_oid });
    try testGit(arena, io, executable, &.{ "-C", remote_path, "symbolic-ref", "HEAD", "refs/heads/peer" });
    try testGit(arena, io, executable, &.{ "-C", remote_path, "update-ref", "-d", "refs/heads/main", source_head_oid });
    const relative_url = "../" ++ remote_dir;
    const backup_url = "https://git.example.invalid:8443/team/backup.git";
    const first_push_url = "ssh://git@git.example.invalid:2222/team/project.git";
    const second_push_url = "git@git.example.invalid:team/second.git";
    const ipv6_push_url = "ssh://git@[2001:db8::1]:2222/team/ipv6.git";
    const ipv6_fetch_url = "https://[2001:db8::2]/team/mirror.git";
    const first_fetch = "+refs/heads/*:refs/remotes/origin/*";
    const second_fetch = "+refs/heads/peer:refs/remotes/secondary/peer";
    const first_push = "refs/heads/peer:refs/heads/peer";
    const second_push = "refs/heads/main:refs/heads/archive";
    const owner_remote_key = "branch.harness/" ++ owner_id ++ ".remote";
    const owner_merge_key = "branch.harness/" ++ owner_id ++ ".merge";
    const review_remote_key = "branch.Review.\"qa.remote";
    const review_merge_key = "branch.Review.\"qa.merge";
    for ([_][2][]const u8{
        .{ "remote.origin.url", relative_url },
        .{ "remote.origin.url", backup_url },
        .{ "remote.origin.pushurl", first_push_url },
        .{ "remote.origin.pushurl", second_push_url },
        .{ "remote.origin.pushurl", ipv6_push_url },
        .{ "remote.origin.fetch", first_fetch },
        .{ "remote.origin.fetch", second_fetch },
        .{ "remote.origin.push", first_push },
        .{ "remote.origin.push", second_push },
        .{ "remote.Other.Mirror.url", second_push_url },
        .{ "remote.Other.Mirror.url", ipv6_fetch_url },
        .{ owner_remote_key, "origin" },
        .{ owner_merge_key, "refs/heads/peer" },
        .{ review_remote_key, "." },
        .{ review_merge_key, "refs/heads/main" },
        .{ review_merge_key, "refs/heads/peer" },
    }) |route| {
        try testGit(arena, io, executable, &.{ "-C", source, "config", "--add", route[0], route[1] });
    }
    const source_config = try tmp.dir.readFileAlloc(io, "source/.git/config", arena, .limited(4096));
    for ([_][2][]const u8{
        .{ "remote.origin.url", "custom::fixture" },
        .{ "remote.origin.url", "https://fixture@git.example.invalid/project" },
        .{ "remote.origin.url", "https://git.example.invalid/project?token=fixture" },
        .{ "remote.origin.pushurl", "ssh://git:fixture@git.example.invalid/project" },
        .{ "remote.origin.pushurl", "ssh://git:@git.example.invalid/project" },
        .{ "remote.origin.url", "https://[2001:db8::2]extra/team/mirror.git" },
        .{ "remote.origin.pushurl", "ssh://git@[2001:db8::1]extra:2222/team/ipv6.git" },
        .{ "remote.origin.url", "https://git.example.invalid:+443/team/backup.git" },
        .{ "remote.origin.url", "https://git.example.invalid:8_443/team/backup.git" },
        .{ "remote.origin.url", "https://git.example.invalid:/team/backup.git" },
        .{ "remote.origin.pushurl", "ssh://git@[2001:db8::1]:65536/team/ipv6.git" },
        .{ "remote.origin.uploadpack", "fixture" },
        .{ "branch.main.pushremote", "Other.Mirror" },
        .{ "branch.main.remote", "https://git.example.invalid/implicit-remote" },
    }) |unsupported| {
        try testGit(arena, io, executable, &.{ "-C", source, "config", "--add", unsupported[0], unsupported[1] });
        try std.testing.expectError(error.UnsupportedSourceRepository, prepareOwned(allocator, io, input, owner));
        try tmp.dir.writeFile(io, .{ .sub_path = "source/.git/config", .data = source_config });
    }
    try testGit(arena, io, executable, &.{ "-C", source, "config", "user.signingKey", "fixture" });
    try std.testing.expectError(error.UnsupportedSourceRepository, prepareOwned(allocator, io, input, owner));
    try testGit(arena, io, executable, &.{ "-C", source, "config", "--unset", "user.signingKey" });
    try testGit(arena, io, executable, &.{ "-C", source, "config", "--add", "user.name", "Fixture\nOther" });
    try std.testing.expectError(error.UnsupportedSourceRepository, prepareOwned(allocator, io, input, owner));
    try tmp.dir.writeFile(io, .{ .sub_path = "source/.git/config", .data = source_config });

    const nested_git = try std.fs.path.join(arena, &.{ source_git, ".git" });
    try testGit(arena, io, executable, &.{ "init", "--bare", "--quiet", "--", nested_git });
    try std.testing.expectError(error.UnsupportedSourceRepository, prepareOwned(allocator, io, input, owner));
    try std.testing.expect(!try pathExists(io, paths.checkout_path));
    try std.testing.expect(!try pathExists(io, std.fs.path.dirname(paths.private_git_dir).?));
    try tmp.dir.rename("source/.git/.git", tmp.dir, "source/.git/nested-rejected", io);

    try tmp.dir.rename("source/.git/HEAD", tmp.dir, "source/.git/HEAD-original", io);
    try tmp.dir.writeFile(io, .{ .sub_path = "source/.git/HEAD", .data = "invalid head\n" });
    try std.testing.expectError(error.UnsupportedSourceRepository, prepareOwned(allocator, io, input, owner));
    try std.testing.expect(!try pathExists(io, std.fs.path.dirname(paths.private_git_dir).?));
    try tmp.dir.rename("source/.git/HEAD-original", tmp.dir, "source/.git/HEAD", io);

    const base_tree = try std.fmt.allocPrint(arena, "{s}^{{tree}}", .{base_oid});
    const unrelated = std.mem.trimEnd(u8, try testGitOutput(arena, io, executable, &.{ "-C", source, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit-tree", base_tree, "-m", "unrelated" }), "\r\n");
    const owner_dir = std.fs.path.dirname(paths.private_git_dir).?;
    const prepared_dir = std.Io.Dir.cwd();
    try tmp.dir.createDirPath(io, "harness/private-git/.prepare-abandoned");
    try tmp.dir.writeFile(io, .{ .sub_path = "harness/private-git/.prepare-abandoned/pending", .data = "abandoned clone\n" });
    try std.Io.Dir.createDirAbsolute(io, owner_dir, .fromMode(0o700));
    const unsealed = try std.fs.path.join(arena, &.{ owner_dir, "unsealed" });
    try prepared_dir.writeFile(io, .{ .sub_path = unsealed, .data = "unknown owner data\n" });
    try std.testing.expectError(error.IncompletePrivateCheckout, prepareOwned(allocator, io, input, owner));
    try std.testing.expectEqualStrings("unknown owner data\n", try prepared_dir.readFileAlloc(io, unsealed, arena, .limited(32)));
    try prepared_dir.deleteFile(io, unsealed);
    try prepared_dir.deleteDir(io, owner_dir);
    try testGit(arena, io, executable, &.{ "-C", source, "update-ref", "HEAD", unrelated });
    try std.testing.expectError(error.GitCommandFailed, prepareOwned(allocator, io, input, owner));
    try std.testing.expect(!try pathExists(io, owner_dir));
    try std.testing.expect(!try pathExists(io, paths.checkout_path));
    var private_parent = try tmp.dir.openDir(io, "harness/private-git", .{ .iterate = true });
    defer private_parent.close(io);
    var entries = private_parent.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind == .directory) try std.testing.expectEqualStrings(".prepare-abandoned", entry.name);
    }
    try std.testing.expectEqualStrings("abandoned clone\n", try private_parent.readFileAlloc(io, ".prepare-abandoned/pending", arena, .limited(32)));
    try testGit(arena, io, executable, &.{ "-C", source, "update-ref", "HEAD", source_head_oid });

    const applied = try prepareOwned(allocator, io, input, owner);
    try std.testing.expect(applied == .prepared and applied.prepared == .created);
    const pinned = try std.fs.path.join(arena, &.{ paths.checkout_path, "pinned.txt" });
    try std.testing.expectEqualStrings("pinned\n", try std.Io.Dir.cwd().readFileAlloc(io, pinned, arena, .limited(32)));
    const staged_checkout = try std.fs.path.join(arena, &.{ owner_dir, "checkout" });
    try prepared_dir.renamePreserve(paths.checkout_path, prepared_dir, staged_checkout, io);
    try std.Io.Dir.createDirAbsolute(io, paths.checkout_path, .fromMode(0o700));
    try prepared_dir.writeFile(io, .{ .sub_path = pinned, .data = "unrelated work\n" });
    try std.testing.expectError(error.IncompletePrivateCheckout, prepareOwned(allocator, io, input, owner));
    try std.testing.expectEqualStrings("unrelated work\n", try prepared_dir.readFileAlloc(io, pinned, arena, .limited(32)));
    try prepared_dir.deleteFile(io, pinned);
    try prepared_dir.deleteDir(io, paths.checkout_path);
    const staged_pinned = try std.fs.path.join(arena, &.{ staged_checkout, "pinned.txt" });
    try prepared_dir.writeFile(io, .{ .sub_path = staged_pinned, .data = "dirty stage\n" });
    try std.testing.expectError(error.IncompletePrivateCheckout, prepareOwned(allocator, io, input, owner));
    try std.testing.expectEqualStrings("dirty stage\n", try prepared_dir.readFileAlloc(io, staged_pinned, arena, .limited(32)));
    try prepared_dir.writeFile(io, .{ .sub_path = staged_pinned, .data = "pinned\n" });
    wrong = owner;
    wrong.revision += 1;
    try std.testing.expectError(error.IncompletePrivateCheckout, prepareOwned(allocator, io, input, wrong));
    const recovered = try prepareOwned(allocator, io, input, owner);
    try std.testing.expect(recovered == .prepared and recovered.prepared == .created);
    try prepared_dir.writeFile(io, .{ .sub_path = pinned, .data = "dirty after rename\n" });
    try std.testing.expectError(error.IncompletePrivateCheckout, prepareOwned(allocator, io, input, owner));
    try std.testing.expectEqualStrings("dirty after rename\n", try prepared_dir.readFileAlloc(io, pinned, arena, .limited(32)));
    try prepared_dir.writeFile(io, .{ .sub_path = pinned, .data = "pinned\n" });
    const advanced = std.mem.trimEnd(u8, try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit-tree", base_tree, "-p", base_oid, "-m", "advanced before ready" }), "\r\n");
    try testGit(arena, io, executable, &.{ "-C", paths.checkout_path, "update-ref", owner.publicRef, advanced, base_oid });
    try std.testing.expectError(error.InvalidCheckoutOwner, prepareOwned(allocator, io, input, owner));
    try std.testing.expectEqualStrings(advanced, std.mem.trimEnd(u8, try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "rev-parse", "HEAD" }), "\r\n"));
    try testGit(arena, io, executable, &.{ "-C", paths.checkout_path, "update-ref", owner.publicRef, base_oid, advanced });
    const recovered_again = try prepareOwned(allocator, io, input, owner);
    try std.testing.expect(recovered_again == .prepared and recovered_again.prepared == .reused);

    if (builtin.os.tag == .linux) {
        var old_ready = owner;
        old_ready.state = .ready;
        try std.testing.expectError(error.InvalidCheckoutOwner, prepareLinuxOwned(allocator, io, input, old_ready));
        const legacy = try prepareOwned(allocator, io, input, old_ready);
        try std.testing.expect(legacy == .prepared and legacy.prepared == .reused);

        const linux_owner_id = "018e1234-5678-7abc-8def-0123456789ae";
        const linux_paths = try layout(arena, home, linux_owner_id);
        var linux_input = input;
        linux_input.owner_id = linux_owner_id;
        const db = try @import("../db/sqlite.zig").Db.open(allocator, ":memory:");
        defer db.close();
        const migrate = @import("../db/migrate.zig");
        _ = try migrate.run(db, &migrate.embedded);
        var linux_owner = try checkout_owners.createOwner(db, arena, .{
            .ownerId = linux_owner_id,
            .canonicalSourceRepo = owner.canonicalSourceRepo,
            .sourceGitDir = owner.sourceGitDir,
            .checkoutPath = linux_paths.checkout_path,
            .privateGitDir = linux_paths.private_git_dir,
            .objectFormat = owner.objectFormat,
            .baseOid = owner.baseOid,
            .storageMode = .@"linux-srt-v1",
        }, 1);
        try tmp.dir.createDirPath(io, "guard-fixture/checkout");
        try tmp.dir.createDirPath(io, "guard-fixture/outside");
        try tmp.dir.writeFile(io, .{ .sub_path = "guard-fixture/outside/sentinel", .data = "untouched\n" });
        try tmp.dir.symLink(io, "../outside", "guard-fixture/checkout/.claude", .{ .is_directory = true });
        var guard_owner = linux_owner;
        guard_owner.checkoutPath = try tmp.dir.realPathFileAlloc(io, "guard-fixture/checkout", arena);
        var guard_failure: ?raw_process.Failure = null;
        try std.testing.expectError(error.UntrustedFilesystemEntry, createLinuxCheckoutGuards(arena, allocator, io, linux_input.trusted_git, guard_owner, &guard_failure));
        try std.testing.expectEqualStrings("untouched\n", try tmp.dir.readFileAlloc(io, "guard-fixture/outside/sentinel", arena, .limited(32)));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "guard-fixture/checkout/.gitconfig", .{}));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "guard-fixture/outside/commands", .{}));
        const prepared = try prepareLinuxOwned(allocator, io, linux_input, linux_owner);
        try std.testing.expect(prepared == .prepared and prepared.prepared == .created);
        const guard_identity = try checkoutGuardIdentity(arena, io, linux_paths.checkout_path);
        const linux_stage = try std.fs.path.join(arena, &.{ std.fs.path.dirname(linux_paths.private_git_dir).?, "checkout" });
        try prepared_dir.renamePreserve(linux_paths.checkout_path, prepared_dir, linux_stage, io);
        const linux_recovered = try prepareLinuxOwned(allocator, io, linux_input, linux_owner);
        try std.testing.expect(linux_recovered == .prepared and linux_recovered.prepared == .created);
        try std.testing.expectEqualStrings(guard_identity, try checkoutGuardIdentity(arena, io, linux_paths.checkout_path));
        try std.testing.expectEqualStrings("", try testGitOutput(arena, io, executable, &.{ "-C", linux_paths.checkout_path, "status", "--porcelain", "--untracked-files=all", "--ignored" }));
        try std.testing.expectEqualStrings("false\n", try testGitOutput(arena, io, executable, &.{ "-C", linux_paths.checkout_path, "rev-parse", "--is-shallow-repository" }));

        linux_owner = try checkout_owners.markReady(db, arena, linux_owner, 2);
        const reserved = try std.fs.path.join(arena, &.{ linux_paths.private_git_dir, "config.lock" });
        const reserved_file = try prepared_dir.openFile(io, reserved, .{ .follow_symlinks = false });
        defer reserved_file.close(io);
        try reserved_file.setPermissions(io, .fromMode(0o644));
        try std.testing.expectError(error.UntrustedFilesystemEntry, prepareLinuxOwned(allocator, io, linux_input, linux_owner));
        try reserved_file.setPermissions(io, .fromMode(0o600));
        const tracked_config = try std.fs.path.join(arena, &.{ linux_paths.checkout_path, ".gitconfig" });
        try std.testing.expectEqualStrings("# base config\n", try prepared_dir.readFileAlloc(io, tracked_config, arena, .limited(40)));
        try prepared_dir.writeFile(io, .{ .sub_path = tracked_config, .data = "# unexpected config\n" });
        try std.testing.expectError(error.IncompletePrivateCheckout, prepareLinuxOwned(allocator, io, linux_input, linux_owner));
        try std.testing.expectEqualStrings("# unexpected config\n", try prepared_dir.readFileAlloc(io, tracked_config, arena, .limited(40)));
        try prepared_dir.writeFile(io, .{ .sub_path = tracked_config, .data = "# base config\n" });
        const readiness = try requireLinuxSandboxReady(arena, allocator, io, linux_input, linux_owner);
        switch (readiness) {
            .ready => |ready| try std.testing.expectEqualDeep(linux_owner, ready.owner),
            .failed => |failed| {
                var git_failure = failed;
                _ = git_failure.retryCleanup();
                return git_failure.cleanup_error orelse git_failure.cause;
            },
        }
        const linux_config = try std.fs.path.join(arena, &.{ linux_paths.private_git_dir, "config" });
        const linux_config_bytes = try prepared_dir.readFileAlloc(io, linux_config, arena, .limited(output_limit));
        const original_config_first_byte = linux_config_bytes[0];
        linux_config_bytes[0] ^= 1;
        try prepared_dir.writeFile(io, .{ .sub_path = linux_config, .data = linux_config_bytes });
        try std.testing.expectError(error.IncompletePrivateCheckout, requireLinuxSandboxReady(arena, allocator, io, linux_input, linux_owner));
        linux_config_bytes[0] = original_config_first_byte;
        try prepared_dir.writeFile(io, .{ .sub_path = linux_config, .data = linux_config_bytes });
        try std.testing.expectError(error.InvalidCheckoutOwner, prepareOwned(allocator, io, linux_input, linux_owner));
        const manifest = try std.fs.path.join(arena, &.{ linux_paths.controls_path, linux_seal });
        try prepared_dir.deleteFile(io, manifest);
        try std.testing.expectError(error.IncompletePrivateCheckout, prepareLinuxOwned(allocator, io, linux_input, linux_owner));
    } else {
        try std.testing.expectError(error.InvalidCheckoutOwner, prepareLinuxOwned(allocator, io, input, owner));
        var linux_owner = owner;
        linux_owner.storageMode = .@"linux-srt-v1";
        try std.testing.expectError(error.UnsupportedSandboxLayout, prepareLinuxOwned(allocator, io, input, linux_owner));
        try std.testing.expectError(error.InvalidCheckoutOwner, requireLinuxSandboxReady(arena, allocator, io, input, linux_owner));
        linux_owner.state = .ready;
        try std.testing.expectError(error.UnsupportedSandboxLayout, requireLinuxSandboxReady(arena, allocator, io, input, linux_owner));
    }

    const public_ref_path = try std.fs.path.join(arena, &.{ source_git, owner.publicRef });
    try std.testing.expect(!try pathExists(io, public_ref_path));
    try testGit(arena, io, executable, &.{ "-C", source, "update-ref", owner.publicRef, base_oid });
    try std.testing.expectEqualStrings(worker_name ++ "\n", try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "config", "--local", "--get-all", "user.name" }));
    try std.testing.expectEqualStrings("Other.Mirror\norigin\n", try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "remote" }));
    const rebased_fetch_urls = try std.fmt.allocPrint(arena, "{s}/{s}\n{s}\n", .{ source, relative_url, backup_url });
    try std.testing.expectEqualStrings(rebased_fetch_urls, try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "remote", "get-url", "--all", "origin" }));
    try std.testing.expectEqualStrings(first_push_url ++ "\n" ++ second_push_url ++ "\n" ++ ipv6_push_url ++ "\n", try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "remote", "get-url", "--push", "--all", "origin" }));
    try std.testing.expectEqualStrings(second_push_url ++ "\n" ++ ipv6_fetch_url ++ "\n", try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "remote", "get-url", "--all", "Other.Mirror" }));
    for ([_][2][]const u8{
        .{ "remote.origin.fetch", first_fetch ++ "\n" ++ second_fetch ++ "\n" },
        .{ "remote.origin.push", first_push ++ "\n" ++ second_push ++ "\n" },
        .{ owner_remote_key, "origin\n" },
        .{ owner_merge_key, "refs/heads/peer\n" },
        .{ review_remote_key, ".\n" },
        .{ review_merge_key, "refs/heads/main\nrefs/heads/peer\n" },
    }) |route| {
        try std.testing.expectEqualStrings(route[1], try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "config", "--local", "--get-all", route[0] }));
    }
    try std.testing.expectEqualStrings("", try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "for-each-ref", "--format=%(refname)", "refs/remotes/origin" }));
    try testGit(arena, io, executable, &.{ "-C", paths.checkout_path, "-c", "protocol.allow=never", "-c", "protocol.file.allow=always", "fetch", "--no-tags", "--no-auto-maintenance", "origin" });
    try std.testing.expectEqualStrings("", try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "for-each-ref", "--format=%(refname)", "refs/remotes/origin/main" }));
    try std.testing.expectEqualStrings("refs/remotes/origin/peer\n", try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "rev-parse", "--symbolic-full-name", "@{upstream}" }));
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}\n", .{base_oid}), try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "rev-parse", "@{upstream}" }));
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}\n", .{base_oid}), try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "rev-parse", "refs/remotes/secondary/peer" }));
    try testGit(arena, io, executable, &.{ "-C", paths.checkout_path, "commit", "--allow-empty", "-m", "worker change" });
    try std.testing.expectEqualStrings(worker_name ++ " <" ++ worker_email ++ ">\n" ++ worker_name ++ " <" ++ worker_email ++ ">\n", try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "show", "-s", "--format=%an <%ae>%n%cn <%ce>", "HEAD" }));
    const next_oid = std.mem.trimEnd(u8, try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "rev-parse", "HEAD" }), "\r\n");
    const tree = try std.fmt.allocPrint(arena, "{s}^{{tree}}", .{next_oid});
    const amended_tree = std.mem.trimEnd(u8, try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "rev-parse", tree }), "\r\n");
    const amended_oid = std.mem.trimEnd(u8, try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit-tree", amended_tree, "-p", base_oid, "-m", "worker amended" }), "\r\n");
    const pin_ref = "refs/harness/pending/" ++ owner_id ++ "/2";
    const other_ref = "refs/heads/harness/other-owner";
    var pending = owner;
    pending.state = .publishing;
    pending.revision = 2;
    pending.publicationGeneration = 2;
    pending.pendingExpectedOid = base_oid;
    pending.pendingNewOid = next_oid;
    const base_line = try std.fmt.allocPrint(arena, "{s}\n", .{base_oid});
    const next_line = try std.fmt.allocPrint(arena, "{s}\n", .{next_oid});
    const upload_pack = try std.fs.path.join(arena, &.{ tooling, "racing-upload-pack" });
    const worker_ref = try std.fmt.allocPrint(arena, "refs/heads/{s}", .{owner.branch});
    const race_marker = try std.fs.path.join(arena, &.{ tooling, "move-public" });
    const race_script = try std.fmt.allocPrint(arena,
        \\#!/bin/sh
        \\set -e
        \\/usr/bin/git -c core.hooksPath=/dev/null --git-dir={s} update-ref {s} {s}
        \\if [ -f "{s}" ]; then
        \\    /usr/bin/git -c core.hooksPath=/dev/null --git-dir={s} symbolic-ref {s} {s}
        \\fi
        \\exec /usr/bin/git-upload-pack "$@"
    ++ "\n", .{ paths.private_git_dir, worker_ref, base_oid, race_marker, source_git, owner.publicRef, other_ref });
    {
        const script = try tmp.dir.createFile(io, "tooling/racing-upload-pack", .{ .exclusive = true, .permissions = .fromMode(0o700) });
        defer script.close(io);
        try script.writeStreamingAll(io, race_script);
    }
    var race_input = input;
    race_input.trusted_git.upload_pack = upload_pack;

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = pinned, .data = "staged\n" });
    try testGit(arena, io, executable, &.{ "-C", paths.checkout_path, "add", "pinned.txt" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = pinned, .data = "dirty\n" });
    const untracked = try std.fs.path.join(arena, &.{ paths.checkout_path, "untracked.txt" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = untracked, .data = "untracked\n" });

    try testGit(arena, io, executable, &.{ "-C", paths.checkout_path, "update-ref", worker_ref, amended_oid });
    const pending_object = try std.fs.path.join(arena, &.{ paths.private_git_dir, "objects", next_oid[0..2], next_oid[2..] });
    const saved_object = try std.fs.path.join(arena, &.{ root, "saved-pending-commit" });
    try std.Io.Dir.renameAbsolute(pending_object, saved_object, io);
    try std.testing.expectError(error.GitCommandFailed, importPendingOwned(allocator, io, input, pending));
    try std.testing.expectEqualStrings(base_line, try testGitOutput(arena, io, executable, &.{ "-C", source, "show-ref", "--hash", "--verify", owner.publicRef }));
    try std.testing.expectError(error.GitCommandFailed, testGit(arena, io, executable, &.{ "-C", source, "show-ref", "--verify", pin_ref }));
    try std.Io.Dir.renameAbsolute(saved_object, pending_object, io);

    try testGit(arena, io, executable, &.{ "-C", source, "update-ref", other_ref, base_oid });
    try tmp.dir.writeFile(io, .{ .sub_path = "tooling/move-public", .data = "" });
    try std.testing.expectError(error.GitCommandFailed, importPendingOwned(allocator, io, race_input, pending));
    try std.testing.expectEqualStrings(other_ref ++ "\n", try testGitOutput(arena, io, executable, &.{ "-C", source, "symbolic-ref", owner.publicRef }));
    try std.testing.expectError(error.GitCommandFailed, testGit(arena, io, executable, &.{ "-C", source, "show-ref", "--verify", pin_ref }));
    try tmp.dir.deleteFile(io, "tooling/move-public");
    try testGit(arena, io, executable, &.{ "-C", source, "update-ref", "--no-deref", owner.publicRef, base_oid });
    try testGit(arena, io, executable, &.{ "-C", source, "pack-refs", "--all" });
    const unpinned_object = try std.fs.path.join(arena, &.{ source_git, "objects", next_oid[0..2], next_oid[2..] });
    try std.Io.Dir.cwd().deleteFile(io, unpinned_object);
    try testGit(arena, io, executable, &.{ "-C", paths.checkout_path, "update-ref", worker_ref, amended_oid });

    const imported = try importPendingOwned(allocator, io, race_input, pending);
    try std.testing.expect(imported == .imported);
    try std.testing.expectEqualStrings(base_line, try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "rev-parse", "HEAD" }));
    try std.testing.expectEqualStrings(next_line, try testGitOutput(arena, io, executable, &.{ "-C", source, "show-ref", "--hash", "--verify", pin_ref }));
    try testGit(arena, io, executable, &.{ "-C", paths.checkout_path, "update-ref", worker_ref, amended_oid });
    try std.Io.Dir.renameAbsolute(pending_object, saved_object, io);
    try testGit(arena, io, executable, &.{ "-C", paths.checkout_path, "symbolic-ref", "HEAD", "refs/heads/another-owner" });
    try std.testing.expect((try importPendingOwned(allocator, io, input, pending)) == .already_imported);
    try std.testing.expectEqualStrings(next_line, try testGitOutput(arena, io, executable, &.{ "-C", source, "show-ref", "--hash", "--verify", pin_ref }));
    try std.testing.expectEqualStrings("worker change", std.mem.trimEnd(u8, try testGitOutput(arena, io, executable, &.{ "-C", source, "show", "-s", "--format=%s", next_oid }), "\r\n"));
    try testGit(arena, io, executable, &.{ "-C", source, "update-ref", owner.publicRef, next_oid });
    try std.testing.expect((try importPendingOwned(allocator, io, input, pending)) == .already_imported);
    try testGit(arena, io, executable, &.{ "-C", source, "update-ref", pin_ref, base_oid });
    try std.testing.expectError(error.SourceReferenceConflict, importPendingOwned(allocator, io, input, pending));
    try std.testing.expectError(error.SourceReferenceConflict, publishPinnedOwned(allocator, io, input, pending));
    try std.testing.expectEqualStrings(base_line, try testGitOutput(arena, io, executable, &.{ "-C", source, "show-ref", "--hash", "--verify", pin_ref }));
    try testGit(arena, io, executable, &.{ "-C", source, "update-ref", pin_ref, next_oid });
    const pin_lock = "source/.git/" ++ pin_ref ++ ".lock";
    try tmp.dir.writeFile(io, .{ .sub_path = pin_lock, .data = "", .flags = .{ .exclusive = true } });
    try std.testing.expectError(error.GitCommandFailed, publishPinnedOwned(allocator, io, input, pending));
    try std.testing.expectEqualStrings(next_line, try testGitOutput(arena, io, executable, &.{ "-C", source, "show-ref", "--hash", "--verify", pin_ref }));
    try tmp.dir.deleteFile(io, pin_lock);
    const other_pin = "refs/harness/pending/" ++ owner_id ++ "/3";
    try testGit(arena, io, executable, &.{ "-C", source, "update-ref", other_pin, next_oid });
    try testGit(arena, io, executable, &.{ "-C", source, "pack-refs", "--all" });
    try std.testing.expect((try publishPinnedOwned(allocator, io, input, pending)) == .published);
    try std.testing.expectEqualStrings(next_line, try testGitOutput(arena, io, executable, &.{ "-C", source, "show-ref", "--hash", "--verify", owner.publicRef }));
    try std.testing.expectError(error.GitCommandFailed, testGit(arena, io, executable, &.{ "-C", source, "show-ref", "--verify", pin_ref }));
    try std.testing.expect((try importPendingOwned(allocator, io, input, pending)) == .already_published);
    try std.testing.expectEqualStrings(next_line, try testGitOutput(arena, io, executable, &.{ "-C", source, "show-ref", "--hash", "--verify", other_pin }));
    try std.testing.expectEqualStrings(base_line, try testGitOutput(arena, io, executable, &.{ "-C", source, "show-ref", "--hash", "--verify", other_ref }));
    try testGit(arena, io, executable, &.{ "-C", source, "update-ref", pin_ref, next_oid });
    try testGit(arena, io, executable, &.{ "-C", source, "symbolic-ref", owner.publicRef, other_ref });
    try std.testing.expectError(error.GitCommandFailed, publishPinnedOwned(allocator, io, input, pending));
    try std.testing.expectEqualStrings(other_ref ++ "\n", try testGitOutput(arena, io, executable, &.{ "-C", source, "symbolic-ref", owner.publicRef }));
    try std.testing.expectEqualStrings(base_line, try testGitOutput(arena, io, executable, &.{ "-C", source, "show-ref", "--hash", "--verify", other_ref }));
    try std.testing.expectEqualStrings(next_line, try testGitOutput(arena, io, executable, &.{ "-C", source, "show-ref", "--hash", "--verify", pin_ref }));
    try testGit(arena, io, executable, &.{ "-C", source, "update-ref", "--no-deref", owner.publicRef, base_oid });
    const source_head = try testGitOutput(arena, io, executable, &.{ "-C", source, "symbolic-ref", "HEAD" });
    try testGit(arena, io, executable, &.{ "-C", source, "symbolic-ref", pin_ref, std.mem.trimEnd(u8, source_head, "\r\n") });
    try std.testing.expectError(error.GitCommandFailed, publishPinnedOwned(allocator, io, input, pending));
    try std.testing.expectEqualStrings(source_head, try testGitOutput(arena, io, executable, &.{ "-C", source, "symbolic-ref", pin_ref }));
    try std.testing.expectEqualStrings(base_line, try testGitOutput(arena, io, executable, &.{ "-C", source, "show-ref", "--hash", "--verify", owner.publicRef }));
    try testGit(arena, io, executable, &.{ "-C", source, "update-ref", "--no-deref", pin_ref, next_oid });
    try testGit(arena, io, executable, &.{ "-C", source, "pack-refs", "--all" });
    try tmp.dir.writeFile(io, .{ .sub_path = "source/.git/FETCH_HEAD", .data = "existing fetch head\n" });
    {
        const hook = try tmp.dir.createFile(io, "source/.git/hooks/reference-transaction", .{
            .exclusive = true,
            .permissions = .fromMode(0o700),
        });
        defer hook.close(io);
        try hook.writeStreamingAll(io, "#!/bin/sh\nexit 1\n");
    }
    const publication = try publishPinnedOwned(allocator, io, input, pending);
    try std.testing.expect(publication == .published);
    try std.testing.expectEqualStrings(next_line, try testGitOutput(arena, io, executable, &.{ "-C", source, "show-ref", "--hash", "--verify", owner.publicRef }));
    try std.testing.expectError(error.GitCommandFailed, testGit(arena, io, executable, &.{ "-C", source, "show-ref", "--verify", pin_ref }));
    try std.testing.expect((try publishPinnedOwned(allocator, io, input, pending)) == .published);
    try std.testing.expectEqualStrings(base_line, try testGitOutput(arena, io, executable, &.{ "-C", source, "show-ref", "--hash", "--verify", other_ref }));
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}\n", .{source_head_oid}), try testGitOutput(arena, io, executable, &.{ "-C", source, "rev-parse", "HEAD" }));
    try std.testing.expectEqualStrings(source_config, try tmp.dir.readFileAlloc(io, "source/.git/config", arena, .limited(4096)));
    try std.testing.expectEqualStrings("existing fetch head\n", try tmp.dir.readFileAlloc(io, "source/.git/FETCH_HEAD", arena, .limited(32)));
    const pin_path = try std.fs.path.join(arena, &.{ source_git, pin_ref });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(pin_path).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = pin_path, .data = "invalid pin contents\n" });
    try std.testing.expectError(error.SourceReferenceConflict, importPendingOwned(allocator, io, input, pending));
    try std.testing.expectError(error.SourceReferenceConflict, publishPinnedOwned(allocator, io, input, pending));
    try std.Io.Dir.cwd().deleteFile(io, pin_path);

    const nested_public = try std.fmt.allocPrint(arena, "{s}/unrelated", .{owner.publicRef});
    try testGit(arena, io, executable, &.{ "-C", source, "-c", "core.hooksPath=/dev/null", "update-ref", "-d", owner.publicRef });
    try testGit(arena, io, executable, &.{ "-C", source, "-c", "core.hooksPath=/dev/null", "update-ref", nested_public, next_oid });
    try testGit(arena, io, executable, &.{ "-C", source, "-c", "core.hooksPath=/dev/null", "pack-refs", "--all" });
    try std.testing.expect(!try pathExists(io, public_ref_path));
    try std.testing.expectEqualStrings(next_line, try testGitOutput(arena, io, executable, &.{ "-C", source, "show-ref", "--hash", "--verify", nested_public }));
    try std.testing.expectError(error.SourceReferenceConflict, importPendingOwned(allocator, io, input, pending));
    try std.testing.expectError(error.SourceReferenceConflict, publishPinnedOwned(allocator, io, input, pending));
    try testGit(arena, io, executable, &.{ "-C", source, "-c", "core.hooksPath=/dev/null", "update-ref", "-d", nested_public });
    try testGit(arena, io, executable, &.{ "-C", source, "-c", "core.hooksPath=/dev/null", "update-ref", owner.publicRef, next_oid });

    try std.testing.expect((try importPendingOwned(allocator, io, input, pending)) == .already_published);
    try testGit(arena, io, executable, &.{ "-C", paths.checkout_path, "symbolic-ref", "HEAD", worker_ref });
    try std.testing.expectEqualStrings(amended_oid, std.mem.trimEnd(u8, try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "rev-parse", "HEAD" }), "\r\n"));
    try std.Io.Dir.renameAbsolute(saved_object, pending_object, io);

    const alternates = try std.fs.path.join(arena, &.{ paths.private_git_dir, "objects/info/alternates" });
    try std.testing.expect(!try pathExists(io, alternates));

    const unexpected_marker = try std.fs.path.join(arena, &.{ paths.controls_path, linux_seal });
    try writeReservation(io, unexpected_marker, "");
    try std.testing.expectError(error.InvalidCheckoutOwner, importPendingOwned(allocator, io, input, pending));
    try std.testing.expectError(error.InvalidCheckoutOwner, publishPinnedOwned(allocator, io, input, pending));
    try prepared_dir.deleteFile(io, unexpected_marker);

    owner.state = .ready;
    try prepared_dir.deleteFile(io, try std.fs.path.join(arena, &.{ paths.controls_path, "preparation" }));
    const private_config_path = try std.fs.path.join(arena, &.{ paths.private_git_dir, "config" });
    const private_config = try prepared_dir.readFileAlloc(io, private_config_path, arena, .limited(4096));
    for ([_][2][]const u8{
        .{ "user.email", "changed@example.invalid" },
        .{ "remote.origin.pushurl", "https://git.example.invalid/changed.git" },
    }) |change| {
        try testGit(arena, io, executable, &.{ "-C", source, "config", "--add", change[0], change[1] });
        try std.testing.expectError(error.IncompletePrivateCheckout, prepareOwned(allocator, io, input, owner));
        try std.testing.expectError(error.IncompletePrivateCheckout, importPendingOwned(allocator, io, input, pending));
        try std.testing.expectError(error.IncompletePrivateCheckout, publishPinnedOwned(allocator, io, input, pending));
        try std.testing.expectEqualStrings(private_config, try prepared_dir.readFileAlloc(io, private_config_path, arena, .limited(4096)));
        try tmp.dir.writeFile(io, .{ .sub_path = "source/.git/config", .data = source_config });
    }
    try tmp.dir.rename("source/.git/objects", tmp.dir, "source/.git/objects-disabled", io);
    const reused = try prepareOwned(allocator, io, input, owner);
    try std.testing.expect(reused == .prepared and reused.prepared == .reused);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}\n", .{base_oid}), try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "rev-parse", "refs/remotes/origin/peer" }));
    try std.testing.expectEqualStrings("dirty\n", try std.Io.Dir.cwd().readFileAlloc(io, pinned, arena, .limited(32)));
    try std.testing.expectEqualStrings("untracked\n", try std.Io.Dir.cwd().readFileAlloc(io, untracked, arena, .limited(32)));
    try std.testing.expectEqualStrings("staged\n", try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "show", ":pinned.txt" }));

    const dir = std.Io.Dir.cwd();
    const head_path = try std.fs.path.join(arena, &.{ paths.private_git_dir, "HEAD" });
    try dir.hardLink(head_path, tmp.dir, "hard-linked-head", io, .{});
    try std.testing.expectError(error.UntrustedFilesystemEntry, prepareOwned(allocator, io, input, owner));
    try tmp.dir.deleteFile(io, "hard-linked-head");

    const owner_ref = try std.fs.path.join(arena, &.{ paths.private_git_dir, owner.publicRef });
    const owner_ref_parent = std.fs.path.dirname(owner_ref).?;
    const saved_ref_parent = try std.fs.path.join(arena, &.{ root, "saved-owner-refs" });
    try std.Io.Dir.renameAbsolute(owner_ref_parent, saved_ref_parent, io);
    try std.Io.Dir.symLinkAbsolute(io, saved_ref_parent, owner_ref_parent, .{ .is_directory = true });
    try std.testing.expectError(error.UntrustedFilesystemEntry, prepareOwned(allocator, io, input, owner));
    try dir.deleteFile(io, owner_ref_parent);
    try std.Io.Dir.renameAbsolute(saved_ref_parent, owner_ref_parent, io);

    const saved_ref = try std.fs.path.join(arena, &.{ root, "saved-owner-ref" });
    try std.Io.Dir.renameAbsolute(owner_ref, saved_ref, io);
    try std.Io.Dir.symLinkAbsolute(io, saved_ref, owner_ref, .{});
    try std.testing.expectError(error.UntrustedFilesystemEntry, prepareOwned(allocator, io, input, owner));
    try dir.deleteFile(io, owner_ref);
    try std.Io.Dir.renameAbsolute(saved_ref, owner_ref, io);

    const ref_bytes = try dir.readFileAlloc(io, owner_ref, arena, .limited(128));
    try dir.writeFile(io, .{ .sub_path = owner_ref, .data = "ref: refs/heads/master\n" });
    try std.testing.expectError(error.InvalidCheckoutOwner, prepareOwned(allocator, io, input, owner));
    const blob = try testGitOutput(arena, io, executable, &.{ "-C", paths.checkout_path, "rev-parse", ":pinned.txt" });
    try dir.writeFile(io, .{ .sub_path = owner_ref, .data = blob });
    try std.testing.expectError(error.InvalidCheckoutOwner, prepareOwned(allocator, io, input, owner));
    try dir.writeFile(io, .{ .sub_path = owner_ref, .data = ref_bytes });

    try testGit(arena, io, executable, &.{ "-C", paths.checkout_path, "pack-refs", "--all" });
    try std.testing.expect(!try pathExists(io, owner_ref));
    const reused_packed = try prepareOwned(allocator, io, input, owner);
    try std.testing.expect(reused_packed == .prepared and reused_packed.prepared == .reused);
    const packed_path = try std.fs.path.join(arena, &.{ paths.private_git_dir, "packed-refs" });
    const saved_packed = try std.fs.path.join(arena, &.{ root, "saved-packed-refs" });
    try std.Io.Dir.renameAbsolute(packed_path, saved_packed, io);
    try std.Io.Dir.symLinkAbsolute(io, saved_packed, packed_path, .{});
    try std.testing.expectError(error.UntrustedFilesystemEntry, prepareOwned(allocator, io, input, owner));
    try dir.deleteFile(io, packed_path);
    try std.Io.Dir.renameAbsolute(saved_packed, packed_path, io);

    try testGit(arena, io, executable, &.{ "-C", paths.checkout_path, "symbolic-ref", "HEAD", "refs/heads/another-owner" });
    try std.testing.expectError(error.InvalidCheckoutOwner, prepareOwned(allocator, io, input, owner));
    try std.testing.expectEqualStrings("dirty\n", try std.Io.Dir.cwd().readFileAlloc(io, pinned, arena, .limited(32)));
    try tmp.dir.rename("source/.git", tmp.dir, "source/.git-original", io);
    try tmp.dir.createDirPath(io, "source/.git");
    try std.testing.expectError(error.IncompletePrivateCheckout, prepareOwned(allocator, io, input, owner));
    const seal = try std.fs.path.join(arena, &.{ paths.controls_path, "prepared" });
    try std.Io.Dir.cwd().deleteFile(io, seal);
    try std.testing.expectError(error.IncompletePrivateCheckout, prepareOwned(allocator, io, input, owner));
    try std.testing.expectEqualStrings("dirty\n", try std.Io.Dir.cwd().readFileAlloc(io, pinned, arena, .limited(32)));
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
