const std = @import("std");
const transport_module = @import("update_transport.zig");
const wire = @import("update_wire.zig");
const transfer = @import("../auth/home_transfer.zig");
const lock = @import("../db/lock.zig");
const sqlite = @import("../db/sqlite.zig");
const c = @import("../db/c.zig");
const boot = @import("../http/boot.zig");
const fs_identity = @import("../fs_identity.zig");
const control_db = @import("control_db.zig");
const snapshot = @import("snapshot.zig");
const swap = @import("swap.zig");
const State = @import("../app.zig").State;
extern "c" fn fsync(c_int) c_int;

pub const Action = union(enum) { none, activated: *boot.Home, retired: *boot.Home, drained, cleaned, discarded };
const Stage = enum { awaiting_binding, bound, holding, published, standby_failed, standby, activation_possible, active, terminal_proposed, accepted, cleaned, discarded };

pub const Handler = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    transport: *transport_module.Transport,
    home_path: [:0]u8,
    home_dir: std.Io.Dir,
    version: []const u8,
    commit: []const u8,
    controller: ?*transfer.Controller = null,
    stage: Stage = .awaiting_binding,
    home_lock: ?lock.HomeLock = null,
    prepared: ?boot.PreparedHome = null,
    closed: ?boot.ClosedHome = null,
    active_home: ?*boot.Home = null,
    snapshot_dir: ?std.Io.Dir = null,
    snapshot_parent: ?std.Io.Dir = null,
    snapshot_path: ?[]u8 = null,
    snapshot_file: ?std.Io.File = null,
    snapshot_identity: ?fs_identity.DirectoryIdentity = null,
    published_handoff: ?wire.Handoff = null,
    handoff_confirmed: bool = false,
    expected_child: ?wire.Participant = null,
    expected_birth_seconds: [20]u8 = undefined,
    outcome: ?wire.Outcome = null,
    launch_requested: bool = false,
    launch_role: ?wire.GatedRole = null,
    active_ready: bool = false,
    completed: bool = false,
    snapshot_device: [20]u8 = undefined,
    snapshot_inode: [20]u8 = undefined,

    pub fn create(gpa: std.mem.Allocator, io: std.Io, transport: *transport_module.Transport, home_path: []const u8, version: []const u8, commit: []const u8) !*Handler {
        if (transport.mode == .initial_previous) return error.InvalidRole;
        if (!std.fs.path.isAbsolute(home_path)) return error.InvalidPath;
        const home_dir = try std.Io.Dir.openDirAbsolute(io, home_path, .{ .follow_symlinks = false });
        errdefer home_dir.close(io);
        const canonical = try home_dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(canonical);
        if (!std.mem.eql(u8, canonical, home_path)) return error.NoncanonicalHome;
        const owned_version = try gpa.dupe(u8, version);
        errdefer gpa.free(owned_version);
        const owned_commit = try gpa.dupe(u8, commit);
        errdefer gpa.free(owned_commit);
        const handler = try gpa.create(Handler);
        handler.* = .{ .gpa = gpa, .io = io, .transport = transport, .home_path = canonical, .home_dir = home_dir, .version = owned_version, .commit = owned_commit };
        return handler;
    }

    pub fn destroy(self: *Handler) !void {
        if (self.home_lock != null or self.prepared != null or self.closed != null or self.active_home != null or self.snapshot_file != null or
            (self.stage != .awaiting_binding and self.stage != .cleaned and self.stage != .discarded)) return error.OwnershipUnresolved;
        if (self.controller) |controller| controller.deinit();
        if (self.snapshot_dir) |directory| directory.close(self.io);
        if (self.snapshot_parent) |directory| directory.close(self.io);
        if (self.snapshot_path) |path| self.gpa.free(path);
        self.home_dir.close(self.io);
        self.gpa.free(self.home_path);
        self.gpa.free(self.version);
        self.gpa.free(self.commit);
        self.gpa.destroy(self);
    }

    fn bound(self: *Handler) !*transfer.Controller {
        return self.controller orelse error.NotBound;
    }

    fn plan(self: *Handler) !*const wire.Plan {
        return (try self.bound()).frozenPlan();
    }

    fn held(self: *Handler) !*lock.HomeLock {
        if (self.closed) |*closed| {
            const resources = if (closed.resources) |*resources| resources else return error.HomeConsumed;
            return &resources.home_lock;
        }
        if (self.prepared) |*prepared| {
            const resources = if (prepared.resources) |*resources| resources else return error.HomeConsumed;
            return &resources.home_lock;
        }
        if (self.active_home) |home| return &home.home_lock;
        return if (self.home_lock) |*owner| owner else error.LockNotOwned;
    }

    fn validateDirectories(self: *Handler) !void {
        const frozen = try self.plan();
        try validateHome(self.io, self.home_path, self.home_dir, frozen.homeId);
        const parent = try self.home_dir.openDir(self.io, ".embedded-update", .{ .follow_symlinks = false });
        defer parent.close(self.io);
        const directory = try parent.openDir(self.io, self.transport.session.transaction(), .{ .follow_symlinks = false });
        defer directory.close(self.io);
        try requireDirectory(directory, frozen.snapshotDirectoryId);
        try requireDirectory(self.snapshot_dir orelse return error.NotBound, frozen.snapshotDirectoryId);
    }

    fn bind(self: *Handler, request: wire.Envelope) !void {
        if (self.stage != .awaiting_binding or request.op != .BIND) return error.InvalidState;
        try self.transport.authenticateEffect(request);
        const frozen = request.body.BIND.plan;
        try requireDirectory(self.home_dir, frozen.homeId);
        const release = if (request.body.BIND.role == .candidate) frozen.candidate else frozen.previous;
        const bin = try self.home_dir.openDir(self.io, "bin", .{ .follow_symlinks = false });
        defer bin.close(self.io);
        const directory = try bin.openDir(self.io, release.ref, .{ .follow_symlinks = false });
        defer directory.close(self.io);
        try requireDirectory(directory, release.directoryId);
        const executable = try std.process.executablePathAlloc(self.io, self.gpa);
        defer self.gpa.free(executable);
        const expected = try std.fs.path.join(self.gpa, &.{ self.home_path, "bin", release.ref, "bin", "harness" });
        defer self.gpa.free(expected);
        if (!std.mem.eql(u8, executable, expected)) return error.ReleasePathMismatch;
        const parent = try self.home_dir.openDir(self.io, ".embedded-update", .{ .follow_symlinks = false });
        errdefer parent.close(self.io);
        const transaction_dir = try parent.openDir(self.io, request.tx, .{ .follow_symlinks = false });
        errdefer transaction_dir.close(self.io);
        try requireDirectory(transaction_dir, frozen.snapshotDirectoryId);
        const rollback = try std.fs.path.join(self.gpa, &.{ self.home_path, ".embedded-update", request.tx, "rollback.db" });
        errdefer self.gpa.free(rollback);
        const controller = try transfer.Controller.create(self.gpa, self.transport, request, self.home_dir, self.version, self.commit);
        self.controller = controller;
        self.snapshot_parent = parent;
        self.snapshot_dir = transaction_dir;
        self.snapshot_path = rollback;
        self.stage = .bound;
        try self.transport.respond(request, .{ .BOUND = .{} });
    }

    pub fn received(self: *Handler, request: wire.Envelope) !Action {
        if (request.op == .BIND) {
            try self.bind(request);
            return .none;
        }
        if (wire.isResponse(request.op)) return self.response(request);
        try self.transport.authenticateEffect(request);
        const controller = try self.bound();
        if (request.op != .RETIRED) try self.validateDirectories();
        switch (request.op) {
            .LOCK_GRANTED => {
                if (self.home_lock) |*owner| {
                    if (!owner.released) return error.InvalidState;
                    self.home_lock = null;
                }
                if (self.prepared != null or self.closed != null or self.active_home != null) return error.InvalidState;
                const authorization = try controller.authorize(self.home_dir, request);
                self.home_lock = try lock.adoptVerified(self.io, self.home_dir, authorization);
                try controller.finishTransfer(self.home_dir, request);
                self.stage = .holding;
                self.handoff_confirmed = false;
                try self.transport.respond(request, .{ .ADOPTED = .{ .handoff = request.body.LOCK_GRANTED.handoff } });
            },
            .LOCK_TRANSFER => {
                if (self.transport.session.role == .coordinator) {
                    const expected = self.expected_child orelse return error.InvalidState;
                    if (!sameParticipant(expected, request.body.LOCK_TRANSFER.recipient)) return error.ParticipantMismatch;
                }
                const owner = try self.held();
                const authorization = try controller.authorize(self.home_dir, request);
                try owner.transferVerified(authorization);
                try controller.finishTransfer(self.home_dir, request);
                self.published_handoff = request.body.LOCK_TRANSFER.handoff;
                self.stage = .published;
                self.handoff_confirmed = false;
                try self.transport.respond(request, .{ .PUBLISHED = .{ .handoff = request.body.LOCK_TRANSFER.handoff } });
            },
            .LOCK_CONFIRMED => {
                try controller.confirm(self.home_dir, request);
                self.handoff_confirmed = true;
                try self.transport.respond(request, .{ .LOCK_CONFIRMED_ACK = .{} });
            },
            .OLD_REAPED => try self.takeSnapshot(request),
            .STANDBY_PREPARE => try self.prepare(request),
            .ABORT => {
                try controller.beginQuiesce(self.home_dir, request);
                if (self.prepared) |*prepared| {
                    self.closed = try prepared.closeDatabaseRetainingLock();
                    self.prepared = null;
                } else if (self.stage != .standby_failed) return error.InvalidState;
                try (try self.held()).assertDirectory(self.home_dir);
                try controller.finishQuiesce(self.home_dir, request);
                try self.transport.respond(request, .{ .QUIESCED = .{} });
            },
            .CANDIDATE_REAPED => try self.restore(request),
            .ACTIVATE => {
                try controller.beginActivation(self.home_dir, request);
                self.stage = .activation_possible;
                const prepared = if (self.prepared) |*prepared| prepared else return error.InvalidState;
                const home = try prepared.activate();
                self.prepared = null;
                self.active_home = home;
                try self.transport.respond(request, .{ .ACTIVATE_ACK = .{} });
                return .{ .activated = home };
            },
            .ACTIVE_CONFIRMED => {
                if (self.transport.session.role != .coordinator or self.stage != .published or !self.handoff_confirmed or self.expected_child == null) return error.InvalidState;
                if (!sameParticipant(self.expected_child.?, request.body.ACTIVE_CONFIRMED.child)) return error.ParticipantMismatch;
                const expected_outcome: wire.Outcome = if (self.expected_child.?.role == .candidate) .done else .rolled_back;
                if (request.body.ACTIVE_CONFIRMED.outcome != expected_outcome) return error.OutcomeMismatch;
                if (try controller.activeConfirmed(self.home_dir, request) != expected_outcome) return error.OutcomeMismatch;
                self.outcome = expected_outcome;
                try self.transport.respond(request, .{ .ACTIVE_CONFIRMED_ACK = .{} });
            },
            .COMPLETE => try self.complete(request),
            .DISCARD => {
                if (self.transport.session.role != .coordinator or self.stage != .bound or self.snapshot_file != null or self.home_lock != null or self.transport.session.child.pending != null) return error.InvalidState;
                self.stage = .discarded;
                try self.transport.respond(request, .{ .DISCARDED = .{} });
            },
            .RETIRED => {
                if (self.stage != .active or !self.active_ready or !self.completed) return error.InvalidState;
                const home = self.active_home orelse return error.InvalidState;
                try home.app.withLock(Retirement{ .handler = self, .home = home, .request = request }, Retirement.run);
                try self.transport.respond(request, .{ .RETIRED_ACK = .{} });
            },
            else => return error.InvalidState,
        }
        return .none;
    }

    pub fn written(self: *Handler, envelope: wire.Envelope) !Action {
        if (envelope.op == .DISCARDED) {
            if (self.stage != .discarded or self.transport.session.role != .coordinator) return error.InvalidState;
            try self.transport.beginDiscardDrain(envelope);
            return .discarded;
        }
        try self.transport.authenticateWritten(envelope);
        switch (envelope.op) {
            .BOUND => if (self.transport.session.role == .coordinator) {
                try self.transport.enqueueCommand(.{ .COORDINATOR_READY = .{} });
            },
            .LOCK_CONFIRMED_ACK => if (self.stage == .published and self.transport.session.role != .coordinator) {
                try self.transport.enqueueCommand(.{ .DRAINED = .{ .handoff = self.published_handoff orelse return error.InvalidState } });
            },
            .SNAPSHOT_READY => try self.launch(.candidate),
            .RESTORED => try self.launch(.previous),
            .ACTIVE_CONFIRMED_ACK => {
                try self.transport.enqueueCommand(.{ .TERMINAL_PROPOSE = .{ .outcome = self.outcome orelse return error.InvalidState } });
                self.stage = .terminal_proposed;
            },
            .ACTIVATE_ACK => self.stage = .active,
            .RETIRED_ACK => {
                if (self.stage != .active or self.transport.session.transaction().len != 0) return error.InvalidState;
                const home = self.active_home orelse return error.InvalidState;
                self.active_home = null;
                self.stage = .cleaned;
                return .{ .retired = home };
            },
            else => {},
        }
        return .none;
    }

    fn response(self: *Handler, envelope: wire.Envelope) !Action {
        try self.transport.authenticateResponse(envelope);
        switch (envelope.op) {
            .SPAWNED => {
                if (!self.launch_requested or self.expected_child != null) return error.InvalidState;
                const expected_role: wire.Role = if (self.launch_role == .candidate) .candidate else if (self.launch_role == .previous) .previous else return error.InvalidState;
                if (envelope.body.SPAWNED.child.role != expected_role or envelope.body.SPAWNED.child.generation == self.transport.session.generation) return error.ParticipantMismatch;
                var participant = envelope.body.SPAWNED.child;
                if (participant.birthSeconds.len > self.expected_birth_seconds.len) return error.ParticipantMismatch;
                @memcpy(self.expected_birth_seconds[0..participant.birthSeconds.len], participant.birthSeconds);
                participant.birthSeconds = self.expected_birth_seconds[0..participant.birthSeconds.len];
                self.expected_child = participant;
            },
            .TERMINAL_ACCEPTED => {
                if (self.stage != .terminal_proposed) return error.InvalidState;
                self.stage = .accepted;
                try self.cleanupSnapshot();
                try self.transport.enqueueCommand(.{ .CLEANED = .{} });
            },
            .CLEANED_ACK => {
                if (self.stage != .accepted) return error.InvalidState;
                self.stage = .cleaned;
                if (self.home_lock) |owner| if (!owner.released) return error.OwnershipUnresolved;
                self.home_lock = null;
                return .cleaned;
            },
            .DRAINED_ACK => {
                if (self.stage != .published or self.transport.session.role == .coordinator) return error.InvalidState;
                if (self.closed) |*closed| {
                    if (closed.resources) |resources| if (!resources.home_lock.released) return error.OwnershipUnresolved;
                    closed.close();
                    self.closed = null;
                }
                if (self.home_lock) |owner| if (!owner.released) return error.OwnershipUnresolved;
                self.home_lock = null;
                self.stage = .cleaned;
                return .drained;
            },
            .ACTIVE_READY_ACK => {
                if (self.stage != .active) return error.InvalidState;
                self.active_ready = true;
            },
            .HELLO_ACK, .UPDATE_CAPABILITIES_ACK, .COORDINATOR_READY_ACK => {},
            else => return error.InvalidState,
        }
        return .none;
    }

    fn launch(self: *Handler, role: wire.GatedRole) !void {
        if (self.transport.session.role != .coordinator or (role == .candidate and self.launch_requested)) return error.InvalidState;
        if (role == .previous) self.expected_child = null;
        self.launch_requested = true;
        self.launch_role = role;
        try self.transport.enqueueCommand(.{ .LAUNCH = .{ .role = role } });
    }

    fn takeSnapshot(self: *Handler, request: wire.Envelope) !void {
        const controller = try self.bound();
        try controller.beginSnapshot(self.home_dir, request);
        const owner = try self.held();
        try owner.assertDirectory(self.home_dir);
        const frozen = try self.plan();
        const live_path = try std.fs.path.join(self.gpa, &.{ self.home_path, "harness.db" });
        defer self.gpa.free(live_path);
        const db = try sqlite.Db.openExisting(self.gpa, live_path);
        var database_open = true;
        defer if (database_open) db.close();
        try validateDatabase(db, self.gpa, frozen.*, request.body.OLD_REAPED.swappingAt);
        const schema = try db.userVersion();
        const live_rows = try controlRowsDigest(db);
        try db.closeChecked();
        database_open = false;
        try snapshot.copy(self.gpa, self.io, live_path, self.snapshot_path orelse return error.NotBound);
        self.snapshot_file = try self.snapshot_dir.?.openFile(self.io, "rollback.db", .{ .allow_directory = false, .follow_symlinks = false });
        try self.snapshot_file.?.sync(self.io);
        try syncDirectory(self.io, self.snapshot_dir.?);
        const stat = try self.snapshot_file.?.stat(self.io);
        if (stat.kind != .file) return error.InvalidSnapshot;
        self.snapshot_identity = try fileIdentity(self.snapshot_file.?);
        const copied = try sqlite.Db.openReadOnly(self.gpa, self.snapshot_path.?);
        var copy_open = true;
        defer if (copy_open) copied.close();
        try control_db.requirePin(copied, self.gpa, frozen.pin, "swapping", request.body.OLD_REAPED.swappingAt);
        if (try copied.userVersion() != schema or !std.mem.eql(u8, &live_rows, &try controlRowsDigest(copied))) return error.SnapshotContentsMismatch;
        try copied.closeChecked();
        copy_open = false;
        try self.requireSnapshot();
        try owner.assertDirectory(self.home_dir);
        try self.validateDirectories();
        try controller.finishSnapshot(self.home_dir, request);
        const identity = self.snapshot_identity.?;
        try self.transport.respond(request, .{ .SNAPSHOT_READY = .{
            .snapshotId = .{ .device = try std.fmt.bufPrint(&self.snapshot_device, "{d}", .{identity.device}), .inode = try std.fmt.bufPrint(&self.snapshot_inode, "{d}", .{identity.inode}) },
            .schemaVersion = std.math.cast(u64, schema) orelse return error.InvalidSchema,
            .updateRequestsABI = 1,
        } });
    }

    fn prepare(self: *Handler, request: wire.Envelope) !void {
        const controller = try self.bound();
        try controller.beginStandby(self.home_dir, request);
        const owner = try self.held();
        try owner.assertDirectory(self.home_dir);
        const frozen = try self.plan();
        const live_path = try std.fs.path.join(self.gpa, &.{ self.home_path, "harness.db" });
        defer self.gpa.free(live_path);
        const before_db = try sqlite.Db.openExisting(self.gpa, live_path);
        var before_open = true;
        defer if (before_open) before_db.close();
        validateDatabase(before_db, self.gpa, frozen.*, request.body.STANDBY_PREPARE.swappingAt) catch |err| {
            try before_db.closeChecked();
            before_open = false;
            self.stage = .standby_failed;
            try self.transport.respond(request, .{ .STANDBY_FAILED = .{ .reason = if (err == error.InstanceMismatch) .instance else .control_abi } });
            return;
        };
        const before_rows = controlRowsDigest(before_db) catch {
            try before_db.closeChecked();
            before_open = false;
            self.stage = .standby_failed;
            try self.transport.respond(request, .{ .STANDBY_FAILED = .{ .reason = .control_abi } });
            return;
        };
        try before_db.closeChecked();
        before_open = false;
        const prepared = boot.PreparedHome.openWithHeld(self.gpa, self.io, self.home_path, owner) catch |err| {
            self.stage = .standby_failed;
            try owner.assertDirectory(self.home_dir);
            try self.transport.respond(request, .{ .STANDBY_FAILED = .{ .reason = if (err == error.OutOfMemory) .resources else .migration } });
            return;
        };
        self.prepared = prepared;
        self.home_lock = null;
        const resources = &self.prepared.?.resources.?;
        validateMigration(resources.db, self.gpa, frozen.*, request.body.STANDBY_PREPARE.swappingAt, before_rows) catch |err| {
            self.stage = .standby_failed;
            try self.transport.respond(request, .{ .STANDBY_FAILED = .{ .reason = if (err == error.InstanceMismatch) .instance else .control_abi } });
            return;
        };
        try controller.finishStandby(self.home_dir, request);
        self.stage = .standby;
        try self.transport.respond(request, .{ .STANDBY_READY = .{
            .instanceId = frozen.instanceId,
            .version = self.version,
            .commit = self.commit,
            .schemaVersion = std.math.cast(u64, resources.schema_version) orelse return error.InvalidSchema,
            .updateRequestsABI = 1,
        } });
    }

    fn restore(self: *Handler, request: wire.Envelope) !void {
        const controller = try self.bound();
        try controller.beginRestore(self.home_dir, request);
        try self.requireSnapshot();
        const frozen = try self.plan();
        try swap.restorePinnedSnapshotWithHeld(self.gpa, self.io, self.home_path, self.transport.session.transaction(), try self.held(), frozen.pin, try controller.acceptedSwappingAt());
        const path = try std.fs.path.join(self.gpa, &.{ self.home_path, "harness.db" });
        defer self.gpa.free(path);
        const db = try sqlite.Db.openExisting(self.gpa, path);
        defer db.close();
        try validateDatabase(db, self.gpa, frozen.*, try controller.acceptedSwappingAt());
        const schema = try db.userVersion();
        try controller.finishRestore(self.home_dir, request);
        try self.transport.respond(request, .{ .RESTORED = .{ .schemaVersion = std.math.cast(u64, schema) orelse return error.InvalidSchema, .updateRequestsABI = 1 } });
    }

    fn requireSnapshot(self: *Handler) !void {
        try self.validateDirectories();
        const retained = self.snapshot_file orelse return error.MissingSnapshot;
        const expected = self.snapshot_identity orelse return error.MissingSnapshot;
        if (!std.meta.eql(expected, try fileIdentity(retained))) return error.SnapshotIdentityMismatch;
        const linked = try self.snapshot_dir.?.openFile(self.io, "rollback.db", .{ .follow_symlinks = false });
        defer linked.close(self.io);
        if (!std.meta.eql(expected, try fileIdentity(linked))) return error.SnapshotIdentityMismatch;
    }

    fn cleanupSnapshot(self: *Handler) !void {
        try self.requireSnapshot();
        const directory = self.snapshot_dir.?;
        try directory.renamePreserve("rollback.db", directory, ".rollback-retiring", self.io);
        const retiring = try directory.openFile(self.io, ".rollback-retiring", .{ .follow_symlinks = false });
        defer retiring.close(self.io);
        if (!std.meta.eql(self.snapshot_identity.?, try fileIdentity(retiring))) {
            try directory.renamePreserve(".rollback-retiring", directory, "rollback.db", self.io);
            return error.SnapshotIdentityMismatch;
        }
        try directory.deleteFile(self.io, ".rollback-retiring");
        try syncDirectory(self.io, directory);
        self.snapshot_file.?.close(self.io);
        self.snapshot_file = null;
    }

    fn complete(self: *Handler, request: wire.Envelope) !void {
        if (self.stage != .active or !self.active_ready or self.completed) return error.InvalidState;
        const home = self.active_home orelse return error.InvalidState;
        const controller = try self.bound();
        const frozen = try self.plan();
        const timestamp = try controller.acceptedSwappingAt();
        if (request.body.COMPLETE.swappingAt != timestamp) return error.PinChanged;
        const expected_outcome: wire.Outcome = if (self.transport.session.role == .candidate) .done else .rolled_back;
        if (request.body.COMPLETE.outcome != expected_outcome) return error.OutcomeMismatch;
        try home.app.withLock(Completion{ .handler = self, .home = home, .request = request, .completion = request.body.COMPLETE, .pin = frozen.pin }, Completion.run);
        self.completed = true;
        try self.transport.respond(request, .{ .COMPLETE_ACK = request.body.COMPLETE });
    }
};

