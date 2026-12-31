const std = @import("std");
const App = @import("../app.zig").App;
const KeyStore = @import("../agents/keys.zig").Store;
const approvals = @import("../guard/approvals.zig");
const chat = @import("../chat/repo.zig");
const codes = @import("../auth/codes.zig");
const ids = @import("../ids.zig");
const logs = @import("../logs/api.zig");
const mobile_push = @import("mobile_push.zig");
const mobile_routes = @import("mobile_routes.zig");
const parity = @import("../parity.zig");
const runtime_types = @import("../runtimes/types.zig");
const sqlite = @import("../db/sqlite.zig");
const email = @import("email_config.zig");
const web_push = @import("web_push.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Channel = enum { email, push };
const Kind = enum { dm, mention, approval_requested, run_blocked };
const Status = enum { sent, failed, dropped };
const window_ms = 60_000;
const max_per_member = 30;
const queue_size = 128;
const worker_count = 2;
const backoff = [_]i64{ 1_000, 5_000, 30_000 };

const Target = struct {
    id: []const u8,
    member: []const u8,
    kind: Kind,
    channel: Channel = .email,
    tag: []const u8,
};

const Delivery = struct {
    target: Target,
    subject_id: []const u8,
    title: []const u8,
    body: []const u8,
    url: []const u8 = "",

    fn emailBody(delivery: Delivery, arena: Allocator) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ delivery.body, delivery.url });
    }
};

const Attempt = struct { ok: bool, retry: bool = false, reason: ?[]const u8 = null };

const Job = struct {
    storage: std.heap.ArenaAllocator,
    delivery: Delivery,
    due: i64,
    attempts: usize = 0,
    running: bool = false,

    fn create(gpa: Allocator, delivery: Delivery, due: i64) !Job {
        var storage = std.heap.ArenaAllocator.init(gpa);
        errdefer storage.deinit();
        const a = storage.allocator();
        const owned: Delivery = .{
            .target = .{
                .id = try a.dupe(u8, delivery.target.id),
                .member = try a.dupe(u8, delivery.target.member),
                .kind = delivery.target.kind,
                .channel = delivery.target.channel,
                .tag = try a.dupe(u8, delivery.target.tag),
            },
            .subject_id = try a.dupe(u8, delivery.subject_id),
            .title = try a.dupe(u8, delivery.title),
            .body = try a.dupe(u8, delivery.body),
            .url = try a.dupe(u8, delivery.url),
        };
        return .{ .storage = storage, .due = due, .delivery = owned };
    }
};

const Quota = struct {
    times: [max_per_member]i64 = @splat(-window_ms),
    next: usize = 0,

    fn admit(quota: *Quota, now: i64) bool {
        if (quota.times[quota.next] > now - window_ms) return false;
        quota.times[quota.next] = now;
        quota.next = (quota.next + 1) % max_per_member;
        return true;
    }

    fn expired(quota: Quota, now: i64) bool {
        return quota.times[(quota.next + max_per_member - 1) % max_per_member] <= now - window_ms;
    }
};

const Queue = struct {
    workers: usize = 0,
    jobs: [queue_size]?Job = @splat(null),
};

