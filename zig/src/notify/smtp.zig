const std = @import("std");
const Io = std.Io;
const Tls = std.crypto.tls.Client;
const Allocator = std.mem.Allocator;

pub const Request = struct {
    host: []const u8,
    port: u16,
    security: enum { starttls, tls, none },
    user: ?[]const u8,
    password: ?[]const u8,
    from: []const u8,
    to: []const u8,
    subject: []const u8,
    text: []const u8,
};

pub const Result = struct {
    ok: bool,
    retry: bool = false,
    reason: ?[]const u8 = null,
};

const max_reply_line = 512;
const max_reply_lines = 100;

pub fn send(arena: Allocator, io: Io, request: Request) Io.Cancelable!Result {
    try io.checkCancel();
    if (validate(request)) |reason| return fail(reason);
    const auth = authToken(arena, request) catch return fail("smtp failed");
    defer if (auth) |token| std.crypto.secureZero(u8, token);
    const subject = headerValue(arena, request.subject) catch return fail("smtp failed");
    const stream = connect(io, request) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.InvalidHostName, error.NameTooLong => fail("cannot connect"),
        else => .{ .ok = false, .retry = true, .reason = "cannot connect" },
    };
    defer stream.close(io);

    var input: [Tls.min_buffer_len]u8 = undefined;
    var output: [Tls.min_buffer_len]u8 = undefined;
    var link: Link = .{
        .input = stream.reader(io, &input),
        .output = stream.writer(io, &output),
    };
    link.deliver(arena, io, request, subject, auth) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        if (link.input.err) |read_err| if (read_err == error.Canceled) return error.Canceled;
        if (link.output.err) |write_err| if (write_err == error.Canceled) return error.Canceled;
        const reason = switch (err) {
            error.AuthenticationRejected => std.fmt.allocPrint(arena, "SMTP authentication failed ({d})", .{link.reply_code}) catch "SMTP authentication failed",
            error.UnexpectedReply => std.fmt.allocPrint(arena, "server said {d}", .{link.reply_code}) catch "server rejected the message",
            error.MalformedReply => "malformed server reply",
            error.EndOfStream => "connection closed",
            error.ReadFailed, error.WriteFailed => "connection error",
            error.TlsHandshakeFailed => "TLS handshake failed",
            else => "smtp failed",
        };
        const retry = switch (err) {
            error.AuthenticationRejected, error.UnexpectedReply => link.reply_code >= 400 and link.reply_code < 500,
            error.MalformedReply, error.EndOfStream, error.ReadFailed, error.WriteFailed => true,
            else => false,
        };
        return .{ .ok = false, .retry = retry, .reason = reason };
    };
    return .{ .ok = true };
}

fn fail(reason: []const u8) Result {
    return .{ .ok = false, .reason = reason };
}

fn hasBreaks(value: []const u8) bool {
    return std.mem.findAny(u8, value, "\r\n\x00") != null;
}

fn plainAddress(value: []const u8) bool {
    if (std.mem.findScalar(u8, value, '@') == null) return false;
    const utf8 = std.unicode.Utf8View.init(value) catch return false;
    var points = utf8.iterator();
    while (points.nextCodepoint()) |point| switch (point) {
        0...32, '<', '>', 127, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => return false,
        else => {},
    };
    return true;
}

fn present(value: ?[]const u8) bool {
    return if (value) |bytes| bytes.len != 0 else false;
}

pub fn loopback(host: []const u8) bool {
    return std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "::1");
}

fn validate(request: Request) ?[]const u8 {
    if (hasBreaks(request.from)) return "from contains a line break";
    if (!plainAddress(request.from)) return "from is not a plain address";
    if (hasBreaks(request.to)) return "to contains a line break";
    if (!plainAddress(request.to)) return "to is not a plain address";
    if (hasBreaks(request.subject)) return "subject contains a line break";
    if (hasBreaks(request.user orelse "")) return "user contains a line break";
    if (std.mem.findScalar(u8, request.password orelse "", 0) != null) return "password contains a NUL";
    if (request.security == .none and present(request.user) and present(request.password) and !loopback(request.host))
        return "refusing to send the password in clear text; use tls or starttls";
    return null;
}

