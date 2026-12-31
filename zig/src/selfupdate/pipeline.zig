const std = @import("std");
const control_db = @import("control_db.zig");
const wire = @import("update_wire.zig");
const App = @import("../app.zig").App;
const codes = @import("../auth/codes.zig");
const sessions = @import("../auth/sessions.zig");
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");
const Actor = @import("../http/policy.zig").Actor;
const requests = @import("requests.zig");
const git_mod = @import("git.zig");
const proc = @import("proc.zig");
const build = @import("build.zig");
const snapshot = @import("snapshot.zig");
const classify = @import("classify.zig");
const owned = @import("owned_directory.zig");
const Allocator = std.mem.Allocator;

pub const unknown_base = "(running commit unknown: every change needs approval)";
pub const Options = struct {
    actor: Actor,
    running_commit: ?[]const u8 = if (@import("build_options").running_commit.len == 0) null else @import("build_options").running_commit,
    source_db: []const u8,
    worktree_path: []const u8,
    version_directory: []const u8,
    scratch_parent: []const u8,
    fresh_linux_runs: bool,
    bun: []const u8 = "bun",
    zig: []const u8 = "zig",
    build_timeout_ms: i64 = 600_000,
    verify_timeout_ms: i64 = 30_000,
    abort: ?*std.Io.Event = null,
};
pub const Prepared = struct { request: requests.Update, bundle: build.Bundle };
pub const Outcome = union(enum) { awaiting_approval, prepared: Prepared };
pub const Cleanup = enum { keep_bundle, discard_bundle };