pub const Dispatcher = struct {
    app: *App,
    keys: ?*KeyStore,
    test_mode: bool = false,
    smtp_owner: ?*@import("smtp_worker.zig").Owner = null,
    mutex: Io.Mutex = .init,
    wake: Io.Condition = .init,
    tasks: Io.Group = .init,
    stopping: bool = false,
    queues: std.EnumArray(Channel, Queue) = .initFill(.{}),
    quotas: std.StringArrayHashMapUnmanaged(Quota) = .empty,
    next_sweep: i64 = 0,

    pub fn post(dispatcher: *Dispatcher, arena: Allocator, origin: []const u8, event: chat.MessagePosted) void {
        if (event.message.editedAt != null or event.message.authorId == null) return;
        if (event.channel.kind != .dm and event.message.mentions.len == 0) return;
        dispatcher.capturePost(arena, origin, event) catch |err|
            std.log.warn("chat notification capture failed: {t}", .{err});
    }

    pub fn approval(dispatcher: *Dispatcher, arena: Allocator, origin: []const u8, event: approvals.View) void {
        if (event.status != .pending) return;
        dispatcher.captureApproval(arena, origin, event) catch |err|
            std.log.warn("approval notification capture failed: {t}", .{err});
    }

    fn captureApproval(dispatcher: *Dispatcher, arena: Allocator, origin: []const u8, event: approvals.View) !void {
        try codes.run(dispatcher.app, NotificationCapture{
            .dispatcher = dispatcher,
            .arena = arena,
            .subject_id = event.id,
            .tag = try std.fmt.allocPrint(arena, "approval:{s}", .{event.id}),
            .body = try approvalBody(arena, event),
            .url = try eventUrl(arena, origin, "/#/approvals/", event.id),
        }, captureApprovalTargets);
    }

    pub fn runEvent(dispatcher: *Dispatcher, arena: Allocator, origin: []const u8, event: runtime_types.NewEvent) void {
        const run_id = event.run_id orelse return;
        const body = event.body orelse return;
        if (event.kind != .run or !std.mem.startsWith(u8, body, "blocked")) return;
        dispatcher.captureBlockedRun(arena, origin, run_id, body) catch |err|
            std.log.warn("blocked run notification capture failed: {t}", .{err});
    }

    fn captureBlockedRun(dispatcher: *Dispatcher, arena: Allocator, origin: []const u8, run_id: []const u8, body: []const u8) !void {
        const message = try std.fmt.allocPrint(arena, "Run {s} {s}", .{ run_id, body });
        try codes.run(dispatcher.app, NotificationCapture{
            .dispatcher = dispatcher,
            .arena = arena,
            .subject_id = run_id,
            .tag = try std.fmt.allocPrint(arena, "run:{s}", .{run_id}),
            .body = try clip(arena, try logs.redactSecrets(arena, message)),
            .url = try eventUrl(arena, origin, "/#/runs/", run_id),
        }, captureBlockedRunTargets);
    }

    fn capturePost(dispatcher: *Dispatcher, arena: Allocator, origin: []const u8, event: chat.MessagePosted) !void {
        const content = try Copy.build(arena, event);
        const mentions = try std.json.Stringify.valueAlloc(arena, event.message.mentions, .{});
        try codes.run(dispatcher.app, Capture{
            .dispatcher = dispatcher,
            .arena = arena,
            .origin = origin,
            .event = event,
            .content = content,
            .mentions = mentions,
        }, capture);
    }

    fn enqueue(self: *Dispatcher, delivery: Delivery) !?[]const u8 {
        const io = self.app.io;
        const gpa = self.app.gpa;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.stopping) return "stopped";
        const queue = self.queues.getPtr(delivery.target.channel);
        const slot = for (&queue.jobs) |*candidate| {
            if (candidate.* == null) break candidate;
        } else return "queue full";

        const now = Io.Clock.awake.now(io).toMilliseconds();
        if (now >= self.next_sweep) {
            var i = self.quotas.count();
            while (i > 0) {
                i -= 1;
                if (!self.quotas.values()[i].expired(now)) continue;
                gpa.free(self.quotas.keys()[i]);
                self.quotas.swapRemoveAt(i);
            }
            self.next_sweep = now + window_ms;
        }
        if (self.quotas.getPtr(delivery.target.member) == null) {
            const member = try gpa.dupe(u8, delivery.target.member);
            errdefer gpa.free(member);
            try self.quotas.putNoClobber(gpa, member, .{});
        }
        const quota = self.quotas.getPtr(delivery.target.member).?;
        if (quota.times[quota.next] > now - window_ms) return "rate cap";

        while (queue.workers < worker_count) {
            self.tasks.concurrent(io, work, .{ self, delivery.target.channel }) catch |err| {
                if (queue.workers == 0) return err;
                break;
            };
            queue.workers += 1;
        }
        slot.* = try Job.create(gpa, delivery, now);
        std.debug.assert(quota.admit(now));
        self.wake.broadcast(io);
        return null;
    }

    fn take(self: *Dispatcher, queue: *Queue) ?usize {
        const io = self.app.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (!self.stopping) {
            var closest: ?usize = null;
            for (&queue.jobs, 0..) |*slot, i| if (slot.*) |*job| {
                if (job.running) continue;
                if (closest == null or job.due < queue.jobs[closest.?].?.due) closest = i;
            };
            var timeout: Io.Timeout = .none;
            if (closest) |i| {
                const job = &queue.jobs[i].?;
                const delay = job.due - Io.Clock.awake.now(io).toMilliseconds();
                if (delay <= 0) {
                    job.running = true;
                    job.attempts += 1;
                    return i;
                }
                timeout = .{ .duration = .{ .raw = .fromMilliseconds(delay), .clock = .awake } };
            }
            self.wake.waitTimeout(io, &self.mutex, timeout) catch |err| switch (err) {
                error.Canceled => return null,
                error.Timeout => {},
            };
        }
        return null;
    }

    fn attempt(self: *Dispatcher, arena: Allocator, delivery: Delivery) !Attempt {
        if (delivery.target.channel == .push) return self.attemptPush(.{
            .arena = arena,
            .delivery = delivery,
            .now = ids.nowMs(self.app.io),
        });
        const notification = try email.Notification.prepareOwned(self.app, self.keys, arena, delivery.title, self.smtp_owner) orelse
            return .{ .ok = false, .reason = "not configured" };
        if (!notification.config.allowsSensitiveContent()) switch (delivery.target.kind) {
            .approval_requested => return .{ .ok = false, .reason = "approval email requires tls or starttls for a remote relay" },
            .run_blocked => return .{ .ok = false, .reason = "blocked run email requires tls or starttls for a remote relay" },
            .dm, .mention => {},
        };
        const lookup: DeliveryLookup = .{ .arena = arena, .delivery = delivery, .now = ids.nowMs(self.app.io) };
        const address = try codes.run(self.app, lookup, deliveryAddress) orelse
            return .{ .ok = false, .reason = "target unavailable" };
        const result = try notification.send(self.app, arena, address, try delivery.emailBody(arena));
        return .{ .ok = result.ok, .retry = result.retry, .reason = result.reason };
    }

    fn attemptPush(self: *Dispatcher, lookup: DeliveryLookup) !Attempt {
        const keys = self.keys orelse return .{ .ok = false, .reason = "not configured" };
        const push = try codes.run(self.app, lookup, pushValue) orelse
            return .{ .ok = false, .reason = "target unavailable" };
        const delivery = lookup.delivery;
        const arena = lookup.arena;
        const result = if (push.relay) relay: {
            const sub = try std.json.parseFromValueLeaky(mobile_push.Subscription, arena, push.value, .{ .ignore_unknown_fields = true });
            const current: RelayDelivery = .{ .app = self.app, .lookup = lookup, .raw = push.raw };
            const auth: mobile_push.Authorization = .{ .context = &current, .check = RelayDelivery.authorize };
            break :relay try mobile_push.send(self.app.gpa, arena, self.app.io, keys, sub, .{
                .kind = @tagName(delivery.target.kind),
                .tag = delivery.target.tag,
                .url = delivery.url,
            }, self.test_mode, auth);
        } else browser: {
            const sub = try std.json.parseFromValueLeaky(web_push.Subscription, arena, push.value, .{ .ignore_unknown_fields = true });
            break :browser try web_push.send(self.app.gpa, arena, self.app.io, keys, sub, .{
                .title = delivery.title,
                .body = delivery.body,
                .url = delivery.url,
                .tag = delivery.target.tag,
                .urgent = delivery.target.kind == .approval_requested,
            }, self.test_mode);
        };
        if (!result.ok and result.gone) {
            self.prunePush(keys, arena, delivery.target, push) catch |err|
                std.log.warn("expired push subscription could not be removed: {t}", .{err});
        }
        return .{ .ok = result.ok, .retry = result.retry, .reason = result.reason };
    }

    fn prunePush(self: *Dispatcher, keys: *KeyStore, arena: Allocator, target: Target, push: PushValue) !void {
        const app = self.app;
        mobile_routes.registration_mutex.lockUncancelable(app.io);
        defer mobile_routes.registration_mutex.unlock(app.io);
        if (!try codes.run(app, PrunePush{ .id = target.id, .member = target.member, .value = push.raw }, deleteCurrentPush)) return;
        if (!push.relay) return;
        const alias = push.value.object.get("secretName") orelse return;
        if (alias == .string and std.mem.startsWith(u8, alias.string, "push.")) {
            mobile_routes.discardAlias(app, arena, keys, alias.string);
        }
    }

    fn work(self: *Dispatcher, channel: Channel) void {
        const io = self.app.io;
        const queue = self.queues.getPtr(channel);
        while (self.take(queue)) |i| {
            const job = &queue.jobs[i].?;
            var scratch = std.heap.ArenaAllocator.init(self.app.gpa);
            defer scratch.deinit();
            const result = self.attempt(scratch.allocator(), job.delivery) catch |err| switch (err) {
                error.Canceled => return,
                else => Attempt{ .ok = false, .reason = switch (job.delivery.target.channel) {
                    .email => "email delivery failed",
                    .push => "push delivery failed",
                } },
            };
            if (!result.ok and result.retry and job.attempts <= backoff.len) {
                self.mutex.lockUncancelable(io);
                job.due = Io.Clock.awake.now(io).toMilliseconds() + backoff[job.attempts - 1];
                job.running = false;
                self.wake.broadcast(io);
                self.mutex.unlock(io);
                continue;
            }
            self.log(job.delivery.target, if (result.ok) .sent else .failed, result.reason, job.attempts);
            self.mutex.lockUncancelable(io);
            job.storage.deinit();
            queue.jobs[i] = null;
            self.mutex.unlock(io);
        }
    }

    pub fn shutdown(self: *Dispatcher) void {
        const io = self.app.io;
        self.mutex.lockUncancelable(io);
        self.stopping = true;
        self.wake.broadcast(io);
        self.mutex.unlock(io);
        self.tasks.cancel(io);

        for (&self.queues.values) |*queue| {
            for (&queue.jobs) |*slot| if (slot.*) |*job| {
                self.log(job.delivery.target, .failed, "stopped", job.attempts);
                job.storage.deinit();
                slot.* = null;
            };
        }
        for (self.quotas.keys()) |key| self.app.gpa.free(key);
        self.quotas.deinit(self.app.gpa);
    }

    fn log(self: *Dispatcher, target: Target, status: Status, reason: ?[]const u8, attempts: usize) void {
        codes.run(self.app, .{ target, status, reason, attempts, self.app.io }, writeLogLocked) catch |err|
            std.log.warn("notification result could not be recorded: {t}", .{err});
    }
};

