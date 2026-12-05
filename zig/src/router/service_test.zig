const std = @import("std");
const Fixture = @import("../auth/fixture.zig").Fixture;
const Service = @import("service.zig").Service;
const Stub = @import("../guard/laya_stub.zig").Stub;
const sqlite = @import("../db/sqlite.zig");

const io = std.testing.io;
const gpa = std.testing.allocator;

fn seedHome(fixture: *Fixture) !void {
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1);
        \\INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('project', 'org', 'P', 'Project', 1);
        \\INSERT INTO tasks (id, org_id, project_id, number, title, description, status, rank, created_by, created_at, updated_at)
        \\VALUES ('overlap', 'org', 'project', 1, 'Shared task id', 'one home', 'todo', 1, 'owner', 1, 1),
        \\('queued', 'org', 'project', 2, 'Queued task id', 'one home', 'todo', 2, 'owner', 1, 1),
        \\('failure_two', 'org', 'project', 3, 'Second failure', '', 'todo', 3, 'owner', 1, 1),
        \\('failure_three', 'org', 'project', 4, 'Third failure', '', 'todo', 4, 'owner', 1, 1);
    );
}

fn triageCount(_: void, state: anytype) anyerror!i64 {
    const stmt = try (sqlite.Db{ .handle = state.db.? }).prepare("SELECT count(*) FROM task_triage");
    defer stmt.finalize();
    _ = try stmt.step();
    return stmt.int(0);
}

fn source(db: sqlite.Db, task_id: []const u8) ![]const u8 {
    const stmt = try db.prepare("SELECT source FROM task_triage WHERE task_id = ?1");
    defer stmt.finalize();
    try stmt.bindText(1, task_id);
    if (!try stmt.step()) return error.MissingTriage;
    return try stmt.textAlloc(gpa, 0) orelse error.CorruptRow;
}

fn waitForCount(fixture: *Fixture, expected: i64) !void {
    var tries: usize = 0;
    while (tries < 400) : (tries += 1) {
        if (try fixture.app.withLock({}, triageCount) == expected) return;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TriageWaitExpired;
}

test "triage services keep providers, queues, breaker and database work per home through drain" {
    const first = try Fixture.create(gpa, io);
    defer first.destroy();
    const second = try Fixture.create(gpa, io);
    defer second.destroy();
    try seedHome(first);
    try seedHome(second);

    const failed_provider = try Stub.start(&.{.{ .status = 503, .body = "{}" }});
    defer failed_provider.stop();
    const healthy_provider = try Stub.start(&.{.{ .delay_ms = 1000, .body =
        \\{"model":"laya:test","answers":{"taskType":{"type":"choice","choice":"feature","probabilities":{"feature":1}}}}
    }});
    defer healthy_provider.stop();

    var failed_url: [64]u8 = undefined;
    var healthy_url: [64]u8 = undefined;
    const first_service = try Service.init(gpa, io, &first.app, failed_provider.url(&failed_url));
    defer {
        first_service.stopAndDrain() catch |err| @panic(@errorName(err));
        first_service.deinit();
    }
    const second_service = try Service.init(gpa, io, &second.app, healthy_provider.url(&healthy_url));
    defer {
        second_service.stopAndDrain() catch |err| @panic(@errorName(err));
        second_service.deinit();
    }

    try first_service.submitCreated("overlap", "Shared task id", "one home");
    try first_service.submitCreated("failure_two", "Second failure", "");
    try first_service.submitCreated("failure_three", "Third failure", "");
    try second_service.submitCreated("overlap", "Shared task id", "other home");
    try second_service.submitCreated("queued", "Queued task id", "other home");

    var waited: usize = 0;
    while (healthy_provider.hits.load(.acquire) == 0 and waited < 200) : (waited += 1)
        try io.sleep(.fromMilliseconds(5), .awake);
    try std.testing.expect(healthy_provider.hits.load(.acquire) > 0);
    try std.testing.expectEqual(@as(i64, 0), try second.app.withLock({}, triageCount));
    const stopped_at = std.Io.Clock.awake.now(io).toMilliseconds();
    try second_service.stopAndDrain();
    try std.testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - stopped_at >= 500);
    try waitForCount(first, 3);
    try std.testing.expectEqual(@as(u32, 3), first_service.client.breaker.failures);
    try std.testing.expectEqual(@import("../laya/breaker.zig").State.open, first_service.client.breaker.state(io, std.Io.Clock.real.now(io).toMilliseconds()));
    const first_source = try source(first.db, "overlap");
    defer gpa.free(first_source);
    try std.testing.expectEqualStrings("fallback", first_source);
    try std.testing.expectEqual(@as(i64, 0), second_service.client.breaker.failures);

    try std.testing.expectEqual(@as(u32, 2), healthy_provider.hits.load(.acquire));
    try waitForCount(second, 2);
    const second_overlap_source = try source(second.db, "overlap");
    defer gpa.free(second_overlap_source);
    try std.testing.expectEqualStrings("laya", second_overlap_source);
    const second_queued_source = try source(second.db, "queued");
    defer gpa.free(second_queued_source);
    try std.testing.expectEqualStrings("laya", second_queued_source);
    try std.testing.expectEqual(@as(i64, 3), try first.app.withLock({}, triageCount));
}
