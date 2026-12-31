const std = @import("std");
const boot = @import("../http/boot.zig");
const codes = @import("../auth/codes.zig");
const requests = @import("requests.zig");
const State = @import("../app.zig").State;
const sqlite = @import("../db/sqlite.zig");
const fs_identity = @import("../fs_identity.zig");
const transfer = @import("../auth/home_transfer.zig");
const pipeline = @import("pipeline.zig");
const request_run = @import("request_run.zig");
const control_db = @import("control_db.zig");
const owned = @import("owned_directory.zig");
const transport_module = @import("update_transport.zig");
const wire = transport_module.wire;

pub const Action = enum { none, rejected, quiesce, drained };
const Stage = enum { idle, preparing, prepare_possible, bound, cancel_possible, rejection_possible, swap_possible, commit_possible, committed, quiescing, quiesced, publishing, published, draining, cleaned };

pub const Handler = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    home: ?*boot.Home,
    transport: *transport_module.Transport,
    mailbox: *request_run.Mailbox,
    home_path: [:0]u8,
    home_dir: std.Io.Dir,
    version: []const u8,
    commit: []const u8,
    port: u16,
    arena_state: std.heap.ArenaAllocator,
    owner: ?*pipeline.Pipeline = null,
    pin: ?wire.Pin = null,
    candidate_ref: ?[]const u8 = null,
    controller: ?*transfer.Controller = null,
    closed: ?boot.ClosedHome = null,
    stage: Stage = .idle,
    precommit_failure: ?anyerror = null,

    pub fn create(gpa: std.mem.Allocator, io: std.Io, home: *boot.Home, transport: *transport_module.Transport, mailbox: *request_run.Mailbox, home_path: []const u8, version: []const u8, commit: []const u8, port: u16) !*Handler {
        if (transport.mode != .initial_previous or transport.session.role != .previous) return error.InvalidRole;
        if (port == 0) return error.InvalidPort;
        if (!std.fs.path.isAbsolute(home_path)) return error.InvalidPath;
        const home_dir = try std.Io.Dir.openDirAbsolute(io, home_path, .{ .follow_symlinks = false });
        errdefer home_dir.close(io);
        const canonical = try home_dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(canonical);
        if (!std.mem.eql(u8, canonical, home_path)) return error.NoncanonicalHome;
        try home.home_lock.assertDirectory(home_dir);
        const local_version = try gpa.dupe(u8, version);
        errdefer gpa.free(local_version);
        const local_commit = try gpa.dupe(u8, commit);
        errdefer gpa.free(local_commit);
        const handler = try gpa.create(Handler);
        handler.* = .{ .gpa = gpa, .io = io, .home = home, .transport = transport, .mailbox = mailbox, .home_path = canonical, .home_dir = home_dir, .version = local_version, .commit = local_commit, .port = port, .arena_state = .init(gpa) };
        return handler;
    }

    pub fn destroy(self: *Handler) !void {
        if (self.owner != null or self.closed != null or (self.stage != .idle and self.stage != .cleaned)) return error.OwnershipUnresolved;
        if (self.controller) |controller| controller.deinit();
        self.arena_state.deinit();
        self.home_dir.close(self.io);
        self.gpa.free(self.home_path);
        self.gpa.free(self.version);
        self.gpa.free(self.commit);
        self.gpa.destroy(self);
    }

    pub fn tick(self: *Handler) !Action {
        if (self.stage != .idle) return .none;
        const owner = self.mailbox.take(self.io) orelse return .none;
        self.owner = owner;
        self.stage = .preparing;
        const home = self.home orelse return error.HomeConsumed;
        if (owner.app != &home.app) return error.InvalidOwner;
        try home.home_lock.assertDirectory(self.home_dir);
        try owner.validatePrepared();
        const pin = try home.app.withLock(self, Read.prepared);
        self.pin = pin;
        const candidate_ref = try self.candidateReference(owner);
        self.candidate_ref = candidate_ref;
        self.stage = .prepare_possible;
        try self.transport.enqueueCommand(.{ .PREPARE = .{ .pin = pin, .candidateRef = candidate_ref } });
        return .none;
    }

    fn candidateReference(self: *Handler, owner: *pipeline.Pipeline) ![]const u8 {
        const arena = self.arena_state.allocator();
        const bundle = owner.bundle orelse return error.NotPrepared;
        const builder_owner = owner.builder.owner orelse return error.BundleNotOwned;
        if (builder_owner.removed) return error.BundleNotOwned;
        const canonical = try std.Io.Dir.cwd().realPathFileAlloc(self.io, bundle.directory, arena);
        if (!std.mem.eql(u8, canonical, bundle.directory)) return error.ReleasePathMismatch;
        const reference = std.fs.path.basename(canonical);
        const expected = try std.fs.path.join(arena, &.{ self.home_path, "bin", reference });
        if (!std.mem.eql(u8, canonical, expected)) return error.ReleasePathMismatch;
        const bin = try self.home_dir.openDir(self.io, "bin", .{ .follow_symlinks = false });
        defer bin.close(self.io);
        const directory = try bin.openDir(self.io, reference, .{ .follow_symlinks = false });
        defer directory.close(self.io);
        const actual = try fs_identity.descriptorIdentity(directory);
        if (!owned.sameIdentity(actual, builder_owner.identity) or !owned.sameIdentity(actual, try fs_identity.descriptorIdentity(builder_owner.directory))) return error.BundleIdentityChanged;
        if (!std.mem.eql(u8, owner.options.version_directory, canonical) or !std.mem.eql(u8, owner.builder.owned_directory orelse return error.BundleNotOwned, canonical)) return error.ReleasePathMismatch;
        const executable = try std.fs.path.join(arena, &.{ canonical, "bin", "harness" });
        if (!std.mem.eql(u8, executable, bundle.executable)) return error.ReleasePathMismatch;
        return reference;
    }

    fn validatePlan(self: *Handler, plan: wire.Plan) !void {
        const home = self.home orelse return error.HomeConsumed;
        const owner = self.owner orelse return error.NotPrepared;
        const frozen_pin = self.pin orelse return error.NotPrepared;
        if (!samePin(frozen_pin, plan.pin)) return error.PinChanged;
        if (plan.port != self.port or !std.mem.eql(u8, plan.instanceId, &home.health.instance_id) or plan.updateRequestsABI != 1) return error.HomeIdentityMismatch;
        try requireDirectory(self.home_dir, plan.homeId);
        const linked = try std.Io.Dir.openDirAbsolute(self.io, self.home_path, .{ .follow_symlinks = false });
        defer linked.close(self.io);
        try requireDirectory(linked, plan.homeId);
        if (!std.mem.eql(u8, plan.previous.version, self.version) or !std.mem.eql(u8, plan.previous.commit, self.commit)) return error.ReleaseMismatch;
        if (!std.mem.eql(u8, plan.candidate.ref, self.candidate_ref orelse return error.NotPrepared) or !std.mem.eql(u8, plan.candidate.version, owner.bundle.?.version) or !std.mem.eql(u8, plan.candidate.commit, frozen_pin.commitSha)) return error.ReleaseMismatch;
        const bin = try self.home_dir.openDir(self.io, "bin", .{ .follow_symlinks = false });
        defer bin.close(self.io);
        inline for (.{ "previous", "candidate" }) |field| {
            const release = @field(plan, field);
            const directory = try bin.openDir(self.io, release.ref, .{ .follow_symlinks = false });
            defer directory.close(self.io);
            try requireDirectory(directory, release.directoryId);
        }
        const expected_executable = try std.fs.path.join(self.arena_state.allocator(), &.{ self.home_path, "bin", plan.previous.ref, "bin", "harness" });
        const executable = try std.process.executablePathAlloc(self.io, self.gpa);
        defer self.gpa.free(executable);
        if (!std.mem.eql(u8, executable, expected_executable)) return error.ReleasePathMismatch;
        const candidate_ref = try self.candidateReference(owner);
        if (!std.mem.eql(u8, candidate_ref, plan.candidate.ref)) return error.ReleasePathMismatch;
        const parent = try self.home_dir.openDir(self.io, ".embedded-update", .{ .follow_symlinks = false });
        defer parent.close(self.io);
        const snapshot = try parent.openDir(self.io, self.transport.session.transaction(), .{ .follow_symlinks = false });
        defer snapshot.close(self.io);
        try requireDirectory(snapshot, plan.snapshotDirectoryId);
        try home.home_lock.assertDirectory(self.home_dir);
    }

    pub fn received(self: *Handler, request: wire.Envelope) !Action {
        if (wire.isResponse(request.op)) return self.response(request);
        try self.transport.authenticateEffect(request);
        const controller = self.controller orelse return error.NotBound;
        switch (request.op) {
            .QUIESCE => {
                if (self.stage != .committed) return error.InvalidState;
                try controller.beginQuiesce(self.home_dir, request);
                self.stage = .quiescing;
                const owner = self.owner orelse return error.NotPrepared;
                try owner.cleanup(.keep_bundle);
                try self.mailbox.complete(self.io, owner);
                self.owner = null;
                self.home = null;
                return .quiesce;
            },
            .LOCK_TRANSFER => {
                if (self.stage != .quiesced or request.body.LOCK_TRANSFER.handoff != .previous_to_coordinator) return error.InvalidState;
                const closed = if (self.closed) |*closed| closed else return error.HomeConsumed;
                const held = try closed.homeLock();
                try held.assertDirectory(self.home_dir);
                const authorization = try controller.authorize(self.home_dir, request);
                self.stage = .publishing;
                try held.transferVerified(authorization);
                try controller.finishTransfer(self.home_dir, request);
                self.stage = .published;
                try self.transport.respond(request, .{ .PUBLISHED = .{ .handoff = .previous_to_coordinator } });
            },
            .LOCK_CONFIRMED => {
                if (self.stage != .published or request.body.LOCK_CONFIRMED.handoff != .previous_to_coordinator) return error.InvalidState;
                try controller.confirm(self.home_dir, request);
                try self.transport.respond(request, .{ .LOCK_CONFIRMED_ACK = .{} });
            },
            else => return error.InvalidState,
        }
        return .none;
    }

    pub fn quiesced(self: *Handler, closed: *boot.ClosedHome, original_request: wire.Envelope) !void {
        if (self.stage != .quiescing or self.closed != null or self.owner != null or self.home != null or original_request.op != .QUIESCE) return error.InvalidState;
        try self.transport.authenticateEffect(original_request);
        try (try closed.homeLock()).assertDirectory(self.home_dir);
        self.closed = closed.*;
        closed.resources = null;
        self.stage = .quiesced;
        try self.controller.?.finishQuiesce(self.home_dir, original_request);
        try self.transport.respond(original_request, .{ .QUIESCED = .{} });
    }

    pub fn written(self: *Handler, envelope: wire.Envelope) !Action {
        try self.transport.authenticateWritten(envelope);
        if (envelope.op == .LOCK_CONFIRMED_ACK) {
            if (self.stage != .published) return error.InvalidState;
            self.stage = .draining;
            try self.transport.enqueueCommand(.{ .DRAINED = .{ .handoff = .previous_to_coordinator } });
        }
        return .none;
    }

    fn reject(self: *Handler, reason: []const u8) !Action {
        if (self.stage != .prepare_possible and self.stage != .cancel_possible) return error.InvalidState;
        const owner = self.owner orelse return error.NotPrepared;
        if (owner.swapping) return error.OwnershipUnresolved;
        const home = self.home orelse return error.HomeConsumed;
        const pin = self.pin orelse return error.NotPrepared;
        self.stage = .rejection_possible;
        try codes.runTx(&home.app, PrecommitFailure{ .gpa = self.gpa, .pin = pin, .reason = reason }, PrecommitFailure.save);
        try owner.cleanup(.discard_bundle);
        try self.mailbox.complete(self.io, owner);
        self.owner = null;
        self.stage = .cleaned;
        return .rejected;
    }

    fn reserve(self: *Handler, envelope: wire.Envelope, plan: wire.Plan) !void {
        try self.validatePlan(plan);
        self.controller = try transfer.Controller.create(self.gpa, self.transport, envelope, self.home_dir, self.version, self.commit);
        self.stage = .bound;
        const owner = self.owner orelse return error.NotPrepared;
        try owner.validatePrepared();
        try self.validatePlan(self.controller.?.frozenPlan().*);
        const home = self.home orelse return error.HomeConsumed;
        const current_pin = try home.app.withLock(self, Read.prepared);
        if (!samePin(current_pin, self.pin.?)) return error.PinChanged;
        self.stage = .swap_possible;
        const swapping_at = try owner.beginEmbeddedSwap(self.pin.?);
        self.stage = .commit_possible;
        try self.controller.?.commit(self.home_dir, swapping_at);
    }

    fn response(self: *Handler, envelope: wire.Envelope) !Action {
        try self.transport.authenticateResponse(envelope);
        switch (envelope.op) {
            .PREPARED => {
                if (self.stage != .prepare_possible) return error.InvalidState;
                switch (envelope.body.PREPARED) {
                    .rejected => return self.reject("native update PREPARE rejected"),
                    .reserved => |reserved| {
                        self.reserve(envelope, reserved.plan) catch |err| {
                            const owner = self.owner orelse return err;
                            if ((self.stage != .prepare_possible and self.stage != .bound) or owner.swapping) return err;
                            const home = self.home orelse return err;
                            _ = try home.app.withLock(self, Read.prepared);
                            self.precommit_failure = err;
                            self.stage = .cancel_possible;
                            try self.transport.enqueueCommand(.{ .CANCEL = .{} });
                        };
                    },
                }
            },
            .CANCEL_ACK => {
                if (self.stage != .cancel_possible) return error.InvalidState;
                return self.reject("native update cancelled before COMMIT");
            },
            .COMMIT_ACK => {
                if (self.stage != .commit_possible) return error.InvalidState;
                self.stage = .committed;
            },
            .DRAINED_ACK => {
                if (self.stage != .draining) return error.InvalidState;
                const closed = if (self.closed) |*closed| closed else return error.HomeConsumed;
                const resources = closed.resources orelse return error.HomeConsumed;
                if (!resources.home_lock.released) return error.OwnershipUnresolved;
                closed.close();
                self.closed = null;
                self.stage = .cleaned;
                return .drained;
            },
            .HELLO_ACK, .ACTIVE_READY_ACK, .UPDATE_CAPABILITIES_ACK => {},
            else => return error.InvalidState,
        }
        return .none;
    }
};

