const std = @import("std");
const KeyStore = @import("../agents/keys.zig").Store;
const Diag = @import("../agents/keys.zig").Diag;
const App = @import("../app.zig").App;
const State = @import("../app.zig").State;
const middleware = @import("../auth/middleware.zig");
const sessions = @import("../auth/sessions.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const Actor = @import("../http/policy.zig").Actor;
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const parity = @import("../parity.zig");
const smtp = @import("smtp.zig");
const smtp_worker = @import("smtp_worker.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const password_alias = "smtp.password";
const security_key = "email.security";
const password_pending = "password_pending";
var config_mutex: std.Io.Mutex = .init;

const Config = struct {
    host: []const u8,
    port: u16,
    security: @FieldType(smtp.Request, "security"),
    user: ?[]const u8,
    from: []const u8,
    password: ?[]const u8,

    pub fn allowsSensitiveContent(config: Config) bool {
        return config.security != .none or smtp.loopback(config.host);
    }

    fn message(config: Config, to: []const u8, subject: []const u8, text: []const u8) smtp.Request {
        return .{
            .host = config.host,
            .port = config.port,
            .security = config.security,
            .user = config.user,
            .password = config.password,
            .from = config.from,
            .to = to,
            .subject = subject,
            .text = text,
        };
    }
};

const setting_keys = [_][]const u8{ "email.host", "email.port", security_key, "email.user", "email.from" };

fn boundedString(value: Value, min: usize, max: usize) ![]const u8 {
    if (value != .string or !boundedText(value.string, min, max)) return error.InvalidBody;
    return value.string;
}

fn boundedText(text: []const u8, min: usize, max: usize) bool {
    const len = parity.codePoints(text) catch return false;
    return len >= min and len <= max;
}

fn readConfig(arena: Allocator, raw: []const u8) !Config {
    const bytes = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    const normalized = try parity.normalizeJsonSurrogates(arena, bytes);
    const value = std.json.parseFromSliceLeaky(Value, arena, normalized, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidBody,
    };
    if (value != .object) return error.InvalidBody;
    const fields = value.object;
    const port: u16 = switch (fields.get("port") orelse return error.InvalidBody) {
        .integer => |n| std.math.cast(u16, n) orelse return error.InvalidBody,
        .float => |n| if (n >= 1 and n <= 65535 and @floor(n) == n) @intFromFloat(n) else return error.InvalidBody,
        else => return error.InvalidBody,
    };
    if (port == 0) return error.InvalidBody;
    const security = try boundedString(fields.get("security") orelse return error.InvalidBody, 1, 8);
    return .{
        .host = try boundedString(fields.get("host") orelse return error.InvalidBody, 1, 253),
        .port = port,
        .security = std.meta.stringToEnum(@FieldType(Config, "security"), security) orelse return error.InvalidBody,
        .user = if (fields.get("user")) |user| try boundedString(user, 1, 200) else null,
        .from = try boundedString(fields.get("from") orelse return error.InvalidBody, 3, 320),
        .password = if (fields.get("password")) |password| try boundedString(password, 1, 500) else null,
    };
}

const Update = struct {
    actor: Actor,
    io: std.Io,
    arena: Allocator,
    config: Config,

    fn save(self: Update, state: *State) !void {
        const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
        try db.durableTransaction(self, write);
    }

    fn requireCurrentAdmin(self: Update, db: sqlite.Db) !void {
        const now = ids.nowMs(self.io);
        if (!(try sessions.currentInstanceAdmin(db, self.actor, now) orelse return error.Unauthorized))
            return error.Forbidden;
        const stamp = try db.prepare("SELECT step_up_at FROM sessions WHERE id = ?");
        defer stamp.finalize();
        try stamp.bindText(1, self.actor.session_id);
        if (!try stamp.step()) return error.Unauthorized;
        if (stamp.isNull(0) or !sessions.hasFreshStepUp(stamp.int(0), now)) return error.StepUpRequired;
    }

    fn write(self: Update, db: sqlite.Db) !void {
        try self.requireCurrentAdmin(db);
        if (self.config.password == null) {
            if (try readSecurity(db, self.arena)) |security| {
                if (std.mem.eql(u8, security, password_pending)) return error.SmtpPasswordRequired;
            }
        }
        var port: [5]u8 = undefined;
        try writeSettings(&setting_keys, &.{
            self.config.host,
            try std.fmt.bufPrint(&port, "{d}", .{self.config.port}),
            @tagName(self.config.security),
            self.config.user,
            self.config.from,
        }, db);
    }

    fn beginPasswordChange(self: Update, state: *State) !?[]const u8 {
        const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
        return db.durableTransaction(self, markPending);
    }

    fn markPending(self: Update, db: sqlite.Db) !?[]const u8 {
        try self.requireCurrentAdmin(db);
        const previous = try readSecurity(db, self.arena);
        try writeSecurity(password_pending, db);
        return previous;
    }
};

fn readSecurity(db: sqlite.Db, arena: Allocator) !?[]const u8 {
    const select = try db.prepare("SELECT value FROM notify_settings WHERE key = 'email.security'");
    defer select.finalize();
    return if (try select.step()) try select.textAlloc(arena, 0) else null;
}

fn writeSettings(keys: []const []const u8, values: []const ?[]const u8, db: sqlite.Db) !void {
    const upsert = try db.prepare(
        "INSERT INTO notify_settings (key, value) VALUES (?, ?) " ++
            "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
    );
    defer upsert.finalize();
    const delete = try db.prepare("DELETE FROM notify_settings WHERE key = ?");
    defer delete.finalize();
    for (keys, values) |key, value| {
        const stmt = if (value != null) upsert else delete;
        try stmt.bindText(1, key);
        if (value) |text| try stmt.bindText(2, text);
        _ = try stmt.step();
        try stmt.reset();
    }
}

fn writeSecurity(value: ?[]const u8, db: sqlite.Db) !void {
    try writeSettings(&.{security_key}, &.{value}, db);
}

fn restoreSecurity(previous: ?[]const u8, state: *State) !void {
    const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
    try db.durableTransaction(previous, writeSecurity);
}

pub fn put(call: *Call) !void {
    const actor = call.actor orelse return error.Unauthorized;
    if (!actor.instance_admin) return error.Forbidden;
    const app = call.services.app;
    if (!try middleware.requireStepUp(call.res, actor, ids.nowMs(app.io))) return;

    const arena = call.res.arena;
    const config = try readConfig(arena, call.req.body() orelse return error.InvalidBody);
    const store: ?*KeyStore = if (config.password != null)
        &(call.services.agents orelse return error.NoAgentService).keys
    else
        null;

    config_mutex.lockUncancelable(app.io);
    defer config_mutex.unlock(app.io);
    const update: Update = .{ .actor = actor, .io = app.io, .arena = arena, .config = config };
    if (store) |keys| {
        const previous = app.withLock(update, Update.beginPasswordChange) catch |err| switch (err) {
            error.StepUpRequired => return middleware.sendStepUpRequired(call.res),
            else => return err,
        };
        var diag: Diag = .{};
        keys.putNamed(arena, &diag, password_alias, config.password.?) catch |err| {
            if (err != error.PostRenameSyncFailure) {
                app.withLock(previous, restoreSecurity) catch |restore_err|
                    std.log.warn("could not restore SMTP settings after a secret write failed: {t}", .{restore_err});
            }
            return err;
        };
    }
    app.withLock(update, Update.save) catch |err| switch (err) {
        error.StepUpRequired => return middleware.sendStepUpRequired(call.res),
        error.SmtpPasswordRequired => return headers.sendError(call.res, 409, "smtp_password_required"),
        else => return err,
    };
    try headers.sendJson(call.res, .{ .ok = true });
}

fn readSettings(arena: Allocator, state: *State) !?Config {
    const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
    const stmt = try db.prepare(
        \\SELECT (SELECT value FROM notify_settings WHERE key = 'email.host'),
        \\       (SELECT value FROM notify_settings WHERE key = 'email.port'),
        \\       (SELECT value FROM notify_settings WHERE key = 'email.security'),
        \\       (SELECT value FROM notify_settings WHERE key = 'email.user'),
        \\       (SELECT value FROM notify_settings WHERE key = 'email.from')
    );
    defer stmt.finalize();
    if (!try stmt.step()) return null;

    const security = std.meta.stringToEnum(@FieldType(Config, "security"), try stmt.text(2) orelse return null) orelse return null;
    const port_text = try stmt.text(1) orelse return null;
    const port = std.fmt.parseInt(u16, port_text, 10) catch return null;
    const host = try stmt.text(0) orelse return null;
    const user = try stmt.text(3);
    const from = try stmt.text(4) orelse return null;
    if (port == 0 or !boundedText(host, 1, 253) or !boundedText(from, 3, 320)) return null;
    if (user) |name| if (!boundedText(name, 1, 200)) return null;
    return .{
        .host = try arena.dupe(u8, host),
        .port = port,
        .security = security,
        .user = if (user) |name| try arena.dupe(u8, name) else null,
        .password = null,
        .from = try arena.dupe(u8, from),
    };
}

const TestDelivery = struct {
    actor: Actor,
    io: std.Io,
    arena: Allocator,

    const Mail = struct { config: Config, recipient: []const u8 };

    fn read(self: TestDelivery, state: *State) !?Mail {
        const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
        if (!(try sessions.currentInstanceAdmin(db, self.actor, ids.nowMs(self.io)) orelse return error.Unauthorized))
            return error.Forbidden;
        const config = try readSettings(self.arena, state) orelse return null;
        const stmt = try db.prepare("SELECT email FROM users WHERE id = ?");
        defer stmt.finalize();
        try stmt.bindText(1, self.actor.user_id);
        if (!try stmt.step()) return null;
        return .{ .config = config, .recipient = try stmt.textAlloc(self.arena, 0) orelse return null };
    }
};

fn testRequest(call: *Call, actor: Actor) !?smtp.Request {
    const app = call.services.app;
    const arena = call.res.arena;
    config_mutex.lockUncancelable(app.io);
    defer config_mutex.unlock(app.io);
    var mail = try app.withLock(TestDelivery{ .actor = actor, .io = app.io, .arena = arena }, TestDelivery.read) orelse return null;
    const agents = call.services.agents orelse return error.NoAgentService;
    mail.config.password = try agents.keys.getNamed(arena, password_alias);
    return mail.config.message(mail.recipient, "[harness] test email", "SMTP is set up. This message was sent from the harness settings.");
}

pub fn sendTest(call: *Call) !void {
    const actor = call.actor orelse return error.Unauthorized;
    const request = try testRequest(call, actor) orelse return headers.sendError(call.res, 400, "not configured");
    const app = call.services.app;
    const result = sendOwned(app, call.res.arena, request, call.services.smtp_owner) catch |err| {
        return headers.sendError(call.res, 502, if (err == error.SmtpTimeout) "timed out waiting for server" else "smtp failed");
    };
    if (!result.ok) return headers.sendError(call.res, 502, result.reason orelse "smtp failed");
    try headers.sendJson(call.res, .{ .ok = true });
}

fn sendOwned(app: *App, arena: Allocator, request: smtp.Request, owner: ?*smtp_worker.Owner) !smtp.Result {
    return if (owner) |owned| owned.send(arena, request) else smtp_worker.send(app.gpa, arena, app.io, request);
}

fn snapshot(app: *App, keys: ?*KeyStore, arena: Allocator) !?Config {
    try config_mutex.lock(app.io);
    defer config_mutex.unlock(app.io);
    var config = try app.withLock(arena, readSettings) orelse return null;
    if (keys) |store| config.password = try store.getNamed(arena, password_alias);
    return config;
}

fn notificationSubject(arena: Allocator, title: []const u8) ![]const u8 {
    const prefix = "[harness] ";
    var points = (try std.unicode.Utf8View.init(parity.jsTrim(title))).iterator();
    const subject = try arena.alloc(u8, prefix.len + title.len);
    @memcpy(subject[0..prefix.len], prefix);
    var len = prefix.len;
    var separator = false;
    while (points.nextCodepointSlice()) |point| {
        if (parity.jsTrim(point).len == 0) {
            separator = true;
            continue;
        }
        if (separator) {
            subject[len] = ' ';
            len += 1;
            separator = false;
        }
        @memcpy(subject[len..][0..point.len], point);
        len += point.len;
    }
    return subject[0..len];
}

pub const Notification = struct {
    config: Config,
    subject: []const u8,
    smtp_owner: ?*smtp_worker.Owner = null,

    pub fn prepare(app: *App, keys: ?*KeyStore, arena: Allocator, title: []const u8) !?Notification {
        return prepareOwned(app, keys, arena, title, null);
    }

    pub fn prepareOwned(app: *App, keys: ?*KeyStore, arena: Allocator, title: []const u8, owner: ?*smtp_worker.Owner) !?Notification {
        try app.io.checkCancel();
        const config = try snapshot(app, keys, arena) orelse return null;
        try app.io.checkCancel();
        return .{ .config = config, .subject = try notificationSubject(arena, title), .smtp_owner = owner };
    }

    pub fn send(notification: Notification, app: *App, arena: Allocator, to: []const u8, text: []const u8) !smtp.Result {
        return sendOwned(app, arena, notification.config.message(to, notification.subject, text), notification.smtp_owner) catch |err| switch (err) {
            error.Canceled => error.Canceled,
            error.OutOfMemory => error.OutOfMemory,
            error.SmtpTimeout => .{ .ok = false, .retry = true, .reason = "timed out waiting for server" },
            error.SmtpRequestTooLarge => .{ .ok = false, .reason = "message too large" },
            else => .{ .ok = false, .reason = "smtp failed" },
        };
    }
};

pub const SignInDelivery = struct {
    app: *App,
    keys: ?*KeyStore,
    development_console: bool,
    smtp_owner: ?*smtp_worker.Owner = null,

    fn deliver(self: SignInDelivery, io: std.Io, email: []const u8, code: []const u8) !void {
        var scratch: std.heap.ArenaAllocator = .init(self.app.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const config = try snapshot(self.app, self.keys, arena) orelse {
            if (!self.development_console) return error.SmtpNotConfigured;
            const line = try std.fmt.allocPrint(arena, "email code for {s}: {s}\n", .{ email, code });
            try std.Io.File.stdout().writeStreamingAll(io, line);
            return;
        };
        if (!config.allowsSensitiveContent()) return error.SmtpEncryptionRequired;
        const text = try std.fmt.allocPrint(arena, "Your harness sign-in code is {s}.", .{code});
        const result = if (self.smtp_owner) |owner| try owner.send(arena, config.message(email, "[harness] your sign-in code", text)) else try smtp_worker.send(self.app.gpa, arena, io, config.message(email, "[harness] your sign-in code", text));
        if (!result.ok) return error.SmtpRejected;
    }

    pub fn send(ctx: *anyopaque, io: std.Io, email: []const u8, code: []const u8) void {
        const self: *const SignInDelivery = @ptrCast(@alignCast(ctx));
        self.deliver(io, email, code) catch |err| switch (err) {
            error.Canceled => {},
            else => std.Io.File.stderr().writeStreamingAll(io, "email code delivery failed\n") catch {},
        };
    }
};

test "email config accepts the Bun JSON number, string and omission rules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const config = try readConfig(alloc,
        \\{"host":"  smtp.test  ","port":5.87e2,"security":"starttls","from":"a@b","user":"u","extra":false}
    );
    try std.testing.expectEqualStrings("  smtp.test  ", config.host);
    try std.testing.expectEqual(@as(u16, 587), config.port);
    try std.testing.expectEqualStrings("u", config.user.?);
    try std.testing.expectEqual(@as(?[]const u8, null), config.password);
    for ([_][]const u8{
        \\{"host":"smtp.test","port":"587","security":"tls","from":"a@b"}
        ,
        \\{"host":"smtp.test","port":587.1,"security":"tls","from":"a@b"}
        ,
        \\{"host":"smtp.test","port":65536,"security":"tls","from":"a@b"}
        ,
        \\{"host":"smtp.test","port":587,"security":"tls","from":"a@b","user":null}
        ,
        \\{"host":"smtp.test","port":587,"security":"tls","from":"a@b","password":""}
        ,
    }) |body| try std.testing.expectError(error.InvalidBody, readConfig(alloc, body));
}

test "email config disables SMTP while changing its password and restores prior security on refusal" {
    const testing = std.testing;
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    defer db.close();
    try db.exec("CREATE TABLE notify_settings (key TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT");
    try db.exec("INSERT INTO notify_settings VALUES ('email.port', '00587'), ('email.security', 'tls')");

    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const original = try readSecurity(db, arena);
    try db.durableTransaction(@as(?[]const u8, password_pending), writeSecurity);
    try testing.expectEqualStrings(password_pending, (try readSecurity(db, arena)).?);
    try db.durableTransaction(original, writeSecurity);
    try testing.expectEqualStrings("tls", (try readSecurity(db, arena)).?);
    const port = try db.prepare("SELECT value FROM notify_settings WHERE key = 'email.port'");
    defer port.finalize();
    try testing.expect(try port.step());
    try testing.expectEqualStrings("00587", (try port.text(0)).?);
}

test "email notification subject collapses the JavaScript whitespace set" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try std.testing.expectEqualStrings("[harness] Review Δ Bcc: x@y.test", try notificationSubject(arena, " \tReview\u{00a0} Δ\r\nBcc: x@y.test\u{feff}"));
    try std.testing.expectEqualStrings("[harness] ", try notificationSubject(arena, "\u{3000}\n"));
    try std.testing.expectEqualStrings("[harness] x\u{200b}y", try notificationSubject(arena, "x\u{200b}y"));
}

test "email notification cannot be prepared without SMTP config" {
    const testing = std.testing;
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    defer db.close();
    try db.exec("CREATE TABLE notify_settings (key TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT");

    var app = App.init(testing.allocator, testing.io);
    defer app.deinit();
    app.withLock(db, struct {
        fn attachDb(handle: sqlite.Db, state: *State) void {
            state.db = handle.handle;
        }
    }.attachDb);

    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    try testing.expect((try Notification.prepare(&app, null, scratch.allocator(), "Review")) == null);
}
