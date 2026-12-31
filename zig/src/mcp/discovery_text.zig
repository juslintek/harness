const std = @import("std");
const data = @import("discovery_text_data.zig");
const Allocator = std.mem.Allocator;
pub const Error = Allocator.Error || error{InvalidUtf8};

pub fn hasProperty(cp: u21, ranges: []const data.Range) bool {
    var start: usize = 0;
    var end = ranges.len;
    while (start < end) {
        const middle = start + (end - start) / 2;
        if (cp < ranges[middle][0]) end = middle else if (cp > ranges[middle][1]) start = middle + 1 else return true;
    }
    return false;
}

fn append(out: *std.ArrayList(u8), gpa: Allocator, cp: u21) Allocator.Error!void {
    var bytes: [4]u8 = undefined;
    const length = std.unicode.utf8Encode(cp, &bytes) catch unreachable;
    try out.appendSlice(gpa, bytes[0..length]);
}

fn appendLower(out: *std.ArrayList(u8), gpa: Allocator, cp: u21) Allocator.Error!void {
    var start: usize = 0;
    var end = data.mappings.len;
    while (start < end) {
        const middle = start + (end - start) / 2;
        const mapping = data.mappings[middle];
        if (cp < mapping.cp) end = middle else if (cp > mapping.cp) start = middle + 1 else {
            for (mapping.lower) |mapped| try append(out, gpa, mapped);
            return;
        }
    }
    try append(out, gpa, cp);
}

pub fn lower(gpa: Allocator, input: []const u8) Error![]u8 {
    const view = std.unicode.Utf8View.init(input) catch return error.InvalidUtf8;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var iterator = view.iterator();
    var preceding_cased = false;
    while (iterator.nextCodepoint()) |cp| {
        var final_sigma = false;
        if (cp == 0x3a3 and preceding_cased) {
            var following = iterator;
            final_sigma = true;
            while (following.nextCodepoint()) |next| {
                if (hasProperty(next, &data.lower_ignorable)) continue;
                final_sigma = !hasProperty(next, &data.cased);
                break;
            }
        }
        if (final_sigma) try append(&out, gpa, 0x3c2) else try appendLower(&out, gpa, cp);
        if (!hasProperty(cp, &data.lower_ignorable)) preceding_cased = hasProperty(cp, &data.cased);
    }
    return out.toOwnedSlice(gpa);
}

pub const Terms = struct {
    lowered: []u8,
    values: []const []const u8,

    pub fn deinit(self: Terms, gpa: Allocator) void {
        gpa.free(self.values);
        gpa.free(self.lowered);
    }
};

pub fn uniqueTerms(gpa: Allocator, query: []const u8) Error!Terms {
    const lowered = try lower(gpa, query);
    errdefer gpa.free(lowered);
    var values: std.ArrayList([]const u8) = .empty;
    errdefer values.deinit(gpa);
    const view = std.unicode.Utf8View.initUnchecked(lowered);
    var iterator = view.iterator();
    var start: ?usize = null;
    while (iterator.i < lowered.len) {
        const at = iterator.i;
        const cp = iterator.nextCodepoint().?;
        if (hasProperty(cp, &data.word)) {
            if (start == null) start = at;
        } else if (start) |first| {
            try addUnique(gpa, &values, lowered[first..at]);
            start = null;
        }
    }
    if (start) |first| try addUnique(gpa, &values, lowered[first..]);
    return .{ .lowered = lowered, .values = try values.toOwnedSlice(gpa) };
}

fn addUnique(gpa: Allocator, values: *std.ArrayList([]const u8), term: []const u8) Allocator.Error!void {
    for (values.items) |existing| if (std.mem.eql(u8, existing, term)) return;
    try values.append(gpa, term);
}

pub fn compareNames(left: []const u8, right: []const u8) std.math.Order {
    const alphabet = "_-0123456789abcdefghijklmnopqrstuvwxyz";
    for (left[0..@min(left.len, right.len)], right[0..@min(left.len, right.len)]) |a, b| {
        const a_weight = std.mem.findScalar(u8, alphabet, a) orelse unreachable;
        const b_weight = std.mem.findScalar(u8, alphabet, b) orelse unreachable;
        const order = std.math.order(a_weight, b_weight);
        if (order != .eq) return order;
    }
    return std.math.order(left.len, right.len);
}