const LogArgs = struct { Target, Status, ?[]const u8, usize, Io };

fn writeLogLocked(db: sqlite.Db, args: LogArgs) codes.Error!void {
    return writeLog(db, args[0], args[1], args[2], args[3], args[4]);
}

fn writeLog(db: sqlite.Db, target: Target, status: Status, reason: ?[]const u8, attempts: usize, io: Io) codes.Error!void {
    const id = ids.uuidV7(io);
    try codes.execute(db,
        \\INSERT INTO notify_log (id, target_id, member_id, channel, kind, tag, status, reason, attempts, at)
        \\VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    , &.{
        .{ .text = &id },
        .{ .text = target.id },
        .{ .text = target.member },
        .{ .text = @tagName(target.channel) },
        .{ .text = @tagName(target.kind) },
        .{ .text = target.tag },
        .{ .text = @tagName(status) },
        codes.Param.opt(reason),
        .{ .int = @intCast(attempts) },
        .{ .int = ids.nowMs(io) },
    });
}

const Capture = struct {
    dispatcher: *Dispatcher,
    arena: Allocator,
    origin: []const u8,
    event: chat.MessagePosted,
    content: Copy,
    mentions: []const u8,

    fn url(request: Capture, slug: []const u8) ![]const u8 {
        var text: Io.Writer.Allocating = .init(request.arena);
        try text.writer.print("{s}/#/o/", .{request.origin});
        try std.Uri.Component.percentEncode(&text.writer, slug, uriByte);
        try text.writer.writeAll("/chat/");
        try std.Uri.Component.percentEncode(&text.writer, request.event.channel.id, uriByte);
        return text.written();
    }
};

const Copy = struct {
    titles: [2][]const u8,
    body: []const u8,
    tag: []const u8,

    fn build(a: Allocator, event: chat.MessagePosted) !Copy {
        const name = if (event.message.author) |author| author.displayName else "Harness";
        return .{
            .titles = .{
                try logs.redactSecrets(a, try std.fmt.allocPrint(a, "Message from {s}", .{name})),
                try logs.redactSecrets(a, try std.fmt.allocPrint(a, "{s} mentioned you in {s}", .{ name, event.channel.name })),
            },
            .body = try clip(a, try logs.redactSecrets(a, event.message.body)),
            .tag = try std.fmt.allocPrint(a, "message:{s}", .{event.message.id}),
        };
    }
};

fn uriByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "-_.!~*'()", byte) != null;
}

fn eventUrl(arena: Allocator, origin: []const u8, path: []const u8, id: []const u8) ![]const u8 {
    var text: Io.Writer.Allocating = .init(arena);
    try text.writer.print("{s}{s}", .{ origin, path });
    try std.Uri.Component.percentEncode(&text.writer, id, uriByte);
    return text.written();
}

fn clip(a: Allocator, text: []const u8) ![]const u8 {
    if (try parity.utf16Len(text) <= 200) return text;
    var units: usize = 0;
    var end: usize = 0;
    var chars = (try std.unicode.Utf8View.init(text)).iterator();
    while (chars.nextCodepointSlice()) |bytes| {
        const count: usize = if (bytes.len == 4) 2 else 1;
        if (units + count > 199) break;
        units += count;
        end += bytes.len;
    }
    return std.fmt.allocPrint(a, "{s}{s}…", .{ text[0..end], if (units == 198) "�" else "" });
}

fn capture(db: sqlite.Db, request: Capture) !void {
    const event = request.event;
    const stmt = try codes.prepared(db,
        \\WITH dm_members AS (
        \\  SELECT member_id FROM channel_members WHERE channel_id = ?1 AND ?2 = 1
        \\), recipients AS (
        \\  SELECT member_id, 'dm' AS kind FROM dm_members
        \\  UNION ALL
        \\  SELECT mm.value, 'mention' FROM json_each(?3) mm
        \\  WHERE NOT EXISTS (SELECT 1 FROM dm_members d WHERE d.member_id = mm.value)
        \\)
        \\SELECT t.id, m.id, r.kind, o.slug, t.channel, t.value FROM recipients r
        \\JOIN members m ON m.id = r.member_id AND m.kind = 'human' AND m.id <> ?4
        \\JOIN notify_targets t ON t.member_id = m.id
        \\LEFT JOIN notify_prefs p ON p.member_id = m.id AND p.channel = t.channel AND p.kind = r.kind
        \\JOIN orgs o ON o.id = ?5
        \\WHERE COALESCE(p.enabled, t.channel = 'push') = 1 AND
    ++ supported_target_sql ++ " ORDER BY t.created_at, t.id", &.{
        .{ .text = event.channel.id },
        .{ .int = @intFromBool(event.channel.kind == .dm) },
        .{ .text = request.mentions },
        .{ .text = event.message.authorId.? },
        .{ .text = event.channel.orgId },
    });
    defer stmt.finalize();
    var url: ?[]const u8 = null;
    const now = ids.nowMs(request.dispatcher.app.io);
    while (try stmt.step()) {
        const kind = std.meta.stringToEnum(Kind, (try stmt.text(2)) orelse return error.CorruptRow) orelse
            return error.CorruptRow;
        const title = switch (kind) {
            .dm => request.content.titles[0],
            .mention => request.content.titles[1],
            else => return error.CorruptRow,
        };
        if (url == null) {
            url = try request.url((try stmt.text(3)) orelse return error.CorruptRow);
        }
        const target: Target = .{
            .id = (try stmt.text(0)) orelse return error.CorruptRow,
            .member = (try stmt.text(1)) orelse return error.CorruptRow,
            .kind = kind,
            .tag = request.content.tag,
            .channel = try targetChannel(stmt, 4),
        };
        if (!try currentTarget(db, request.arena, stmt, 5, target, now)) continue;
        const reason = request.dispatcher.enqueue(.{
            .target = target,
            .subject_id = event.channel.id,
            .title = title,
            .body = request.content.body,
            .url = url.?,
        }) catch "queue unavailable";
        if (reason) |failure| try writeLog(db, target, .dropped, failure, 0, request.dispatcher.app.io);
    }
}