const Read = struct {
    fn prepared(handler: *Handler, state: *State) !wire.Pin {
        const db: sqlite.Db = .{ .handle = state.db orelse return error.DatabaseUnavailable };
        const owner = handler.owner orelse return error.NotPrepared;
        const request = owner.request orelse return error.NotPrepared;
        const pin = try control_db.readPin(db, handler.arena_state.allocator(), request.id);
        const query = try db.prepare("SELECT status, swapping_at FROM update_requests WHERE CAST(id AS BLOB) = CAST(?1 AS BLOB)");
        defer query.finalize();
        try query.bindText(1, request.id);
        if (!try query.step() or !std.mem.eql(u8, (try query.text(0)) orelse return error.PinChanged, "verifying") or !query.isNull(1)) return error.PinChanged;
        if (try query.step()) return error.PinChanged;
        if (handler.pin) |expected| if (!samePin(pin, expected)) return error.PinChanged;
        return pin;
    }
};

fn requireDirectory(directory: std.Io.Dir, expected: wire.FsID) !void {
    const actual = try fs_identity.descriptorIdentity(directory);
    if (actual.device != try std.fmt.parseInt(u64, expected.device, 10) or actual.inode != try std.fmt.parseInt(u64, expected.inode, 10)) return error.HomeIdentityMismatch;
}

