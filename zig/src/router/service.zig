const std = @import("std");
const App = @import("../app.zig").App;
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");
const client_mod = @import("../laya/client.zig");
const task_mod = @import("../laya/task.zig");
const triage_mod = @import("triage.zig");
const estimates = @import("../tracking/estimates.zig");

const queue_capacity = 64;

const Job = struct {
    id: []u8,
    title: []u8,
    description: []u8,

    fn deinit(self: Job, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.title);
        gpa.free(self.description);
    }
};

test {
    _ = @import("service_test.zig");
}

pub const Service = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    app: *App,
    base_url: []u8,
    client: client_mod.Client,
    mutex: std.Io.Mutex = .init,
    wake: std.Io.Condition = .init,
    jobs: [queue_capacity]?Job = @splat(null),
    head: usize = 0,
    len: usize = 0,
    stopping: bool = false,
    joined: bool = false,
    worker: std.Io.Group = .init,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, app: *App, ollaya_url: ?[]const u8) !*Service {
        const self = try gpa.create(Service);
        errdefer gpa.destroy(self);
        const base_url = try gpa.dupe(u8, ollaya_url orelse client_mod.default_url);
        errdefer gpa.free(base_url);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .app = app,
            .base_url = base_url,
            .client = client_mod.Client.init(gpa, io, base_url),
        };
        try self.worker.concurrent(io, workerLoop, .{self});
        return self;
    }

    pub fn submitCreated(self: *Service, id: []const u8, title: []const u8, description: []const u8) !void {
        const owned_id = try self.gpa.dupe(u8, id);
        errdefer self.gpa.free(owned_id);
        const owned_title = try self.gpa.dupe(u8, title);
        errdefer self.gpa.free(owned_title);
        const owned_description = try self.gpa.dupe(u8, description);
        errdefer self.gpa.free(owned_description);
        const job: Job = .{ .id = owned_id, .title = owned_title, .description = owned_description };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return error.Stopping;
        if (self.len == queue_capacity) return error.QueueFull;
        self.jobs[(self.head + self.len) % queue_capacity] = job;
        self.len += 1;
        self.wake.signal(self.io);
    }

    pub fn stopAndDrain(self: *Service) !void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.wake.broadcast(self.io);
        self.mutex.unlock(self.io);
        if (!self.joined) {
            try self.worker.await(self.io);
            self.joined = true;
        }
    }

    pub fn deinit(self: *Service) void {
        std.debug.assert(self.joined);
        for (&self.jobs) |*slot| if (slot.*) |job| job.deinit(self.gpa);
        self.gpa.free(self.base_url);
        self.gpa.destroy(self);
    }

    fn workerLoop(self: *Service) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.len == 0 and !self.stopping) self.wake.waitUncancelable(self.io, &self.mutex);
            if (self.len == 0) {
                self.mutex.unlock(self.io);
                return;
            }
            const job = self.jobs[self.head].?;
            self.jobs[self.head] = null;
            self.head = (self.head + 1) % queue_capacity;
            self.len -= 1;
            self.mutex.unlock(self.io);
            self.process(job);
            job.deinit(self.gpa);
        }
    }

    fn process(self: *Service, job: Job) void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const text = std.fmt.allocPrint(arena.allocator(), "{s}\n{s}", .{ job.title, job.description }) catch |err| {
            std.log.err("task {s} triage input allocation failed: {t}", .{ job.id, err });
            return;
        };
        const triage = task_mod.triageTask(&self.client, arena.allocator(), text) catch |err| {
            std.log.err("task {s} triage failed: {t}", .{ job.id, err });
            return;
        };
        const stored = self.app.withLock(Stored{ .service = self, .job = job, .triage = triage }, store);
        if (stored.triage) |err| {
            std.log.err("task {s} triage could not be stored: {t}", .{ job.id, err });
            return;
        }
        if (stored.prior) |err| std.log.err("task {s} prior estimate could not be stored: {t}", .{ job.id, err });
    }

    const Stored = struct {
        service: *Service,
        job: Job,
        triage: triage_mod.TaskTriage,
    };

    const StoreResult = struct { triage: ?anyerror = null, prior: ?anyerror = null };

    fn store(input: Stored, state: anytype) StoreResult {
        const db = sqlite.Db{ .handle = state.db orelse return .{ .triage = error.NoDatabase } };
        var arena: std.heap.ArenaAllocator = .init(input.service.gpa);
        defer arena.deinit();
        triage_mod.storeLocked(db, arena.allocator(), input.job.id, input.triage, ids.nowMs(input.service.io)) catch |err| return .{ .triage = err };
        estimates.seedPriorLocked(input.service.io, db, input.job.id, input.triage.size, ids.nowMs(input.service.io)) catch |err| return .{ .prior = err };
        return .{};
    }
};