const browser_target_sql =
    \\ (t.channel = 'push' AND CASE WHEN json_valid(t.value) THEN
    \\   json_type(t.value, '$.kind') IS NULL AND json_type(t.value, '$.secretName') IS NULL
    \\   AND json_type(t.value, '$.endpoint') = 'text' AND json_type(t.value, '$.p256dh') = 'text'
    \\   AND json_type(t.value, '$.auth') = 'text' END)
;
const relay_target_sql =
    \\ (t.channel = 'push' AND CASE WHEN json_valid(t.value) THEN
    \\   json_extract(t.value, '$.kind') = 'mobile_relay'
    \\   AND json_type(t.value, '$.sessionId') = 'text'
    \\   AND json_type(t.value, '$.relayUrl') = 'text'
    \\   AND json_type(t.value, '$.platform') = 'text'
    \\   AND json_type(t.value, '$.appId') = 'text'
    \\   AND json_type(t.value, '$.pushToken') = 'text' END)
;
const push_target_sql = " (" ++ browser_target_sql ++ " OR " ++ relay_target_sql ++ ")";
const supported_target_sql = " (t.channel = 'email' OR " ++ push_target_sql ++ ")";

const instance_admin_seats =
    \\  SELECT (
    \\    SELECT m.id FROM members m JOIN orgs o ON o.id = m.org_id
    \\    WHERE m.user_id = u.id AND m.kind = 'human'
    \\    ORDER BY o.id <> s.run_org, o.created_at, o.id LIMIT 1
    \\  ) FROM scope s CROSS JOIN users u WHERE s.run_org IS NOT NULL AND u.instance_admin = 1
;