const Retirement = struct {
    handler: *Handler,
    home: *boot.Home,
    request: wire.Envelope,

    fn run(self: Retirement, state: *State) !void {
        if (state.db != self.home.db.handle) return error.DatabaseUnavailable;
        try self.handler.transport.authenticateEffect(self.request);
        const frozen = try self.handler.plan();
        const outcome: wire.Outcome = switch (self.handler.transport.session.role) {
            .candidate => .done,
            .previous => .rolled_back,
            else => return error.InvalidRole,
        };
        try validateRetirementResources(self.handler.io, self.handler.gpa, self.handler.home_path, self.handler.home_dir, self.handler.snapshot_dir orelse return error.NotBound, &self.home.home_lock, self.home.db, frozen.*, try (try self.handler.bound()).acceptedSwappingAt(), outcome);
    }
};

fn validateHome(io: std.Io, path: []const u8, directory: std.Io.Dir, expected: wire.FsID) !void {
    try requireDirectory(directory, expected);
    const linked = try std.Io.Dir.openDirAbsolute(io, path, .{ .follow_symlinks = false });
    defer linked.close(io);
    try requireDirectory(linked, expected);
}

fn validateRetirementResources(io: std.Io, gpa: std.mem.Allocator, home_path: []const u8, home_dir: std.Io.Dir, snapshot_dir: std.Io.Dir, owner: *lock.HomeLock, db: sqlite.Db, frozen: wire.Plan, swapping_at: u64, outcome: wire.Outcome) !void {
    try validateHome(io, home_path, home_dir, frozen.homeId);
    try owner.assertDirectory(home_dir);
    try requireDirectory(snapshot_dir, frozen.snapshotDirectoryId);
    if (db.inTransaction()) return error.UnexpectedTransaction;
    try db.exec("BEGIN");
    errdefer db.rollback() catch {};
    try control_db.requirePin(db, gpa, frozen.pin, @tagName(outcome), swapping_at);
    try db.commit();
}

