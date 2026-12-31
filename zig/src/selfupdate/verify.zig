const std = @import("std");
const httpz = @import("httpz");
const health = @import("../health.zig");
const ids = @import("../ids.zig");
const lock = @import("../db/lock.zig");
const migrate = @import("../db/migrate.zig");
const sqlite = @import("../db/sqlite.zig");
const http_server = @import("../http/server.zig");

const Handler = struct {
    body: []const u8,

    pub fn healthy(self: *Handler, req: *httpz.Request, res: *httpz.Response) !void {
        if (req.method != .GET or !std.mem.eql(u8, req.url.path, "/api/health")) {
            res.status = 404;
            return;
        }
        res.content_type = .JSON;
        res.body = self.body;
    }
};

fn start(io: std.Io, gpa: std.mem.Allocator, handler: *Handler) !httpz.Server(*Handler) {
    var listener = try httpz.Server(*Handler).init(io, gpa, .{
        .address = .localhost(0),
        .thread_pool = .{ .count = 2 },
        .request = .{ .max_body_size = 1024 },
        .timeout = .{ .request = 2, .keepalive = 1 },
    }, handler);
    errdefer listener.deinit();
    var router = try listener.router(.{});
    router.get("/api/health", Handler.healthy, .{});
    return listener;
}

pub fn verifyHome(gpa: std.mem.Allocator, io: std.Io, home_path: []const u8) !void {
    if (!std.fs.path.isAbsolute(home_path)) return error.AbsoluteHomeRequired;
    var home = try std.Io.Dir.cwd().openDir(io, home_path, .{ .follow_symlinks = false });
    defer home.close(io);
    const stat = try home.statFile(io, "harness.db", .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.NotRegularDatabase;
    var held: lock.Held = .{};
    var home_lock = try lock.acquire(io, home, &held);
    defer home_lock.release();
    const db_path = try std.fs.path.join(gpa, &.{ home_path, "harness.db" });
    defer gpa.free(db_path);
    const db = try sqlite.Db.openExisting(gpa, db_path);
    defer db.close();
    _ = try migrate.run(db, &migrate.embedded);
    const query = try db.prepare("SELECT id FROM instance LIMIT 1");
    defer query.finalize();
    if (!try query.step()) return error.MissingInstance;
    const instance_id = (try query.text(0)) orelse return error.BadInstanceId;
    if (instance_id.len != ids.uuid_len) return error.BadInstanceId;
    const body = try health.body(gpa, instance_id);
    defer gpa.free(body);
    var handler: Handler = .{ .body = body };
    var listener = try start(io, gpa, &handler);
    defer listener.deinit();
    const thread = try listener.listenInNewThread();
    defer {
        listener.stop();
        thread.join();
    }
    const port = try http_server.boundPort(&listener);
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/api/health", .{port});
    defer gpa.free(url);
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var response: std.Io.Writer.Allocating = .init(gpa);
    defer response.deinit();
    const fetched = try client.fetch(.{ .location = .{ .url = url }, .response_writer = &response.writer });
    if (fetched.status != .ok or !std.mem.eql(u8, response.written(), body)) return error.InvalidHealthResponse;
}

pub fn run(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    if (args.len != 4 or !std.mem.eql(u8, args[2], "--home")) return 2;
    verifyHome(init.gpa, init.io, args[3]) catch |err| {
        std.debug.print("harness selfupdate-verify: {t}\n", .{err});
        return 1;
    };
    return 0;
}

test "selfupdate verify: migrates the supplied copy without normal boot recovery" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buffer);
    const path = path_buffer[0..path_len];
    const db_path = try std.fs.path.join(gpa, &.{ path, "harness.db" });
    defer gpa.free(db_path);
    {
        const db = try sqlite.Db.open(gpa, db_path);
        defer db.close();
        _ = try migrate.run(db, migrate.embedded[0..1]);
        try db.exec("INSERT INTO instance VALUES ('0190a0b0-0000-7000-8000-000000000000', 1)");
        try db.exec("CREATE TABLE verification_marker (value TEXT); INSERT INTO verification_marker VALUES ('preserve')");
    }
    try verifyHome(gpa, io, path);
    const db = try sqlite.Db.openReadOnly(gpa, db_path);
    defer db.close();
    try std.testing.expectEqual(@as(i64, migrate.embedded.len), try db.userVersion());
    const marker = try db.prepare("SELECT value FROM verification_marker");
    defer marker.finalize();
    try std.testing.expect(try marker.step());
    try std.testing.expectEqualStrings("preserve", (try marker.text(0)).?);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "agents", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, lock.lock_name, .{}));
}

test "selfupdate verify: listener exposes only the exact health GET" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var handler: Handler = .{ .body = "{\"ok\":true}" };
    var listener = try start(io, gpa, &handler);
    defer listener.deinit();
    const thread = try listener.listenInNewThread();
    defer {
        listener.stop();
        thread.join();
    }
    const port = try http_server.boundPort(&listener);
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    for ([_]struct { std.http.Method, []const u8, std.http.Status }{
        .{ .GET, "/api/health", .ok },
        .{ .POST, "/api/health", .not_found },
        .{ .GET, "/api/health/", .not_found },
        .{ .GET, "/api/runs", .not_found },
        .{ .POST, "/api/self-update", .not_found },
        .{ .GET, "/", .not_found },
    }) |case| {
        const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}{s}", .{ port, case[1] });
        defer gpa.free(url);
        var response: std.Io.Writer.Allocating = .init(gpa);
        defer response.deinit();
        const fetched = try client.fetch(.{
            .location = .{ .url = url },
            .method = case[0],
            .payload = if (case[0] == .POST) "" else null,
            .redirect_behavior = .unhandled,
            .response_writer = &response.writer,
        });
        try std.testing.expectEqual(case[2], fetched.status);
        if (case[2] == .ok) try std.testing.expectEqualStrings(handler.body, response.written());
    }
}

test "selfupdate verify: absent databases and live home locks are refused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buffer);
    const path = path_buffer[0..path_len];
    try std.testing.expectError(error.AbsoluteHomeRequired, verifyHome(gpa, io, "."));
    try std.testing.expectError(error.FileNotFound, verifyHome(gpa, io, path));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "harness.db", .{}));
    try tmp.dir.writeFile(io, .{ .sub_path = "harness.db", .data = "" });
    var held: lock.Held = .{};
    var home_lock = try lock.acquire(io, tmp.dir, &held);
    defer home_lock.release();
    try std.testing.expectError(error.AlreadyLocked, verifyHome(gpa, io, path));
}
