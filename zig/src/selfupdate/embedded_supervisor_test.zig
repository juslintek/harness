const std = @import("std");
const supervisor = @import("embedded_supervisor.zig");
const testing = std.testing;

test "embedded supervisor: private command accepts only fixed exact role arguments" {
    try testing.expectEqual(supervisor.Mode.initial_previous, try supervisor.parseMode(&.{"serve"}));
    try testing.expectEqual(supervisor.Mode.coordinator, try supervisor.parseMode(&.{"coordinator"}));
    try testing.expectEqual(supervisor.Mode.gated_standby, try supervisor.parseMode(&.{"standby"}));
    for ([_][]const []const u8{
        &.{},
        &.{ "serve", "--home", "/untrusted" },
        &.{ "coordinator", "42" },
        &.{ "standby", "previous" },
        &.{"previous"},
        &.{"candidate"},
        &.{" serve"},
        &.{"serve\x00"},
        &.{""},
    }) |arguments| try testing.expectError(error.InvalidArguments, supervisor.parseMode(arguments));
}

fn environment() !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(testing.allocator);
    errdefer env.deinit();
    try env.put("HARNESS_EMBEDDED_PARENT_PID", "123");
    try env.put("HARNESS_EMBEDDED_CONTROL_SOCKET", "/tmp/private-control.sock");
    try env.put("HARNESS_EMBEDDED_CONTROL_EPOCH", "0123456789abcdef0123456789abcdef");
    try env.put("HARNESS_EMBEDDED_CONTROL_GENERATION", "1");
    return env;
}

test "embedded supervisor: configuration requires exact actual parent and complete private identity" {
    var env = try environment();
    defer env.deinit();
    const control = try supervisor.ControlConfig.fromEnvironment(&env, 123);
    try testing.expectEqual(@as(u64, 1), control.generation);
    try testing.expectEqual(@as(std.posix.pid_t, 123), control.parent);
    try testing.expectError(error.InvalidEmbeddedControlParent, supervisor.ControlConfig.fromEnvironment(&env, 124));
    for ([_][]const u8{ "HARNESS_EMBEDDED_CONTROL_SOCKET", "HARNESS_EMBEDDED_CONTROL_EPOCH", "HARNESS_EMBEDDED_CONTROL_GENERATION", "HARNESS_EMBEDDED_PARENT_PID" }) |key| {
        var incomplete = try environment();
        defer incomplete.deinit();
        _ = incomplete.swapRemove(key);
        try testing.expectError(error.IncompleteEmbeddedControl, supervisor.ControlConfig.fromEnvironment(&incomplete, 123));
    }
}

test "embedded supervisor: generation and control socket reject ambiguous input" {
    var env = try environment();
    defer env.deinit();
    for ([_][]const u8{ "0", "", "-1", "+1", "1 ", "9007199254740992", "18446744073709551616" }) |generation| {
        try env.put("HARNESS_EMBEDDED_CONTROL_GENERATION", generation);
        try testing.expectError(error.InvalidGeneration, supervisor.ControlConfig.fromEnvironment(&env, 123));
    }
    try env.put("HARNESS_EMBEDDED_CONTROL_GENERATION", "1");
    for ([_][]const u8{ "", "relative.sock", "/tmp/invalid\x00sock" }) |socket| {
        try env.put("HARNESS_EMBEDDED_CONTROL_SOCKET", socket);
        try testing.expectError(error.InvalidPath, supervisor.ControlConfig.fromEnvironment(&env, 123));
    }
}

test "embedded supervisor: concrete serving and transport paths compile" {
    testing.refAllDecls(supervisor);
}