const Completion = struct {
    handler: *Handler,
    home: *boot.Home,
    request: wire.Envelope,
    completion: wire.Complete,
    pin: wire.Pin,
    fn run(self: Completion, state: *State) !void {
        if (state.db != self.home.db.handle) return error.DatabaseUnavailable;
        try self.handler.transport.authenticateEffect(self.request);
        try self.handler.validateDirectories();
        try self.home.home_lock.assertDirectory(self.handler.home_dir);
        try control_db.requirePin(self.home.db, self.handler.gpa, self.completion.pin, "swapping", self.completion.swappingAt);
        try control_db.requirePin(self.home.db, self.handler.gpa, self.pin, "swapping", self.completion.swappingAt);
        const synchronous = try self.home.db.synchronousLevel();
        if (synchronous < 2) try self.home.db.exec("PRAGMA synchronous = FULL");
        try control_db.commitTerminal(self.home.db, self.handler.gpa, self.pin, self.completion.swappingAt, self.completion.outcome);
        if (synchronous == 0) try self.home.db.exec("PRAGMA synchronous = OFF") else if (synchronous == 1) try self.home.db.exec("PRAGMA synchronous = NORMAL");
    }
};

fn requireDirectory(directory: std.Io.Dir, expected: wire.FsID) !void {
    const actual = try fs_identity.descriptorIdentity(directory);
    if (actual.device != try std.fmt.parseInt(u64, expected.device, 10) or actual.inode != try std.fmt.parseInt(u64, expected.inode, 10)) return error.DirectoryIdentityMismatch;
}