pub const Pipeline = struct {
    allocator: Allocator,
    io: std.Io,
    app: *App,
    arena_state: std.heap.ArenaAllocator,
    options: Options,
    runner: proc.Runner,
    git: git_mod.Git,
    builder: build.Builder,
    verifier: snapshot.Verifier,
    diagnostic: git_mod.Diagnostic = .{},
    request: ?requests.Update = null,
    tree: ?git_mod.Worktree = null,
    bundle: ?build.Bundle = null,
    started: bool = false,
    prepared: bool = false,
    swapping: bool = false,
    cleaned: bool = false,
    failure: ?anyerror = null,
    reporting_failure: ?anyerror = null,

    pub fn create(allocator: Allocator, io: std.Io, app: *App, env: *const std.process.Environ.Map, options: Options) !*Pipeline {
        const self = try allocator.create(Pipeline);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .app = app,
            .arena_state = .init(allocator),
            .options = options,
            .runner = proc.Runner.init(allocator, io, env),
            .git = undefined,
            .builder = undefined,
            .verifier = snapshot.Verifier.init(allocator, io, env),
        };
        errdefer self.arena_state.deinit();
        const arena = self.arena_state.allocator();
        inline for (.{ "source_db", "worktree_path", "version_directory", "scratch_parent" }) |field| {
            const path = @field(options, field);
            if (!std.fs.path.isAbsolute(path) or std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
            const resolved = try std.fs.path.resolve(arena, &.{path});
            if (!std.mem.eql(u8, resolved, path)) return error.InvalidPath;
            @field(self.options, field) = if (comptime std.mem.eql(u8, field, "source_db") or std.mem.eql(u8, field, "scratch_parent"))
                try std.Io.Dir.cwd().realPathFileAlloc(io, resolved, arena)
            else blk: {
                const parent = std.fs.path.dirname(resolved) orelse return error.InvalidPath;
                const canonical_parent = try std.Io.Dir.cwd().realPathFileAlloc(io, parent, arena);
                break :blk try std.fs.path.join(arena, &.{ canonical_parent, std.fs.path.basename(resolved) });
            };
        }
        const paths = self.options;
        if (overlaps(paths.worktree_path, paths.version_directory) or overlaps(paths.worktree_path, paths.scratch_parent) or overlaps(paths.version_directory, paths.scratch_parent) or overlaps(paths.worktree_path, paths.source_db) or overlaps(paths.version_directory, paths.source_db) or overlaps(paths.scratch_parent, paths.source_db)) return error.OverlappingPaths;
        inline for (.{ "user_id", "session_id", "method" }) |field| @field(self.options.actor, field) = try arena.dupe(u8, @field(options.actor, field));
        inline for (.{ "bun", "zig" }) |field| @field(self.options, field) = try arena.dupe(u8, @field(options, field));
        if (options.running_commit) |commit| self.options.running_commit = try arena.dupe(u8, commit);
        self.git = .{ .runner = &self.runner, .allocator = arena, .abort = options.abort, .diagnostic = &self.diagnostic };
        self.builder = .{ .runner = &self.runner, .allocator = allocator, .git = self.git, .abort = options.abort, .bun = self.options.bun, .zig = self.options.zig, .timeout_ms = options.build_timeout_ms };
        return self;
    }

    pub fn prepare(self: *Pipeline, id: []const u8) !Outcome {
        if (self.started) return error.PipelineAlreadyStarted;
        self.started = true;
        return self.execute(id) catch |err| {
            self.failure = err;
            self.recordFailure(err) catch |report_err| {
                self.reporting_failure = report_err;
            };
            return err;
        };
    }

    fn execute(self: *Pipeline, id: []const u8) !Outcome {
        self.request = try codes.runTx(self.app, Read{ .pipeline = self, .id = id }, Read.claim);
        const request = self.request.?;
        const canonical_repo = try std.Io.Dir.cwd().realPathFileAlloc(self.io, request.repo, self.arena_state.allocator());
        if (overlaps(canonical_repo, self.options.worktree_path) or overlaps(canonical_repo, self.options.version_directory) or overlaps(canonical_repo, self.options.scratch_parent)) return error.OverlappingPaths;
        const flagged = try self.classified(request);
        if (flagged.len != 0 and request.decidedBy == null) {
            try self.transition("checking", "awaiting_approval", flagged);
            return .awaiting_approval;
        }
        if (request.decidedBy != null) {
            const resolved = try self.git.resolveCommit(request.repo, request.branch);
            if (!std.mem.eql(u8, resolved, request.commitSha)) return error.BranchMoved;
        }
        self.tree = try git_mod.Worktree.init(self.allocator, request.repo, self.options.worktree_path, request.commitSha);
        try self.git.addWorktree(&self.tree.?);
        try self.transition("checking", "building", null);
        self.bundle = try self.builder.build(.{ .worktree = self.tree.?.path, .commit = request.commitSha, .version_directory = self.options.version_directory, .fresh_linux_runs = self.options.fresh_linux_runs });
        try self.transition("building", "verifying", null);
        try self.verifier.verify(.{ .candidate = self.bundle.?.executable, .source_db = self.options.source_db, .scratch_parent = self.options.scratch_parent, .timeout_ms = self.options.verify_timeout_ms, .abort = self.options.abort });
        self.prepared = true;
        self.validatePrepared() catch |err| {
            self.prepared = false;
            return err;
        };
        return .{ .prepared = .{ .request = self.request.?, .bundle = self.bundle.? } };
    }

    pub fn validatePrepared(self: *Pipeline) !void {
        if (!self.prepared or self.cleaned) return error.NotPrepared;
        try codes.run(self.app, Read{ .pipeline = self, .id = self.request.?.id }, Read.validate);
        const head = try self.git.headSha(self.tree.?.path);
        if (!std.mem.eql(u8, head, self.request.?.commitSha)) return error.WorktreeCommitChanged;
        try self.git.assertCleanTree(self.tree.?.path);
        const flagged = try self.classified(self.request.?);
        if (flagged.len != 0 and self.request.?.decidedBy == null) return error.GuardApprovalRequired;
        const identity = try owned.directoryIdentity(self.io, self.bundle.?.directory);
        if (!owned.sameIdentity(identity, self.builder.owner.?.identity)) return error.BundleIdentityChanged;
        try codes.run(self.app, Read{ .pipeline = self, .id = self.request.?.id }, Read.validate);
    }

    pub fn beginSwap(self: *Pipeline) !void {
        if (self.swapping) return error.SwapAlreadyStarted;
        try self.validatePrepared();
        try self.transition("verifying", "swapping", null);
        self.swapping = true;
    }

    pub fn beginEmbeddedSwap(self: *Pipeline, pin: wire.Pin) !u64 {
        if (self.swapping) return error.SwapAlreadyStarted;
        try self.validatePrepared();
        const protection = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(protection);
        const swapping_at = try codes.runTx(self.app, EmbeddedSwap{ .pipeline = self, .pin = pin }, EmbeddedSwap.save);
        self.swapping = true;
        return swapping_at;
    }

    fn classified(self: *Pipeline, request: requests.Update) ![]const []const u8 {
        const arena = self.arena_state.allocator();
        const base = self.options.running_commit orelse return arena.dupe([]const u8, &.{unknown_base});
        if (!git_mod.isObjectId(base)) return arena.dupe([]const u8, &.{unknown_base});
        _ = self.git.resolveCommit(request.repo, base) catch |err| switch (err) {
            error.GitCommandFailed => return arena.dupe([]const u8, &.{unknown_base}),
            else => return err,
        };
        const changes = try self.git.changedFiles(request.repo, base, request.commitSha);
        var reader: Reader = .{ .pipeline = self, .request = request };
        return classify.classify(arena, changes, .{ .context = &reader, .read = Reader.read });
    }

    fn transition(self: *Pipeline, previous: []const u8, next: []const u8, flagged: ?[]const []const u8) !void {
        const protection = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(protection);
        try codes.runTx(self.app, Transition{ .pipeline = self, .previous = previous, .next = next, .flagged = flagged }, Transition.save);
    }

    fn recordFailure(self: *Pipeline, failure: anyerror) !void {
        if (self.request == null) return;
        const protection = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(protection);
        try codes.runTx(self.app, Failure{ .pipeline = self, .cause = failure }, Failure.save);
    }

    pub fn cleanup(self: *Pipeline, disposition: Cleanup) !void {
        if (self.cleaned) return;
        if (disposition == .keep_bundle and !self.prepared) return error.NotPrepared;
        const protection = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(protection);
        try self.runner.cleanup();
        try self.verifier.cleanup();
        if (self.tree) |*tree| {
            var git = self.git;
            git.abort = null;
            if (tree.state != .reserved) try git.removeWorktree(tree);
        }
        if (disposition == .discard_bundle) try self.builder.cleanup();
        self.cleaned = true;
    }

    pub fn destroy(self: *Pipeline) !void {
        if (!self.cleaned) return error.CleanupRequired;
        if (self.tree) |tree| tree.deinit(self.allocator);
        if (self.bundle) |bundle| bundle.deinit(self.allocator);
        self.builder.deinit();
        self.arena_state.deinit();
        const allocator = self.allocator;
        allocator.destroy(self);
    }
};