const blocked_run_targets_sql =
    \\WITH scope AS (
    \\  SELECT COALESCE(p.org_id, NULLIF(r.org_id, ''), runner.org_id) AS run_org
    \\  FROM runs r
    \\  LEFT JOIN projects p ON p.id = r.project_id
    \\  LEFT JOIN members runner ON runner.id = r.member_id
    \\  WHERE r.id = ?1
    \\), recipients(id) AS (
++ instance_admin_seats ++ "\n)";
const blocked_run_target_joins =
    \\ FROM recipients r JOIN notify_targets t ON t.member_id = r.id
    \\ JOIN notify_prefs p ON p.member_id = t.member_id AND p.channel = t.channel AND p.kind = 'run_blocked' AND p.enabled = 1
    \\ WHERE
++ supported_target_sql;

const approval_targets_sql =
    \\WITH scope AS (
    \\  SELECT COALESCE(p.org_id, runner.org_id, NULLIF(r.org_id, '')) AS run_org,
    \\         CASE WHEN NULLIF(r.member_id, '') IS NOT NULL THEN COALESCE(p.org_id, runner.org_id) END AS deciding_org
    \\  FROM approvals a JOIN runs r ON r.id = a.run_id
    \\  LEFT JOIN projects p ON p.id = r.project_id
    \\  LEFT JOIN members runner ON runner.id = r.member_id
    \\  WHERE a.id = ?1 AND a.status = 'pending' AND a.expires_at > ?2
    \\), recipients AS (
    \\  SELECT m.id FROM scope s JOIN members m ON m.org_id = s.deciding_org
    \\  JOIN users u ON u.id = m.user_id
    \\  WHERE m.kind = 'human' AND m.role IN ('owner', 'admin')
    \\  UNION
++ instance_admin_seats ++ "\n)";
const approval_target_joins =
    \\ FROM recipients r JOIN notify_targets t ON t.member_id = r.id
    \\ LEFT JOIN notify_prefs p ON p.member_id = t.member_id AND p.channel = t.channel AND p.kind = 'approval_requested'
    \\ WHERE COALESCE(p.enabled, 1) = 1 AND
++ supported_target_sql;
const target_address_sql =
    \\ CASE WHEN json_valid(t.value) THEN
    \\   CASE WHEN json_type(t.value, '$.address') = 'text' THEN json_extract(t.value, '$.address') END
    \\ END
;

const NotificationCapture = struct {
    dispatcher: *Dispatcher,
    arena: Allocator,
    subject_id: []const u8,
    body: []const u8,
    url: []const u8,
    tag: []const u8,
};

fn approvalBody(arena: Allocator, event: approvals.View) ![]const u8 {
    var text: Io.Writer.Allocating = .init(arena);
    try text.writer.writeAll(try clip(arena, try logs.redactSecrets(arena, event.command)));
    if (event.reason) |reason| {
        if (reason.len > 0) try text.writer.print("\n{s}", .{try logs.redactSecrets(arena, reason)});
    }
    return text.written();
}

fn approvalTargets(db: sqlite.Db, approval_id: []const u8, now: i64) !sqlite.Stmt {
    return codes.prepared(db, approval_targets_sql ++ " SELECT t.id, t.member_id, t.channel, t.value" ++ approval_target_joins ++
        " ORDER BY t.created_at, t.id", &.{ .{ .text = approval_id }, .{ .int = now } });
}

fn blockedRunTargets(db: sqlite.Db, run_id: []const u8) !sqlite.Stmt {
    return codes.prepared(db, blocked_run_targets_sql ++ " SELECT t.id, t.member_id, t.channel, t.value" ++ blocked_run_target_joins ++
        " ORDER BY t.created_at, t.id", &.{.{ .text = run_id }});
}

fn captureApprovalTargets(db: sqlite.Db, request: NotificationCapture) !void {
    const stmt = try approvalTargets(db, request.subject_id, ids.nowMs(request.dispatcher.app.io));
    defer stmt.finalize();
    try enqueueTargets(db, request, stmt, .approval_requested, "Approval needed");
}

fn captureBlockedRunTargets(db: sqlite.Db, request: NotificationCapture) !void {
    const stmt = try blockedRunTargets(db, request.subject_id);
    defer stmt.finalize();
    try enqueueTargets(db, request, stmt, .run_blocked, "Run blocked");
}

fn enqueueTargets(db: sqlite.Db, request: NotificationCapture, stmt: sqlite.Stmt, kind: Kind, title: []const u8) !void {
    const io = request.dispatcher.app.io;
    const now = ids.nowMs(io);
    while (try stmt.step()) {
        const target: Target = .{
            .id = (try stmt.text(0)) orelse return error.CorruptRow,
            .member = (try stmt.text(1)) orelse return error.CorruptRow,
            .kind = kind,
            .tag = request.tag,
            .channel = try targetChannel(stmt, 2),
        };
        if (!try currentTarget(db, request.arena, stmt, 3, target, now)) continue;
        const reason = request.dispatcher.enqueue(.{
            .target = target,
            .subject_id = request.subject_id,
            .title = title,
            .body = request.body,
            .url = request.url,
        }) catch "queue unavailable";
        if (reason) |failure| try writeLog(db, target, .dropped, failure, 0, io);
    }
}

fn targetChannel(stmt: sqlite.Stmt, column: c_int) !Channel {
    return std.meta.stringToEnum(Channel, (try stmt.text(column)) orelse return error.CorruptRow) orelse error.CorruptRow;
}

const DeliveryLookup = struct { arena: Allocator, delivery: Delivery, now: i64 };

fn approvalValue(db: sqlite.Db, lookup: DeliveryLookup, comptime selected: []const u8) !?[]const u8 {
    const delivery = lookup.delivery;
    const stmt = try codes.prepared(db, approval_targets_sql ++ " SELECT " ++ selected ++ approval_target_joins ++
        " AND t.id = ?3 AND t.member_id = ?4 AND t.channel = ?5", &.{
        .{ .text = delivery.subject_id },
        .{ .int = lookup.now },
        .{ .text = delivery.target.id },
        .{ .text = delivery.target.member },
        .{ .text = @tagName(delivery.target.channel) },
    });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return stmt.textAlloc(lookup.arena, 0);
}

fn blockedRunValue(db: sqlite.Db, lookup: DeliveryLookup, comptime selected: []const u8) !?[]const u8 {
    const delivery = lookup.delivery;
    const stmt = try codes.prepared(db, blocked_run_targets_sql ++ " SELECT " ++ selected ++ blocked_run_target_joins ++
        " AND t.id = ?2 AND t.member_id = ?3 AND t.channel = ?4", &.{
        .{ .text = delivery.subject_id },
        .{ .text = delivery.target.id },
        .{ .text = delivery.target.member },
        .{ .text = @tagName(delivery.target.channel) },
    });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return stmt.textAlloc(lookup.arena, 0);
}

fn deliveryAddress(db: sqlite.Db, lookup: DeliveryLookup) !?[]const u8 {
    return deliveryValue(db, lookup, target_address_sql);
}

const PushValue = struct { raw: []const u8, value: std.json.Value, relay: bool };

fn authorizedPush(db: sqlite.Db, arena: Allocator, raw: []const u8, member: []const u8, now: i64) !?PushValue {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{ .duplicate_field_behavior = .use_last });
    if (value != .object) return null;
    if (value.object.get("kind")) |kind| {
        if (kind != .string or !std.mem.eql(u8, kind.string, "mobile_relay")) return null;
        const session = value.object.get("sessionId") orelse return null;
        if (session != .string or !try mobile_routes.relaySessionActive(db, member, session.string, now)) return null;
        return .{ .raw = raw, .value = value, .relay = true };
    }
    return .{ .raw = raw, .value = value, .relay = false };
}

fn currentTarget(db: sqlite.Db, arena: Allocator, stmt: sqlite.Stmt, column: c_int, target: Target, now: i64) !bool {
    if (target.channel == .email) return true;
    const raw = (try stmt.text(column)) orelse return false;
    return (try authorizedPush(db, arena, raw, target.member, now)) != null;
}

fn pushValue(db: sqlite.Db, lookup: DeliveryLookup) !?PushValue {
    const raw = (try deliveryValue(db, lookup, "t.value")) orelse return null;
    return authorizedPush(db, lookup.arena, raw, lookup.delivery.target.member, lookup.now);
}

const RelayDelivery = struct {
    app: *App,
    lookup: DeliveryLookup,
    raw: []const u8,

    fn authorize(context: *const anyopaque) !bool {
        const self: *const RelayDelivery = @ptrCast(@alignCast(context));
        var lookup = self.lookup;
        lookup.now = ids.nowMs(self.app.io);
        const current = try codes.run(self.app, lookup, pushValue) orelse return false;
        return current.relay and std.mem.eql(u8, current.raw, self.raw);
    }
};

const PrunePush = struct { id: []const u8, member: []const u8, value: []const u8 };

fn deleteCurrentPush(db: sqlite.Db, target: PrunePush) !bool {
    return db.durableTransaction(target, removeExactPush);
}

fn removeExactPush(target: PrunePush, db: sqlite.Db) !bool {
    const stmt = try codes.prepared(db, "DELETE FROM notify_targets AS t WHERE id = ? AND member_id = ? AND value = ? AND " ++ push_target_sql ++ " RETURNING id", &.{
        .{ .text = target.id },
        .{ .text = target.member },
        .{ .text = target.value },
    });
    defer stmt.finalize();
    if (!try stmt.step()) return false;
    _ = try stmt.step();
    return true;
}

fn deliveryValue(db: sqlite.Db, lookup: DeliveryLookup, comptime selected: []const u8) !?[]const u8 {
    const delivery = lookup.delivery;
    switch (delivery.target.kind) {
        .approval_requested => return approvalValue(db, lookup, selected),
        .run_blocked => return blockedRunValue(db, lookup, selected),
        .dm, .mention => {},
    }
    const stmt = try codes.prepared(db, "SELECT " ++ selected ++
        \\ FROM notify_targets t JOIN members m ON m.id = t.member_id AND m.kind = 'human'
        \\JOIN channels c ON c.id = ? AND (c.kind = 'project' OR c.org_id = m.org_id)
        \\LEFT JOIN notify_prefs p ON p.member_id = t.member_id AND p.channel = t.channel AND p.kind = ?2
        \\WHERE t.id = ?3 AND t.member_id = ?4 AND t.channel = ?5 AND COALESCE(p.enabled, t.channel = 'push') = 1 AND
    ++ supported_target_sql, &.{
        .{ .text = delivery.subject_id },
        .{ .text = @tagName(delivery.target.kind) },
        .{ .text = delivery.target.id },
        .{ .text = delivery.target.member },
        .{ .text = @tagName(delivery.target.channel) },
    });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    if (try chat.channelAccess(db, lookup.arena, delivery.target.member, delivery.subject_id) == .none) return null;
    return stmt.textAlloc(lookup.arena, 0);
}

test "chat email quota expires on the same sliding-window boundary as Bun" {
    var quota: Quota = .{};
    for (0..max_per_member) |_| try std.testing.expect(quota.admit(100));
    try std.testing.expect(!quota.admit(100 + window_ms - 1));
    try std.testing.expect(quota.admit(100 + window_ms));
    try std.testing.expect(!quota.expired(100 + window_ms));
    try std.testing.expect(quota.expired(100 + window_ms * 2));
}

test "approval email uses current authorized recipients and targets" {
    const testing = std.testing;
    const Fixture = @import("../auth/fixture.zig").Fixture;
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    try fixture.addUser("local", true);
    try fixture.addUser("remote", true);
    try fixture.addUser("owner", false);
    try fixture.addUser("optout", false);
    try fixture.addUser("outside", false);
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES
        \\ ('project-org', 'project', 'Project', 20),
        \\ ('older-a', 'older-a', 'Older A', 10),
        \\ ('older-b', 'older-b', 'Older B', 10);
        \\INSERT INTO members (id, org_id, kind, user_id, agent_id, handle, display_name, role, created_at) VALUES
        \\ ('local-project', 'project-org', 'human', 'local', NULL, 'local', 'Local', 'admin', 1),
        \\ ('local-old', 'older-a', 'human', 'local', NULL, 'local', 'Local', 'viewer', 1),
        \\ ('remote-a', 'older-a', 'human', 'remote', NULL, 'remote', 'Remote', 'viewer', 1),
        \\ ('remote-b', 'older-b', 'human', 'remote', NULL, 'remote', 'Remote', 'viewer', 1),
        \\ ('owner-seat', 'project-org', 'human', 'owner', NULL, 'owner', 'Owner', 'owner', 1),
        \\ ('optout-seat', 'project-org', 'human', 'optout', NULL, 'optout', 'Optout', 'admin', 1),
        \\ ('outside-seat', 'older-a', 'human', 'outside', NULL, 'outside', 'Outside', 'owner', 1),
        \\ ('runner', 'older-a', 'agent', NULL, 'codex', 'runner', 'Runner', 'member', 1);
        \\INSERT INTO projects (id, org_id, key, name, created_at)
        \\ VALUES ('project', 'project-org', 'fixture', 'Fixture', 1);
        \\INSERT INTO runs (id, agent_id, repo, prompt, state, created_at, member_id, project_id, org_id) VALUES
        \\ ('r', 'codex', '/tmp', '', 'running', 1, 'runner', 'project', 'older-a'),
        \\ ('unowned', 'codex', '/tmp', '', 'running', 1, NULL, NULL, NULL);
        \\INSERT INTO approvals (id, run_id, action, l1, status, created_at, expires_at) VALUES
        \\ ('ap', 'r', '{}', '{}', 'pending', 1, 100),
        \\ ('orphan', 'missing', '{}', '{}', 'pending', 1, 100),
        \\ ('unowned', 'unowned', '{}', '{}', 'pending', 1, 100);
        \\INSERT INTO notify_targets (id, member_id, channel, value, created_at)
        \\ SELECT id, id, 'email', json_object('address', id || '@example.test'), 1 FROM members WHERE kind = 'human';
        \\INSERT INTO notify_prefs VALUES ('optout-seat', 'email', 'approval_requested', 0);
    );
    {
        const stmt = try approvalTargets(fixture.db, "ap", 99);
        defer stmt.finalize();
        for ([_][]const u8{ "local-project", "owner-seat", "remote-a" }) |member| {
            try testing.expect(try stmt.step());
            try testing.expectEqualStrings(member, (try stmt.text(1)).?);
        }
        try testing.expect(!try stmt.step());
    }
    for ([_][]const u8{ "orphan", "unowned" }) |approval_id| {
        const stmt = try approvalTargets(fixture.db, approval_id, 99);
        defer stmt.finalize();
        try testing.expect(!try stmt.step());
    }
    try fixture.run("UPDATE runs SET project_id = NULL, org_id = 'project-org' WHERE id = 'r'");
    {
        const stmt = try approvalTargets(fixture.db, "ap", 99);
        defer stmt.finalize();
        for ([_][]const u8{ "local-old", "outside-seat", "remote-a" }) |member| {
            try testing.expect(try stmt.step());
            try testing.expectEqualStrings(member, (try stmt.text(1)).?);
        }
        try testing.expect(!try stmt.step());
    }
    try fixture.run("UPDATE runs SET project_id = 'project', org_id = 'older-a' WHERE id = 'r'");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var lookup: DeliveryLookup = .{
        .arena = arena.allocator(),
        .now = 99,
        .delivery = .{
            .subject_id = "ap",
            .target = .{ .id = "owner-seat", .member = "owner-seat", .kind = .approval_requested, .tag = "approval:ap" },
            .title = "",
            .body = "",
        },
    };
    try fixture.run("UPDATE approvals SET expires_at = 9999999999999 WHERE id = 'ap'");
    var dispatcher: Dispatcher = .{ .app = &fixture.app, .keys = null, .stopping = true };
    dispatcher.approval(arena.allocator(), "http://127.0.0.1:23456", .{
        .id = "ap",
        .runId = "r",
        .command = "",
        .reason = null,
        .status = .pending,
        .decidedBy = null,
        .createdAt = 1,
        .expiresAt = 9999999999999,
        .decidedAt = null,
    });
    {
        const stmt = try fixture.db.prepare("SELECT COUNT(*) FROM notify_log WHERE kind = 'approval_requested' AND status = 'dropped' AND reason = 'stopped' AND tag = 'approval:ap'");
        defer stmt.finalize();
        try testing.expect(try stmt.step());
        try testing.expectEqual(@as(i64, 3), stmt.int(0));
    }
    try fixture.run("UPDATE approvals SET expires_at = 100 WHERE id = 'ap'");
    try testing.expectEqualStrings("owner-seat@example.test", (try deliveryAddress(fixture.db, lookup)).?);
    try fixture.run("UPDATE notify_targets SET value = '{\"address\":\"changed@example.test\"}' WHERE id = 'owner-seat'");
    try testing.expectEqualStrings("changed@example.test", (try deliveryAddress(fixture.db, lookup)).?);
    try fixture.run("INSERT INTO notify_prefs VALUES ('owner-seat', 'email', 'approval_requested', 0)");
    try testing.expectEqual(null, try deliveryAddress(fixture.db, lookup));
    try fixture.run("UPDATE notify_prefs SET enabled = 1 WHERE member_id = 'owner-seat'");
    try fixture.run("UPDATE members SET role = 'member' WHERE id = 'owner-seat'");
    try testing.expectEqual(null, try deliveryAddress(fixture.db, lookup));
    try fixture.run("UPDATE members SET role = 'owner' WHERE id = 'owner-seat'");
    lookup.now = 100;
    try testing.expectEqual(null, try deliveryAddress(fixture.db, lookup));
    lookup.now = 99;
    try fixture.run("UPDATE runs SET member_id = NULL WHERE id = 'r'");
    try testing.expectEqual(null, try deliveryAddress(fixture.db, lookup));
    lookup.delivery.target.id = "local-project";
    lookup.delivery.target.member = "local-project";
    try testing.expectEqualStrings("local-project@example.test", (try deliveryAddress(fixture.db, lookup)).?);
    try fixture.run("UPDATE users SET instance_admin = 0 WHERE id = 'local'");
    try testing.expectEqual(null, try deliveryAddress(fixture.db, lookup));
}