fn connect(io: Io, request: Request) !Io.net.Stream {
    const options: Io.net.IpAddress.ConnectOptions = .{ .mode = .stream, .protocol = .tcp, .timeout = .none };
    if (std.mem.eql(u8, request.host, "localhost")) {
        const ipv4 = Io.net.IpAddress.parse("127.0.0.1", request.port) catch unreachable;
        return ipv4.connect(io, options) catch |err| switch (err) {
            error.ConnectionRefused => (Io.net.IpAddress.parse("::1", request.port) catch unreachable).connect(io, options),
            else => err,
        };
    }
    if (Io.net.IpAddress.parse(request.host, request.port)) |ip| {
        return ip.connect(io, options);
    } else |_| {
        const name = try Io.net.HostName.init(request.host);
        return name.connect(io, request.port, options);
    }
}

fn base64(arena: Allocator, value: []const u8) ![]const u8 {
    const encoder = std.base64.standard.Encoder;
    return encoder.encode(try arena.alloc(u8, encoder.calcSize(value.len)), value);
}

fn authToken(arena: Allocator, request: Request) !?[]u8 {
    if (!present(request.user) or !present(request.password)) return null;
    const data = try std.mem.concat(arena, u8, &.{ "\x00", request.user.?, "\x00", request.password.? });
    defer std.crypto.secureZero(u8, data);
    const encoder = std.base64.standard.Encoder;
    const token = try arena.alloc(u8, encoder.calcSize(data.len));
    _ = encoder.encode(token, data);
    return token;
}

fn headerValue(arena: Allocator, value: []const u8) ![]const u8 {
    for (value) |byte| {
        if (byte < 32 or byte > 126) {
            return std.fmt.allocPrint(arena, "=?UTF-8?B?{s}?=", .{try base64(arena, value)});
        }
    }
    return value;
}

const Link = struct {
    input: Io.net.Stream.Reader,
    output: Io.net.Stream.Writer,
    tls: ?Tls = null,
    tls_input: [Tls.min_buffer_len]u8 = undefined,
    tls_output: [Tls.min_buffer_len]u8 = undefined,
    reply_code: u16 = 0,

    fn deliver(link: *Link, arena: Allocator, io: Io, request: Request, subject: []const u8, auth: ?[]const u8) !void {
        if (request.security == .tls) try link.upgrade(arena, io, request.host);
        try link.expect(220);
        try link.command("EHLO harness.local", 250);
        if (request.security == .starttls) {
            try link.command("STARTTLS", 220);
            try link.upgrade(arena, io, request.host);
            try link.command("EHLO harness.local", 250);
        }
        if (auth) |token| {
            try link.writer().print("AUTH PLAIN {s}\r\n", .{token});
            try link.flush();
            link.expect(235) catch |err| return if (err == error.UnexpectedReply) error.AuthenticationRejected else err;
        }
        try link.writer().print("MAIL FROM:<{s}>\r\n", .{request.from});
        try link.flush();
        try link.expect(250);
        try link.writer().print("RCPT TO:<{s}>\r\n", .{request.to});
        try link.flush();
        try link.expect(250);
        try link.command("DATA", 354);
        try writeMessage(link.writer(), io, request, subject);
        try link.flush();
        try link.expect(250);
        link.writer().writeAll("QUIT\r\n") catch return;
        if (link.tls) |*tls| tls.end() catch return;
        link.output.interface.flush() catch {};
    }

    fn upgrade(link: *Link, arena: Allocator, io: Io, host: []const u8) !void {
        if (link.input.interface.bufferedLen() != 0) return error.MalformedReply;
        var bundle: std.crypto.Certificate.Bundle = .empty;
        defer bundle.deinit(arena);
        const now = Io.Clock.real.now(io);
        bundle.rescan(arena, io, now) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            else => error.TlsHandshakeFailed,
        };
        var trust_lock: Io.RwLock = .init;
        var entropy: [Tls.Options.entropy_len]u8 = undefined;
        io.randomSecure(&entropy) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            else => error.TlsHandshakeFailed,
        };
        defer std.crypto.secureZero(u8, &entropy);
        link.tls = Tls.init(&link.input.interface, &link.output.interface, .{
            .host = .{ .explicit = host },
            .ca = .{ .bundle = .{ .gpa = arena, .io = io, .lock = &trust_lock, .bundle = &bundle } },
            .read_buffer = &link.tls_input,
            .write_buffer = &link.tls_output,
            .entropy = &entropy,
            .realtime_now = now,
        }) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            else => error.TlsHandshakeFailed,
        };
    }

    fn writer(link: *Link) *Io.Writer {
        if (link.tls) |*tls| return &tls.writer;
        return &link.output.interface;
    }

    fn reader(link: *Link) *Io.Reader {
        if (link.tls) |*tls| return &tls.reader;
        return &link.input.interface;
    }

    fn flush(link: *Link) !void {
        if (link.tls) |*tls| try tls.writer.flush();
        try link.output.interface.flush();
    }

    fn command(link: *Link, line: []const u8, expected: u16) !void {
        try link.writer().print("{s}\r\n", .{line});
        try link.flush();
        try link.expect(expected);
    }

    fn expect(link: *Link, expected: u16) !void {
        link.reply_code = try readReply(link.reader());
        if (link.reply_code != expected) return error.UnexpectedReply;
    }
};

