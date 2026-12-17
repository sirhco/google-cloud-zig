//! The one line of JSON a smoke probe prints, and the runner reads.

/// In the order the table lists them.
pub const Kind = enum(u8) { fail, warn, skip, reached, pass, none, dry };

pub const Line = struct {
    result: Kind,
    method: []const u8 = "",
    url: []const u8 = "",
    /// For skip: disabled, billing, permission, location or not set up. For none: why the module is excluded.
    reason: []const u8 = "",
    http_status: ?u16 = null,
    /// The error's name, such as "NotFound".
    code: []const u8 = "",
    message: []const u8 = "",
    /// Fields of the response that this library's types do not have.
    unknown: []const []const u8 = &.{},
};