const Reader = struct {
    pipeline: *Pipeline,
    request: requests.Update,
    fn read(context: ?*anyopaque, path: []const u8) anyerror!?[]const u8 {
        const self: *Reader = @ptrCast(@alignCast(context.?));
        return self.pipeline.git.readNew(self.request.repo, self.request.commitSha, path);
    }
};

const Read = struct {
    pipeline: *Pipeline,
    id: []const u8,
    fn load(db: sqlite.Db, args: Read) !requests.Update {
        return (try requests.getRequest(db, args.pipeline.arena_state.allocator(), args.id)) orelse error.NotFound;
    }
    fn authority(db: sqlite.Db, self: *Pipeline) !void {
        if (!(try sessions.currentInstanceAdmin(db, self.options.actor, ids.nowMs(self.io)) orelse return error.Unauthorized)) return error.Forbidden;
    }
    fn claim(db: sqlite.Db, args: Read) !requests.Update {
        try authority(db, args.pipeline);
        const request = try load(db, args);
        if (!std.mem.eql(u8, request.status, "queued")) return error.NotQueued;
        if (!git_mod.isObjectId(request.commitSha)) return error.InvalidCommit;
        if ((request.decidedBy == null) != (request.decidedAt == null)) return error.InvalidApproval;
        try requests.setStatus(db, request.id, "checking", null, ids.nowMs(args.pipeline.io));
        return request;
    }
    fn validate(db: sqlite.Db, args: Read) !void {
        try authority(db, args.pipeline);
        const current = try load(db, args);
        try sameRequest(args.pipeline.request.?, current);
        if (!std.mem.eql(u8, current.status, if (args.pipeline.swapping) "swapping" else "verifying")) return error.RequestStateChanged;
    }
};

const Transition = struct {
    pipeline: *Pipeline,
    previous: []const u8,
    next: []const u8,
    flagged: ?[]const []const u8,
    fn save(db: sqlite.Db, args: Transition) !void {
        const self = args.pipeline;
        const request = self.request.?;
        const current = try Read.load(db, .{ .pipeline = self, .id = request.id });
        try sameRequest(request, current);
        if (!std.mem.eql(u8, current.status, args.previous)) return error.RequestStateChanged;
        try Read.authority(db, self);
        if (args.flagged) |paths| try requests.setFlagged(db, self.arena_state.allocator(), request.id, paths);
        try requests.setStatus(db, request.id, args.next, null, ids.nowMs(self.io));
    }
};

