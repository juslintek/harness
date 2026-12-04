const std = @import("std");
const httpz = @import("httpz");
const Fixture = @import("../auth/fixture.zig").Fixture;
const headers = @import("../http/headers.zig");
const routes = @import("../http/routes.zig");
const board = @import("routes.zig");

const testing = std.testing;

const Rig = struct {
    fx: *Fixture,
    services: routes.Services,

    fn create() !*Rig {
        const self = try testing.allocator.create(Rig);
        errdefer testing.allocator.destroy(self);
        self.fx = try Fixture.create(testing.allocator, testing.io);
        errdefer self.fx.destroy();
        try self.fx.db.exec(
            \\INSERT INTO users (id, email, name, instance_admin, created_at) VALUES ('owner', 'owner@example.test', 'Owner', 0, 1), ('stranger', 'stranger@example.test', 'Stranger', 1, 1);
            \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org1', 'one', 'One', 1);
            \\INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES ('member1', 'org1', 'human', 'owner', 'owner', 'Owner', 'owner', 1);
            \\INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('project1', 'org1', 'P', 'Project', 1);
            \\INSERT INTO tasks (id, org_id, project_id, number, title, description, status, rank, created_by, created_at, updated_at) VALUES ('task1', 'org1', 'project1', 4611686018427387904, 'Wide', 'café', 'todo', 3.5, 'member1', 11, 12);
        );
        self.services = .{ .app = &self.fx.app, .health = .{ .instance_id = @splat('a') } };
        return self;
    }

    fn destroy(self: *Rig) void {
        self.fx.destroy();
        testing.allocator.destroy(self);
    }

    fn call(self: *Rig, handler: routes.HandlerFn, who: []const u8, id: []const u8, query: ?[]const u8) !httpz.testing.Testing {
        var web = httpz.testing.init(.{});
        errdefer web.deinit();
        web.param("id", id);
        if (query) |raw| web.url(raw);
        var routed: routes.Call = .{
            .services = &self.services,
            .req = web.req,
            .res = web.res,
            .actor = .{ .user_id = who, .instance_admin = std.mem.eql(u8, who, "stranger") },
        };
        handler(&routed) catch |err| {
            const mapped = headers.mapError(err);
            web.res.clearWriter();
            try headers.sendError(web.res, mapped.status, mapped.message);
        };
        return web;
    }
};

test "board reads check project scope before query parsing and preserve wide numbers" {
    const rig = try Rig.create();
    defer rig.destroy();

    var listed = try rig.call(board.listTasks, "owner", "project1", "/api/projects/project1/tasks?status=todo");
    defer listed.deinit();
    try listed.expectStatus(200);
    try testing.expect(std.mem.indexOf(u8, listed.res.buffer.written(), "4611686018427387904") != null);
    try testing.expect(std.mem.indexOf(u8, listed.res.buffer.written(), "\"assignee\":null") != null);

    var denied = try rig.call(board.listTasks, "stranger", "project1", "/api/projects/project1/tasks?status=invalid");
    defer denied.deinit();
    try denied.expectStatus(404);
    try denied.expectBody("{\"error\":\"not_found\"}");

    var invalid = try rig.call(board.listTasks, "owner", "project1", "/api/projects/project1/tasks?status=invalid");
    defer invalid.deinit();
    try invalid.expectStatus(400);
    try invalid.expectBody("{\"error\":\"invalid query\"}");
}
