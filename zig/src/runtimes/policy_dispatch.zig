const std = @import("std");
const codes = @import("../auth/codes.zig");
const ids = @import("../ids.zig");
const sqlite = @import("../db/sqlite.zig");
const manager = @import("manager.zig");
const policy_wakes = @import("policy_wake_admission.zig");
const types = @import("types.zig");

pub const Config = struct { scope: policy_wakes.Scope, spec: types.Spec };
const Query = struct { arena: std.mem.Allocator, config: Config, now: i64 };

fn nextRun(db: sqlite.Db, query: Query) !?manager.StartInput {
    const config = query.config;
    const pending = try policy_wakes.next(db, query.arena, config.scope, config.spec.id, query.now) orelse return null;
    return .{
        .fresh_linux = true,
        .spec = config.spec,
        .repo = config.scope.source,
        .policy_wake_id = pending.wake_id,
        .prompt = "",
    };
}

fn sweep(db: sqlite.Db, query: Query) ![]const []const u8 {
    const scope = query.config.scope;
    try policy_wakes.skipStale(db, scope.org_id, query.now);
    const rows = try codes.prepared(db,
        \\SELECT id FROM runs WHERE org_id = ? AND repo = ? AND ended_at IS NULL AND batch_id IS NOT NULL
    , &.{ .{ .text = scope.org_id }, .{ .text = scope.source } });
    defer rows.finalize();
    var overdue: std.ArrayList([]const u8) = .empty;
    while (try rows.step()) {
        const run_id = try rows.textAlloc(query.arena, 0) orelse return error.CorruptPolicyWake;
        if (try policy_wakes.overdue(db, query.arena, run_id, query.now)) try overdue.append(query.arena, run_id);
    }
    return overdue.items;
}

fn cancelStale(runs: *manager.Manager, query: Query) !void {
    for (try codes.runTx(runs.app, query, sweep)) |run_id| {
        _ = runs.killRun(run_id, "policy_wake_unavailable") catch |err| {
            std.log.warn("could not cancel policy wake {s}: {t}", .{ run_id, err });
            continue;
        };
    }
}

pub fn run(runs: *manager.Manager, config: Config) void {
    var ticks: u8 = 0;
    while (true) {
        runs.io.sleep(.fromMilliseconds(500), .awake) catch return;
        var scratch: std.heap.ArenaAllocator = .init(runs.gpa);
        defer scratch.deinit();
        const query: Query = .{ .arena = scratch.allocator(), .config = config, .now = ids.nowMs(runs.io) };
        if (ticks == 0) cancelStale(runs, query) catch |err|
            std.log.warn("could not reconcile policy wakes: {t}", .{err});
        ticks = (ticks + 1) % 10;
        if (runs.liveCount() != 0) continue;
        const input = (codes.run(runs.app, query, nextRun) catch |err| {
            std.log.warn("could not read pending policy wakes: {t}", .{err});
            continue;
        }) orelse continue;
        _ = runs.startRun(input) catch |err| switch (@as(anyerror, err)) {
            error.ShuttingDown => return,
            error.PolicyWakeUnavailable, error.SourceBusy => continue,
            else => std.log.warn("policy wake could not launch: {t}", .{err}),
        };
    }
}