const EmbeddedSwap = struct {
    pipeline: *Pipeline,
    pin: wire.Pin,

    fn save(db: sqlite.Db, args: EmbeddedSwap) anyerror!u64 {
        const self = args.pipeline;
        const request = self.request orelse return error.NotPrepared;
        if (!std.mem.eql(u8, request.id, args.pin.id)) return error.RequestPinChanged;
        try Read.validate(db, .{ .pipeline = self, .id = request.id });
        const timestamp = ids.nowMs(self.io);
        if (timestamp <= 0 or timestamp > wire.max_integer) return error.InvalidSwappingAt;
        const swapping_at: u64 = @intCast(timestamp);
        try control_db.beginEmbeddedSwap(db, self.allocator, args.pin, swapping_at);
        return swapping_at;
    }
};

const Failure = struct {
    pipeline: *Pipeline,
    cause: anyerror,
    fn save(db: sqlite.Db, args: Failure) !void {
        const self = args.pipeline;
        const request = self.request.?;
        const current = try Read.load(db, .{ .pipeline = self, .id = request.id });
        try sameRequest(request, current);
        if (!std.mem.eql(u8, current.status, "checking") and !std.mem.eql(u8, current.status, "building") and !std.mem.eql(u8, current.status, "verifying")) return error.RequestStateChanged;
        try requests.setStatus(db, request.id, "failed", @errorName(args.cause), ids.nowMs(self.io));
        try requests.appendLog(db, self.arena_state.allocator(), request.id, @errorName(args.cause));
        if (args.cause == error.BuildCommandFailed) {
            const failed = &self.builder.failure;
            const detail = try std.fmt.allocPrint(self.arena_state.allocator(), "{s} exited with code {d}", .{ failed.step, failed.code.? });
            try requests.appendLog(db, self.arena_state.allocator(), request.id, detail);
        }
        for ([_][]const u8{ self.builder.failure.stderrText(), self.diagnostic.stderrText(), self.verifier.failure.stderrText() }) |stderr| {
            if (stderr.len == 0) continue;
            const text = try diagnosticText(self.arena_state.allocator(), stderr);
            try requests.appendLog(db, self.arena_state.allocator(), request.id, text);
        }
    }
};

fn diagnosticText(allocator: Allocator, bytes: []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    var index: usize = 0;
    while (index < bytes.len) {
        const byte = bytes[index];
        if ((byte >= 0x20 and byte < 0x7f) or byte == '\n' or byte == '\r' or byte == '\t') {
            try text.append(allocator, byte);
            index += 1;
            continue;
        }
        if (byte >= 0x80) {
            const length: usize = std.unicode.utf8ByteSequenceLength(byte) catch 0;
            if (length != 0 and length <= bytes.len - index and std.unicode.utf8ValidateSlice(bytes[index..][0..length])) {
                try text.appendSlice(allocator, bytes[index..][0..length]);
                index += length;
                continue;
            }
        }
        const digits = "0123456789abcdef";
        try text.appendSlice(allocator, &.{ '\\', 'x', digits[byte >> 4], digits[byte & 0x0f] });
        index += 1;
    }
    return text.toOwnedSlice(allocator);
}

fn sameOptional(first: ?[]const u8, second: ?[]const u8) bool {
    if (first) |value| return if (second) |other| std.mem.eql(u8, value, other) else false;
    return second == null;
}

fn sameRequest(first: requests.Update, second: requests.Update) !void {
    if (!std.mem.eql(u8, first.commitSha, second.commitSha) or !std.mem.eql(u8, first.repo, second.repo) or !std.mem.eql(u8, first.branch, second.branch)) return error.RequestPinChanged;
    if (!sameOptional(first.decidedBy, second.decidedBy) or first.decidedAt != second.decidedAt) return error.ApprovalChanged;
}

fn overlaps(first: []const u8, second: []const u8) bool {
    return within(first, second) or within(second, first);
}

fn within(parent: []const u8, child: []const u8) bool {
    return std.mem.eql(u8, parent, child) or (std.mem.startsWith(u8, child, parent) and (std.mem.eql(u8, parent, "/") or child[parent.len] == '/'));
}