fn fileIdentity(file: std.Io.File) !fs_identity.DirectoryIdentity {
    return fs_identity.fileIdentity(file) catch return error.FileIdentityUnavailable;
}

pub fn validateDatabase(db: sqlite.Db, gpa: std.mem.Allocator, plan: wire.Plan, swapping_at: u64) !void {
    try control_db.requirePin(db, gpa, plan.pin, "swapping", swapping_at);
    try control_db.probeABI(db, gpa, plan.pin, swapping_at);
    const instance = try db.prepare("SELECT id FROM instance");
    defer instance.finalize();
    if (!try instance.step()) return error.InstanceMismatch;
    const actual = try instance.text(0) orelse return error.InstanceMismatch;
    if (!std.mem.eql(u8, actual, plan.instanceId) or try instance.step()) return error.InstanceMismatch;
}

fn syncDirectory(io: std.Io, directory: std.Io.Dir) !void {
    const expected = try fs_identity.descriptorIdentity(directory);
    const readable = try directory.openDir(io, ".", .{ .follow_symlinks = false, .iterate = true });
    defer readable.close(io);
    if (!std.meta.eql(expected, try fs_identity.descriptorIdentity(readable))) return error.DirectoryIdentityMismatch;
    if (fsync(readable.handle) != 0) return error.DirectorySyncFailed;
}