fn readReply(reader: *Io.Reader) !u16 {
    var code: ?u16 = null;
    var line_count: usize = 0;
    while (line_count < max_reply_lines) : (line_count += 1) {
        const line = reader.takeDelimiterInclusive('\n') catch |err| return switch (err) {
            error.StreamTooLong => error.MalformedReply,
            else => err,
        };
        if (line.len < 5 or line.len > max_reply_line or line[line.len - 2] != '\r') return error.MalformedReply;
        for (line[0..3]) |byte| if (!std.ascii.isDigit(byte)) return error.MalformedReply;
        const value = std.fmt.parseInt(u16, line[0..3], 10) catch return error.MalformedReply;
        if (code != null and value != code.?) return error.MalformedReply;
        code = value;
        if (line.len == 5 or line[3] == ' ') return value;
        if (line[3] != '-') return error.MalformedReply;
    }
    return error.MalformedReply;
}

fn writeDate(writer: *Io.Writer, now: Io.Timestamp) !void {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, now.toSeconds())) };
    const days = epoch.getEpochDay();
    const year = days.calculateYearDay();
    const date = year.calculateMonthDay();
    const time = epoch.getDaySeconds();
    const weekdays = [_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    try writer.print("Date: {s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} +0000\r\n", .{
        weekdays[days.day % 7], date.day_index + 1,        months[date.month.numeric() - 1], year.year,
        time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    });
}

fn writeMessage(writer: *Io.Writer, io: Io, request: Request, subject: []const u8) !void {
    const now = Io.Clock.real.now(io);
    var random: [16]u8 = undefined;
    io.random(&random);
    var mailbox = std.mem.splitScalar(u8, request.from, '@');
    _ = mailbox.next();
    const domain = mailbox.next().?;
    try writer.print("From: {s}\r\nTo: {s}\r\nSubject: {s}\r\n", .{ request.from, request.to, subject });
    try writeDate(writer, now);
    try writer.print("Message-ID: <{x}@{s}>\r\n", .{ &random, domain });
    try writer.writeAll("MIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: 8bit\r\n\r\n");

    var remaining = request.text;
    while (true) {
        const end = std.mem.findAny(u8, remaining, "\r\n") orelse remaining.len;
        const line = remaining[0..end];
        if (std.mem.startsWith(u8, line, ".")) try writer.writeByte('.');
        try writer.writeAll(line);
        try writer.writeAll("\r\n");
        if (end == remaining.len) break;
        const separator: usize = if (std.mem.startsWith(u8, remaining[end..], "\r\n")) 2 else 1;
        remaining = remaining[end + separator ..];
    }
    try writer.writeAll(".\r\n");
}

const test_request: Request = .{
    .host = "localhost",
    .port = 0,
    .security = .none,
    .user = "test-user",
    .password = "test-password",
    .from = "from@example.test",
    .to = "to@example.test",
    .subject = "héllo",
    .text = ".first\r\n.\rsecond\n",
};

test "SMTP validates mail and rejects noncanonical clear-text credential destinations before connecting" {
    var request = test_request;
    const allocator = std.testing.allocator;
    request.to = "victim@example.test\r\nDATA";
    try std.testing.expect(!(try send(allocator, std.testing.io, request)).retry);
    try std.testing.expectEqualStrings("to contains a line break", (try send(allocator, std.testing.io, request)).reason.?);
    request = test_request;
    request.subject = "test\x00";
    try std.testing.expectEqualStrings("subject contains a line break", (try send(allocator, std.testing.io, request)).reason.?);
    request = test_request;
    request.user = "test-user\nAUTH";
    try std.testing.expectEqualStrings("user contains a line break", (try send(allocator, std.testing.io, request)).reason.?);
    request = test_request;
    request.host = "localhost.";
    try std.testing.expectEqualStrings("refusing to send the password in clear text; use tls or starttls", (try send(allocator, std.testing.io, request)).reason.?);
}