test "approval email redacts command and reason before adding the server link" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const body = try approvalBody(arena.allocator(), .{
        .id = "a/b",
        .runId = "r",
        .command = "run PASSWORD=private-example",
        .reason = "reason token=other-example",
        .status = .pending,
        .decidedBy = null,
        .createdAt = 1,
        .expiresAt = 100,
        .decidedAt = null,
    });
    const delivery: Delivery = .{
        .target = undefined,
        .subject_id = "a/b",
        .title = "Approval needed",
        .body = body,
        .url = try eventUrl(arena.allocator(), "http://127.0.0.1:23456", "/#/approvals/", "a/b"),
    };
    try std.testing.expectEqualStrings(
        "run PASSWORD=[REDACTED:secret]\nreason token=[REDACTED:secret]\n\nhttp://127.0.0.1:23456/#/approvals/a%2Fb",
        try delivery.emailBody(arena.allocator()),
    );
}

test "approval and blocked run email require encryption before attempting a remote relay" {
    const testing = std.testing;
    const Fixture = @import("../auth/fixture.zig").Fixture;
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    try fixture.run(
        \\INSERT INTO notify_settings (key, value) VALUES
        \\ ('email.host', 'relay.example.test'), ('email.port', '25'),
        \\ ('email.security', 'none'), ('email.from', 'harness@example.test');
    );
    var dispatcher: Dispatcher = .{ .app = &fixture.app, .keys = null };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var delivery: Delivery = .{
        .target = .{ .id = "missing", .member = "missing", .kind = .approval_requested, .tag = "approval:missing" },
        .subject_id = "missing",
        .title = "Approval needed",
        .body = "fixture",
    };
    const result = try dispatcher.attempt(arena.allocator(), delivery);
    try testing.expect(!result.ok and !result.retry);
    try testing.expectEqualStrings("approval email requires tls or starttls for a remote relay", result.reason.?);

    delivery.target.kind = .run_blocked;
    const blocked = try dispatcher.attempt(arena.allocator(), delivery);
    try testing.expect(!blocked.ok and !blocked.retry);
    try testing.expectEqualStrings("blocked run email requires tls or starttls for a remote relay", blocked.reason.?);
}