fn sameParticipant(first: wire.Participant, second: wire.Participant) bool {
    return first.role == second.role and first.generation == second.generation and first.pid == second.pid and first.uid == second.uid and
        std.mem.eql(u32, &first.auditToken, &second.auditToken) and std.mem.eql(u8, first.birthSeconds, second.birthSeconds) and first.birthMicroseconds == second.birthMicroseconds;
}

pub fn controlRowsDigest(db: sqlite.Db) ![32]u8 {
    const query = try db.prepare("SELECT id,repo,branch,commit_sha,status,reason,flagged_paths,created_by,created_at,decided_by,decided_at,swapping_at,log FROM main.update_requests ORDER BY CAST(id AS BLOB)");
    defer query.finalize();
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    while (try query.step()) {
        hash.update(&.{0xff});
        for (0..13) |column| {
            const index: c_int = @intCast(column);
            const kind = c.sqlite3_column_type(query.handle, index);
            hash.update(&.{@intCast(kind)});
            switch (kind) {
                1 => digestInteger(&hash, @bitCast(query.int(index))),
                2 => digestInteger(&hash, @bitCast(query.real(index))),
                3, 4 => {
                    const bytes = (if (kind == 3) try query.text(index) else try query.blob(index)) orelse return error.IncompatibleControlABI;
                    digestInteger(&hash, bytes.len);
                    hash.update(bytes);
                },
                5 => {},
                else => return error.IncompatibleControlABI,
            }
        }
    }
    return hash.finalResult();
}