test "SMTP accepts multiline replies and rejects inconsistent, oversized or unbounded replies" {
    var good: Io.Reader = .fixed("250-first\r\n250 last\r\n");
    try std.testing.expectEqual(@as(u16, 250), try readReply(&good));
    var inconsistent: Io.Reader = .fixed("250-first\r\n220 wrong\r\n");
    try std.testing.expectError(error.MalformedReply, readReply(&inconsistent));
    const padding: [max_reply_line]u8 = @splat('x');
    var oversized: Io.Reader = .fixed("250 " ++ padding ++ "\r\n");
    try std.testing.expectError(error.MalformedReply, readReply(&oversized));
    const continuation = "250-continue\r\n";
    var lines: [continuation.len * max_reply_lines]u8 = undefined;
    for (0..max_reply_lines) |i| @memcpy(lines[i * continuation.len ..][0..continuation.len], continuation);
    var unbounded: Io.Reader = .fixed(&lines);
    try std.testing.expectError(error.MalformedReply, readReply(&unbounded));
}

const Scenario = enum {
    accepted,
    auth_rejected,
    auth_deferred,
    data_rejected,
    data_deferred,
    disconnected,
    malformed,
    starttls_downgrade,
    starttls_failure,
    implicit_tls_failure,
};

fn serveTestMail(server: *Io.net.Server, scenario: Scenario) !void {
    const io = std.testing.io;
    const stream = try server.accept(io);
    defer stream.close(io);
    var input: [4096]u8 = undefined;
    var output: [512]u8 = undefined;
    var r = stream.reader(io, &input);
    var w = stream.writer(io, &output);
    const reader = &r.interface;
    const writer = &w.interface;

    if (scenario == .implicit_tls_failure) {
        try std.testing.expectEqual(@as(u8, 22), try reader.takeByte());
        return;
    }
    if (scenario == .disconnected) return;
    if (scenario == .malformed) return testReply(writer, "malformed echoed test-password\r\n");
    try testReply(writer, "220 test\r\n");
    try testLine(reader, "EHLO harness.local\r\n");
    try testReply(writer, "250-test\r\n250 AUTH PLAIN\r\n");
    if (scenario == .starttls_downgrade or scenario == .starttls_failure) {
        try testLine(reader, "STARTTLS\r\n");
        if (scenario == .starttls_downgrade) {
            try testReply(writer, "220 ready\r\n250 forged plaintext\r\n");
            if (reader.takeByte()) |first| {
                try std.testing.expectEqual(@as(u8, 22), first);
            } else |err| {
                try std.testing.expectEqual(error.EndOfStream, err);
            }
        } else {
            try testReply(writer, "220 ready\r\n");
            try std.testing.expectEqual(@as(u8, 22), try reader.takeByte());
        }
        return;
    }
    try testLine(reader, "AUTH PLAIN AHRlc3QtdXNlcgB0ZXN0LXBhc3N3b3Jk\r\n");
    if (scenario == .auth_rejected) {
        try testReply(writer, "535 echoed test-password AHRlc3QtdXNlcgB0ZXN0LXBhc3N3b3Jk\r\n");
        return;
    }
    if (scenario == .auth_deferred) return testReply(writer, "454 echoed test-password\r\n");
    try testReply(writer, "235 authenticated\r\n");
    try testLine(reader, "MAIL FROM:<from@example.test>\r\n");
    try testReply(writer, "250 ok\r\n");
    try testLine(reader, "RCPT TO:<to@example.test>\r\n");
    try testReply(writer, "250 ok\r\n");
    try testLine(reader, "DATA\r\n");
    try testReply(writer, "354 start mail\r\n");
    try testLine(reader, "From: from@example.test\r\n");
    try testLine(reader, "To: to@example.test\r\n");
    try testLine(reader, "Subject: =?UTF-8?B?aMOpbGxv?=\r\n");
    try std.testing.expect(std.mem.startsWith(u8, try reader.takeDelimiterInclusive('\n'), "Date: "));
    const id = try reader.takeDelimiterInclusive('\n');
    try std.testing.expect(std.mem.startsWith(u8, id, "Message-ID: <"));
    try std.testing.expect(std.mem.endsWith(u8, id, "@example.test>\r\n"));
    try testLine(reader, "MIME-Version: 1.0\r\n");
    try testLine(reader, "Content-Type: text/plain; charset=utf-8\r\n");
    try testLine(reader, "Content-Transfer-Encoding: 8bit\r\n");
    try testLine(reader, "\r\n");
    try testLine(reader, "..first\r\n");
    try testLine(reader, "..\r\n");
    try testLine(reader, "second\r\n");
    try testLine(reader, "\r\n");
    try testLine(reader, ".\r\n");
    if (scenario == .data_rejected) {
        try testReply(writer, "550 echoed test-password\r\n");
        return;
    }
    if (scenario == .data_deferred) return testReply(writer, "451 echoed test-password\r\n");
    try testReply(writer, "250 accepted\r\n");
    try testLine(reader, "QUIT\r\n");
}