fn samePin(first: wire.Pin, second: wire.Pin) bool {
    inline for (@typeInfo(wire.Pin).@"struct".field_names, @typeInfo(wire.Pin).@"struct".field_types) |field, T| {
        const a = @field(first, field);
        const b = @field(second, field);
        const equal = if (T == []const u8) std.mem.eql(u8, a, b) else if (T == ?[]const u8)
            (if (a) |value| (if (b) |other| std.mem.eql(u8, value, other) else false) else b == null)
        else
            std.meta.eql(a, b);
        if (!equal) return false;
    }
    return true;
}

const PrecommitFailure = struct {
    gpa: std.mem.Allocator,
    pin: wire.Pin,
    reason: []const u8,

    fn save(db: sqlite.Db, failure: PrecommitFailure) anyerror!void {
        try control_db.failPrecommit(db, failure.gpa, failure.pin, failure.reason);
    }

    fn run(failure: PrecommitFailure, db: sqlite.Db) !void {
        return save(db, failure);
    }
};

test "embedded source: acknowledged precommit failure releases SQLite admission with exact pin guard" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    defer db.close();
    try db.exec("CREATE TABLE update_requests (id TEXT PRIMARY KEY,repo TEXT,branch TEXT,commit_sha TEXT,created_by TEXT,created_at INTEGER,decided_by TEXT,decided_at INTEGER,flagged_paths TEXT NOT NULL DEFAULT '[]',status TEXT,swapping_at INTEGER,reason TEXT,log TEXT DEFAULT '') STRICT;");
    const request = try requests.createRequest(db, gpa, .{ .id = "source", .repo = "/repo", .branch = "main", .commitSha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .createdBy = "owner", .now = 1 });
    try requests.setStatus(db, request.id, "verifying", null, 2);
    const pin = try control_db.readPin(db, gpa, request.id);
    const failure: PrecommitFailure = .{ .gpa = testing.allocator, .pin = pin, .reason = "native update PREPARE rejected" };
    try testing.expect(try requests.hasBusyRequest(db, 3));
    try db.exec("CREATE TRIGGER refuse_terminal BEFORE UPDATE ON update_requests WHEN NEW.status='failed' BEGIN SELECT RAISE(ABORT,'terminal write refused'); END;");
    try testing.expectError(error.Constraint, db.transaction(failure, PrecommitFailure.run));
    try testing.expectEqualStrings("verifying", (try requests.getRequest(db, gpa, request.id)).?.status);
    try testing.expect(try requests.hasBusyRequest(db, 3));
    try db.exec("DROP TRIGGER refuse_terminal");
    inline for (.{
        "CREATE TRIGGER alter_terminal BEFORE UPDATE ON update_requests WHEN NEW.status='failed' BEGIN SELECT RAISE(IGNORE); END;",
        "CREATE TRIGGER alter_terminal AFTER UPDATE ON update_requests WHEN NEW.status='failed' BEGIN UPDATE update_requests SET status='verifying' WHERE id=NEW.id; END;",
        "CREATE TRIGGER alter_terminal AFTER UPDATE ON update_requests WHEN NEW.status='failed' BEGIN UPDATE update_requests SET flagged_paths='[  ]' WHERE id=NEW.id; END;",
    }) |trigger| {
        try db.exec(trigger);
        try testing.expectError(error.PinChanged, db.transaction(failure, PrecommitFailure.run));
        try control_db.requirePreparedPin(db, testing.allocator, pin);
        try testing.expect(try requests.hasBusyRequest(db, 3));
        try db.exec("DROP TRIGGER alter_terminal");
    }
    try db.transaction(failure, PrecommitFailure.run);
    try testing.expect(!try requests.hasBusyRequest(db, 3));
    try testing.expectEqualStrings("failed", (try requests.getRequest(db, gpa, request.id)).?.status);
    try testing.expect((try requests.createIfIdle(db, gpa, .{ .id = "next", .repo = "/repo", .branch = "main", .commitSha = pin.commitSha, .createdBy = "owner", .now = 4 })) != null);
}