test "blocked run email requires the selected instance admin seat and its current opt-in" {
    const testing = std.testing;
    const Fixture = @import("../auth/fixture.zig").Fixture;
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    try fixture.addUser("instance", true);
    try fixture.addUser("owner", false);
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES
        \\ ('project-org', 'project', 'Project', 20), ('runner-org', 'runner', 'Runner', 10), ('stored-org', 'stored', 'Stored', 30);
        \\INSERT INTO members (id, org_id, kind, user_id, agent_id, handle, display_name, role, created_at) VALUES
        \\ ('project-seat', 'project-org', 'human', 'instance', NULL, 'instance', 'Instance', 'member', 1),
        \\ ('runner-seat', 'runner-org', 'human', 'instance', NULL, 'instance', 'Instance', 'member', 1),
        \\ ('stored-seat', 'stored-org', 'human', 'instance', NULL, 'instance', 'Instance', 'member', 1),
        \\ ('owner-seat', 'project-org', 'human', 'owner', NULL, 'owner', 'Owner', 'owner', 1),
        \\ ('runner', 'runner-org', 'agent', NULL, 'codex', 'runner', 'Runner', 'member', 1);
        \\INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('project', 'project-org', 'fixture', 'Fixture', 1);
        \\INSERT INTO runs (id, agent_id, repo, prompt, state, created_at, member_id, project_id, org_id)
        \\ VALUES ('r', 'codex', '/tmp', '', 'running', 1, 'runner', 'project', 'stored-org');
        \\INSERT INTO notify_targets (id, member_id, channel, value, created_at)
        \\ SELECT id, id, 'email', json_object('address', id || '@example.test'), 1 FROM members WHERE kind = 'human';
        \\INSERT INTO notify_prefs VALUES
        \\ ('owner-seat', 'email', 'run_blocked', 1), ('runner-seat', 'email', 'run_blocked', 1), ('stored-seat', 'email', 'run_blocked', 1);
    );
    {
        const stmt = try blockedRunTargets(fixture.db, "r");
        defer stmt.finalize();
        try testing.expect(!try stmt.step());
    }
    try fixture.run("INSERT INTO notify_prefs VALUES ('project-seat', 'email', 'run_blocked', 1)");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var dispatcher: Dispatcher = .{ .app = &fixture.app, .keys = null, .stopping = true };
    const origin = "http://127.0.0.1:23456";
    dispatcher.runEvent(arena.allocator(), origin, .{ .run_id = "r", .kind = .guard, .body = "blocked: guard_denied" });
    dispatcher.runEvent(arena.allocator(), origin, .{ .run_id = "r", .kind = .run, .body = "completed" });
    dispatcher.runEvent(arena.allocator(), origin, .{ .run_id = "r", .kind = .run, .body = "blocked: guard_denied" });
    {
        const stmt = try fixture.db.prepare("SELECT member_id FROM notify_log WHERE kind = 'run_blocked' AND status = 'dropped' AND tag = 'run:r'");
        defer stmt.finalize();
        try testing.expect(try stmt.step());
        try testing.expectEqualStrings("project-seat", (try stmt.text(0)).?);
        try testing.expect(!try stmt.step());
    }
    var lookup: DeliveryLookup = .{
        .arena = arena.allocator(),
        .now = 0,
        .delivery = .{
            .subject_id = "r",
            .target = .{ .id = "project-seat", .member = "project-seat", .kind = .run_blocked, .tag = "run:r" },
            .title = "",
            .body = "",
        },
    };
    try testing.expectEqualStrings("project-seat@example.test", (try deliveryAddress(fixture.db, lookup)).?);
    try fixture.run("UPDATE runs SET project_id = NULL WHERE id = 'r'");
    try testing.expectEqual(null, try deliveryAddress(fixture.db, lookup));
    lookup.delivery.target.id = "stored-seat";
    lookup.delivery.target.member = "stored-seat";
    try testing.expectEqualStrings("stored-seat@example.test", (try deliveryAddress(fixture.db, lookup)).?);
    try fixture.run("UPDATE runs SET org_id = NULL WHERE id = 'r'");
    try testing.expectEqual(null, try deliveryAddress(fixture.db, lookup));
    lookup.delivery.target.id = "runner-seat";
    lookup.delivery.target.member = "runner-seat";
    try testing.expectEqualStrings("runner-seat@example.test", (try deliveryAddress(fixture.db, lookup)).?);
    try fixture.run("UPDATE users SET instance_admin = 0 WHERE id = 'instance'");
    try testing.expectEqual(null, try deliveryAddress(fixture.db, lookup));
}

