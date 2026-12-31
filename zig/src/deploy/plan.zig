const std = @import("std");

const Allocator = std.mem.Allocator;
pub const Os = enum { linux, darwin };
const label = "dev.harness.instance";
const invite_note = "random one-time pairing code; the new instance reads it at boot and deletes the file";
const local_pairing = "this instance pairs with the new one using that code; no key, login or database is copied";
const remote_pairing = "not done for a remote target (no code is written): pairing needs https, so give the new instance a tunnel and pair from Federation; no key, login or database is copied";

const systemd_text =
    \\[Unit]
    \\Description=Harness instance
    \\After=network-online.target
    \\StartLimitIntervalSec=300
    \\StartLimitBurst=5
    \\
    \\[Service]
    \\ExecStart={s}
    \\Environment=HARNESS_HOME={s}
    \\Environment=HARNESS_PORT={d}
    \\Environment=HARNESS_HOST=127.0.0.1
    \\Restart=on-failure
    \\RestartSec=5
    \\
    \\[Install]
    \\WantedBy=default.target
    \\
;

const launchd_text =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\  <key>Label</key>
    \\  <string>dev.harness.instance</string>
    \\  <key>ProgramArguments</key>
    \\  <array>
    \\    <string>{s}</string>
    \\  </array>
    \\  <key>EnvironmentVariables</key>
    \\  <dict>
    \\    <key>HARNESS_HOME</key>
    \\    <string>{s}</string>
    \\    <key>HARNESS_PORT</key>
    \\    <string>{d}</string>
    \\    <key>HARNESS_HOST</key>
    \\    <string>127.0.0.1</string>
    \\  </dict>
    \\  <key>RunAtLoad</key>
    \\  <true/>
    \\  <key>KeepAlive</key>
    \\  <true/>
    \\  <key>ThrottleInterval</key>
    \\  <integer>10</integer>
    \\  <key>StandardOutPath</key>
    \\  <string>{s}/harness.log</string>
    \\  <key>StandardErrorPath</key>
    \\  <string>{s}/harness.log</string>
    \\</dict>
    \\</plist>
    \\
;

pub const Layout = struct {
    binary: []const u8,
    home: []const u8,
    invite: []const u8,
    log_dir: []const u8,
    unit: []const u8,

    pub fn init(arena: Allocator, login: []const u8, os: Os) !Layout {
        if (!validHome(login)) return error.InvalidLoginHome;
        const root = try std.fmt.allocPrint(arena, "{s}/.harness", .{login});
        const unit = switch (os) {
            .linux => "/.config/systemd/user/harness.service",
            .darwin => "/Library/LaunchAgents/" ++ label ++ ".plist",
        };
        return .{
            .binary = try std.mem.concat(arena, u8, &.{ root, "/bin/harness" }),
            .home = try std.mem.concat(arena, u8, &.{ root, "/home" }),
            .invite = try std.mem.concat(arena, u8, &.{ root, "/home/pair-invite" }),
            .log_dir = try std.mem.concat(arena, u8, &.{ root, "/logs" }),
            .unit = try std.mem.concat(arena, u8, &.{ login, unit }),
        };
    }

    pub fn unitText(self: Layout, arena: Allocator, os: Os, port: u16) ![]const u8 {
        return switch (os) {
            .linux => std.fmt.allocPrint(arena, systemd_text, .{ self.binary, self.home, port }),
            .darwin => std.fmt.allocPrint(arena, launchd_text, .{ self.binary, self.home, port, self.log_dir, self.log_dir }),
        };
    }

    pub fn startCommands(self: Layout, arena: Allocator, os: Os) ![]const []const []const u8 {
        if (os == .linux) return &.{
            &.{ "systemctl", "--user", "daemon-reload" },
            &.{ "systemctl", "--user", "enable", "--now", "harness.service" },
        };
        const load = try arena.dupe([]const u8, &.{ "launchctl", "load", "-w", self.unit });
        return arena.dupe([]const []const u8, &.{load});
    }
};

fn validHome(login: []const u8) bool {
    if (login.len < 2 or login[0] != '/') return false;
    for (login) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "_@+=:,./-", byte) == null)
            return false;
    }
    var components = std.mem.splitScalar(u8, login[1..], '/');
    while (components.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
            return false;
    }
    return true;
}

pub fn isLoopback(address: []const u8) bool {
    for ([_][]const u8{ "localhost", "127.0.0.1", "::1" }) |host| {
        if (std.mem.eql(u8, address, host)) return true;
    }
    return false;
}

pub fn localOrigin(arena: Allocator, port: u16) ![]const u8 {
    return std.fmt.allocPrint(arena, "http://localhost:{d}", .{port});
}

const Unit = struct { path: []const u8, text: []const u8 };
pub const View = struct {
    copy: struct { from: []const u8, to: []const u8, mode: []const u8 = "0755" },
    unit: struct { linux: Unit, darwin: Unit },
    invite: struct { path: []const u8, mode: []const u8 = "0600", note: []const u8 = invite_note },
    commands: struct { linux: []const []const []const u8, darwin: []const []const []const u8 },
    health: []const u8,
    pairing: []const u8,
};

pub fn view(arena: Allocator, address: []const u8, binary_path: []const u8, port: i64) !View {
    if (port < 1 or port > 65535) return error.CorruptRow;
    const valid_port: u16 = @intCast(port);
    const linux = try Layout.init(arena, "/home/USER", .linux);
    const darwin = try Layout.init(arena, "/Users/USER", .darwin);
    const url = try localOrigin(arena, valid_port);
    const loopback = isLoopback(address);
    return .{
        .copy = .{ .from = binary_path, .to = linux.binary },
        .unit = .{
            .linux = .{ .path = linux.unit, .text = try linux.unitText(arena, .linux, valid_port) },
            .darwin = .{ .path = darwin.unit, .text = try darwin.unitText(arena, .darwin, valid_port) },
        },
        .invite = .{ .path = linux.invite },
        .commands = .{
            .linux = try linux.startCommands(arena, .linux),
            .darwin = try darwin.startCommands(arena, .darwin),
        },
        .health = if (loopback)
            try std.mem.concat(arena, u8, &.{ url, "/api/health" })
        else
            try std.fmt.allocPrint(arena, "curl {s}/api/health, run on the target over the same connection", .{url}),
        .pairing = if (loopback) local_pairing else remote_pairing,
    };
}

test "deploy layout rejects paths that can escape or alter service definitions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{ "/", "/home/..", "/home/.", "/home//", "/home/user%", "/home/user name", "/home/user\n", "relative" }) |unsafe| {
        try std.testing.expectError(error.InvalidLoginHome, Layout.init(allocator, unsafe, .linux));
    }

    const layout = try Layout.init(allocator, "/home/user", .linux);
    const unit = try layout.unitText(allocator, .linux, 8123);
    try std.testing.expect(std.mem.find(u8, unit, "ExecStart=/home/user/.harness/bin/harness\n") != null);
    try std.testing.expect(std.mem.find(u8, unit, "Environment=HARNESS_PORT=8123\nEnvironment=HARNESS_HOST=127.0.0.1\n") != null);
}
