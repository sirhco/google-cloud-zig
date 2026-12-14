//! Compiled once for each generated module, as "module". Zig only checks
//! functions that something refers to, so this refers to all of a client's, and
//! to those of its pagers and operations.

const std = @import("std");
const module = @import("module");

test {
    @setEvalBranchQuota(10_000_000);
    inline for (comptime std.meta.declarations(module)) |name| {
        const Client = @field(module, name);
        if (@TypeOf(Client) == type and @typeInfo(Client) == .@"struct" and @hasDecl(Client, "init")) {
            std.testing.refAllDecls(Client);
            inline for (comptime std.meta.declarations(Client)) |member_name| {
                const Member = @field(Client, member_name);
                if (@TypeOf(Member) == type and @typeInfo(Member) == .@"struct") std.testing.refAllDecls(Member);
            }
        }
    }
}