test "embedded source: precommit terminal failure preserves changed pin and possible swapping" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    defer db.close();
    try db.exec("CREATE TABLE update_requests (id TEXT PRIMARY KEY,repo TEXT,branch TEXT,commit_sha TEXT,created_by TEXT,created_at INTEGER,decided_by TEXT,decided_at INTEGER,flagged_paths TEXT NOT NULL DEFAULT '[]',status TEXT,swapping_at INTEGER,reason TEXT,log TEXT DEFAULT '') STRICT;");
    const request = try requests.createRequest(db, gpa, .{ .id = "source", .repo = "/repo", .branch = "main", .commitSha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .createdBy = "owner", .now = 1 });
    try requests.setStatus(db, request.id, "verifying", null, 2);
    const pin = try control_db.readPin(db, gpa, request.id);
    const failure: PrecommitFailure = .{ .gpa = testing.allocator, .pin = pin, .reason = "native update cancelled before COMMIT" };
    try db.exec("UPDATE update_requests SET branch='changed'");
    try testing.expectError(error.PinChanged, db.transaction(failure, PrecommitFailure.run));
    try testing.expectEqualStrings("verifying", (try requests.getRequest(db, gpa, request.id)).?.status);
    try db.exec("UPDATE update_requests SET branch='main',swapping_at=3");
    try testing.expectError(error.PinChanged, db.transaction(failure, PrecommitFailure.run));
    try testing.expectEqualStrings("verifying", (try requests.getRequest(db, gpa, request.id)).?.status);
    try requests.setStatus(db, request.id, "swapping", null, 3);
    try testing.expectError(error.PinChanged, db.transaction(failure, PrecommitFailure.run));
    try testing.expectEqualStrings("swapping", (try requests.getRequest(db, gpa, request.id)).?.status);
    try testing.expect(try requests.hasBusyRequest(db, 4));
}