test "browser push checks live preferences and preserves refreshed and mobile targets" {
    const testing = std.testing;
    const Fixture = @import("../auth/fixture.zig").Fixture;
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    try fixture.addUser("admin", true);
    const browser = "{\"endpoint\":\"https://push.example.test/old\",\"p256dh\":\"key\",\"auth\":\"auth\"}";
    const refreshed = "{\"endpoint\":\"https://push.example.test/new\",\"p256dh\":\"key\",\"auth\":\"auth\"}";
    const mobile = "{\"kind\":\"mobile_relay\",\"endpoint\":\"https://push.example.test/relay\",\"p256dh\":\"key\",\"auth\":\"auth\"}";
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1);
        \\INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
        \\ VALUES ('seat', 'org', 'human', 'admin', 'admin', 'Admin', 'owner', 1);
        \\INSERT INTO runs (id, agent_id, repo, prompt, state, created_at, org_id, member_id)
        \\ VALUES ('r', 'codex', '/tmp', '', 'running', 1, 'org', 'seat');
        \\INSERT INTO approvals (id, run_id, action, l1, status, created_at, expires_at)
        \\ VALUES ('a', 'r', '{}', '{}', 'pending', 1, 100);
        \\INSERT INTO notify_targets (id, member_id, channel, value, created_at) VALUES
    ++ " ('browser', 'seat', 'push', '" ++ browser ++ "', 1), ('mobile', 'seat', 'push', '" ++ mobile ++ "', 1)");
    {
        const stmt = try approvalTargets(fixture.db, "a", 99);
        defer stmt.finalize();
        try testing.expect(try stmt.step());
        try testing.expectEqualStrings("browser", (try stmt.text(0)).?);
        try testing.expect(!try stmt.step());
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var lookup: DeliveryLookup = .{
        .arena = arena.allocator(),
        .now = 99,
        .delivery = .{
            .subject_id = "a",
            .target = .{ .id = "browser", .member = "seat", .kind = .approval_requested, .channel = .push, .tag = "approval:a" },
            .title = "",
            .body = "",
        },
    };
    const stored = (try pushValue(fixture.db, lookup)).?.raw;
    try testing.expectEqualStrings(browser, stored);
    try fixture.run("INSERT INTO notify_prefs VALUES ('seat', 'push', 'approval_requested', 0)");
    try testing.expectEqual(null, try pushValue(fixture.db, lookup));
    lookup.delivery.subject_id = "r";
    lookup.delivery.target.kind = .run_blocked;
    try testing.expectEqual(null, try pushValue(fixture.db, lookup));
    try fixture.run("INSERT INTO notify_prefs VALUES ('seat', 'push', 'run_blocked', 1)");
    try fixture.run("UPDATE notify_targets SET value = '" ++ refreshed ++ "' WHERE id = 'browser'");
    try testing.expect(!try deleteCurrentPush(fixture.db, .{ .id = "browser", .member = "seat", .value = stored }));
    try testing.expectEqualStrings(refreshed, (try pushValue(fixture.db, lookup)).?.raw);
    try testing.expect(!try deleteCurrentPush(fixture.db, .{ .id = "mobile", .member = "seat", .value = mobile }));
    const check = try fixture.db.prepare("SELECT value FROM notify_targets WHERE id = 'mobile'");
    defer check.finalize();
    try testing.expect(try check.step());
    try testing.expectEqualStrings(mobile, (try check.text(0)).?);
    try testing.expect(try deleteCurrentPush(fixture.db, .{ .id = "browser", .member = "seat", .value = refreshed }));
    try testing.expectEqual(null, try pushValue(fixture.db, lookup));
}

test "full browser push queue leaves SMTP admission available" {
    const testing = std.testing;
    const Fixture = @import("../auth/fixture.zig").Fixture;
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var dispatcher: Dispatcher = .{ .app = &fixture.app, .keys = null };
    defer dispatcher.shutdown();
    var delivery: Delivery = .{
        .target = .{ .id = "test", .member = "test", .kind = .mention, .channel = .push, .tag = "message:test" },
        .subject_id = "test",
        .title = "",
        .body = "",
    };
    const push = dispatcher.queues.getPtr(.push);
    push.jobs = @splat(.{
        .storage = .init(testing.allocator),
        .delivery = delivery,
        .due = 0,
        .running = true,
    });
    defer push.jobs = @splat(null);
    try testing.expectEqualStrings("queue full", (try dispatcher.enqueue(delivery)).?);
    try testing.expectEqual(@as(usize, 0), push.workers);
    delivery.target.channel = .email;
    try testing.expectEqual(null, try dispatcher.enqueue(delivery));
    try testing.expect(dispatcher.queues.getPtr(.email).workers > 0);
}