fn digestInteger(hash: *std.crypto.hash.sha2.Sha256, number: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, number, .big);
    hash.update(&bytes);
}

pub fn validateMigration(db: sqlite.Db, gpa: std.mem.Allocator, frozen: wire.Plan, swapping_at: u64, before: [32]u8) !void {
    try validateDatabase(db, gpa, frozen, swapping_at);
    if (!std.mem.eql(u8, &before, &try controlRowsDigest(db))) return error.ControlRowsChanged;
}

test "embedded role effects: retirement retains frozen resources after transaction cleanup" {
    const testing = std.testing;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const path = try directory.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(path);
    try directory.dir.createDir(testing.io, ".embedded-update", .fromMode(0o700));
    const parent = try directory.dir.openDir(testing.io, ".embedded-update", .{ .follow_symlinks = false });
    defer parent.close(testing.io);
    try parent.createDir(testing.io, "transaction", .fromMode(0o700));
    const retained = try parent.openDir(testing.io, "transaction", .{ .follow_symlinks = false });
    defer retained.close(testing.io);
    const home_id = try fs_identity.descriptorIdentity(directory.dir);
    const snapshot_id = try fs_identity.descriptorIdentity(retained);
    var home_device: [20]u8 = undefined;
    var home_inode: [20]u8 = undefined;
    var snapshot_device: [20]u8 = undefined;
    var snapshot_inode: [20]u8 = undefined;
    const pin: wire.Pin = .{ .id = "update", .repo = "/repo", .branch = "main", .commitSha = "0123456789012345678901234567890123456789", .createdBy = "admin", .createdAt = 100, .decidedBy = null, .decidedAt = null, .flaggedPathsJson = "[]" };
    const release: wire.Release = .{ .ref = "release", .version = "1", .commit = pin.commitSha, .directoryId = .{ .device = "1", .inode = "2" } };
    const frozen: wire.Plan = .{ .pin = pin, .previous = release, .candidate = release, .homeId = .{ .device = try std.fmt.bufPrint(&home_device, "{d}", .{home_id.device}), .inode = try std.fmt.bufPrint(&home_inode, "{d}", .{home_id.inode}) }, .snapshotDirectoryId = .{ .device = try std.fmt.bufPrint(&snapshot_device, "{d}", .{snapshot_id.device}), .inode = try std.fmt.bufPrint(&snapshot_inode, "{d}", .{snapshot_id.inode}) }, .instanceId = "11111111-1111-4111-8111-111111111111", .port = 1, .updateRequestsABI = 1 };
    const database_path = try std.fs.path.join(testing.allocator, &.{ path, "harness.db" });
    defer testing.allocator.free(database_path);
    const db = try sqlite.Db.open(testing.allocator, database_path);
    defer db.close();
    try db.exec("CREATE TABLE update_requests (id TEXT PRIMARY KEY, repo TEXT NOT NULL, branch TEXT NOT NULL, commit_sha TEXT NOT NULL, status TEXT NOT NULL CHECK (status IN ('queued','awaiting_approval','checking','building','verifying','swapping','done','rolled_back','failed','denied')), reason TEXT, flagged_paths TEXT NOT NULL DEFAULT '[]', created_by TEXT NOT NULL, created_at INTEGER NOT NULL, decided_by TEXT, decided_at INTEGER, swapping_at INTEGER, log TEXT NOT NULL DEFAULT '') STRICT; INSERT INTO update_requests VALUES('update','/repo','main','0123456789012345678901234567890123456789','swapping',NULL,'[]','admin',100,NULL,NULL,300,''); PRAGMA synchronous=FULL");
    var occupied: lock.Held = .{};
    var owner = try lock.acquire(testing.io, directory.dir, &occupied);
    defer owner.release();
    const receipt = try retained.createFile(testing.io, "receipt", .{});
    receipt.close(testing.io);
    try retained.deleteFile(testing.io, "receipt");
    try syncDirectory(testing.io, retained);
    try parent.deleteDir(testing.io, "transaction");
    try syncDirectory(testing.io, parent);
    try syncDirectory(testing.io, directory.dir);
    try testing.expectError(error.FileNotFound, parent.openDir(testing.io, "transaction", .{ .follow_symlinks = false }));
    try requireDirectory(retained, frozen.snapshotDirectoryId);
    inline for (.{ wire.Outcome.done, wire.Outcome.rolled_back }) |outcome| {
        try db.exec("UPDATE update_requests SET status='swapping'");
        try control_db.commitTerminal(db, testing.allocator, pin, 300, outcome);
        const before = try controlRowsDigest(db);
        try validateRetirementResources(testing.io, testing.allocator, path, directory.dir, retained, &owner, db, frozen, 300, outcome);
        try testing.expect(!db.inTransaction());
        try testing.expectError(error.PinChanged, validateRetirementResources(testing.io, testing.allocator, path, directory.dir, retained, &owner, db, frozen, 301, outcome));
        const wrong: wire.Outcome = if (outcome == .done) .rolled_back else .done;
        try testing.expectError(error.PinChanged, validateRetirementResources(testing.io, testing.allocator, path, directory.dir, retained, &owner, db, frozen, 300, wrong));
        var changed = frozen;
        changed.pin.branch = "changed";
        try testing.expectError(error.PinChanged, validateRetirementResources(testing.io, testing.allocator, path, directory.dir, retained, &owner, db, changed, 300, outcome));
        changed = frozen;
        changed.homeId.inode = "0";
        try testing.expectError(error.DirectoryIdentityMismatch, validateRetirementResources(testing.io, testing.allocator, path, directory.dir, retained, &owner, db, changed, 300, outcome));
        try testing.expectError(error.DirectoryIdentityMismatch, validateRetirementResources(testing.io, testing.allocator, path, directory.dir, directory.dir, &owner, db, frozen, 300, outcome));
        var other = testing.tmpDir(.{});
        defer other.cleanup();
        const other_path = try other.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(other_path);
        try testing.expectError(error.DirectoryIdentityMismatch, validateRetirementResources(testing.io, testing.allocator, other_path, directory.dir, retained, &owner, db, frozen, 300, outcome));
        var other_occupied: lock.Held = .{};
        var other_owner = try lock.acquire(testing.io, other.dir, &other_occupied);
        defer other_owner.release();
        try testing.expectError(error.HomeIdentityMismatch, validateRetirementResources(testing.io, testing.allocator, path, directory.dir, retained, &other_owner, db, frozen, 300, outcome));
        try testing.expect(!db.inTransaction());
        try testing.expectEqual(before, try controlRowsDigest(db));
        try owner.assertDirectory(directory.dir);
        try testing.expectError(error.AlreadyLocked, lock.acquire(testing.io, directory.dir, &occupied));
    }
}