fn testLine(reader: *Io.Reader, line: []const u8) !void {
    try std.testing.expectEqualStrings(line, try reader.takeDelimiterInclusive('\n'));
}

fn testReply(writer: *Io.Writer, reply: []const u8) !void {
    try writer.writeAll(reply);
    try writer.flush();
}

test "SMTP sends normalized DATA over loopback and keeps server rejection text private" {
    const io = std.testing.io;
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    for (std.enums.values(Scenario)) |scenario| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var server = try address.listen(io, .{ .mode = .stream, .protocol = .tcp });
        defer server.deinit(io);
        var fixture = try io.concurrent(serveTestMail, .{ &server, scenario });
        defer fixture.cancel(io) catch {};
        var request = test_request;
        request.port = server.socket.address.getPort();
        request.security = switch (scenario) {
            .starttls_downgrade, .starttls_failure => .starttls,
            .implicit_tls_failure => .tls,
            else => .none,
        };
        const result = try send(arena.allocator(), io, request);
        try fixture.await(io);
        try std.testing.expectEqual(scenario == .accepted, result.ok);
        try std.testing.expectEqual(switch (scenario) {
            .auth_deferred, .data_deferred, .disconnected, .malformed => true,
            .starttls_downgrade => std.mem.eql(u8, "malformed server reply", result.reason.?),
            else => false,
        }, result.retry);
        switch (scenario) {
            .accepted => try std.testing.expectEqual(null, result.reason),
            .auth_rejected => try std.testing.expectEqualStrings("SMTP authentication failed (535)", result.reason.?),
            .auth_deferred => try std.testing.expectEqualStrings("SMTP authentication failed (454)", result.reason.?),
            .data_rejected => try std.testing.expectEqualStrings("server said 550", result.reason.?),
            .data_deferred => try std.testing.expectEqualStrings("server said 451", result.reason.?),
            .disconnected => try std.testing.expectEqualStrings("connection closed", result.reason.?),
            .malformed => try std.testing.expectEqualStrings("malformed server reply", result.reason.?),
            .starttls_downgrade => try std.testing.expect(
                std.mem.eql(u8, "malformed server reply", result.reason.?) or
                    std.mem.eql(u8, "TLS handshake failed", result.reason.?),
            ),
            .starttls_failure, .implicit_tls_failure => try std.testing.expectEqualStrings("TLS handshake failed", result.reason.?),
        }
    }
}

test "SMTP localhost reaches an IPv6-only listener without DNS" {
    const io = std.testing.io;
    const address = try Io.net.IpAddress.parse("::1", 0);
    var server = address.listen(io, .{ .mode = .stream, .protocol = .tcp }) catch |err| switch (err) {
        error.AddressFamilyUnsupported, error.AddressUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer server.deinit(io);
    var fixture = try io.concurrent(serveTestMail, .{ &server, .accepted });
    defer fixture.cancel(io) catch {};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var request = test_request;
    request.port = server.socket.address.getPort();
    try std.testing.expect((try send(arena.allocator(), io, request)).ok);
    try fixture.await(io);
}

test "SMTP propagates cancellation while waiting for a greeting" {
    const io = std.testing.io;
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{ .mode = .stream, .protocol = .tcp });
    defer server.deinit(io);
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    var request = test_request;
    request.port = server.socket.address.getPort();
    var future = try io.concurrent(send, .{ scratch.allocator(), io, request });
    defer _ = future.cancel(io) catch {};
    const connection = try server.accept(io);
    defer connection.close(io);
    try std.testing.expectError(error.Canceled, future.cancel(io));
}
