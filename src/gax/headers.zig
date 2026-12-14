//! Checks HTTP headers that come from the caller.

const std = @import("std");
const Header = std.http.Header;

/// These are set by the library, or decide where a message ends.
const reserved = [_][]const u8{
    "accept-encoding", "authorization", "connection", "content-length", "content-type",
    "expect",          "host",          "te",         "trailer",        "transfer-encoding",
    "upgrade",         "user-agent",
};

/// Explains why "headers" cannot be sent, or returns null.
pub fn findProblem(headers: []const Header) ?[]const u8 {
    for (headers) |header| {
        if (header.name.len == 0) return "CallOptions.headers: a name is empty";
        for (header.name) |c| if (!isNameChar(c)) return "CallOptions.headers: a name has a character that is not allowed";
        for (reserved) |name| if (std.ascii.eqlIgnoreCase(header.name, name)) return "CallOptions.headers: the library itself sets " ++ list;
        if (!isValue(header.value)) return "CallOptions.headers: a value has a character that is not allowed";
    }
    return null;
}

const list = list: {
    var text: []const u8 = reserved[0];
    for (reserved[1..]) |name| text = text ++ ", " ++ name;
    break :list text;
};

/// Whether "value" stays on one line.
pub fn isValue(value: []const u8) bool {
    for (value) |c| if (std.ascii.isControl(c) and c != '\t') return false;
    return true;
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) != null;
}

/// Returns "base" with "changes", which replace headers of the same name.
pub fn merge(arena: std.mem.Allocator, base: []const Header, changes: []const Header) std.mem.Allocator.Error![]const Header {
    if (changes.len == 0) return base;
    var merged: std.ArrayList(Header) = try .initCapacity(arena, base.len + changes.len);
    for (base) |header| if (find(changes, header.name) == null) merged.appendAssumeCapacity(header);
    merged.appendSliceAssumeCapacity(changes);
    return merged.items;
}

/// Returns the value of the first header called "name", in any case.
pub fn find(headers: []const Header, name: []const u8) ?[]const u8 {
    for (headers) |header| if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    return null;
}
