//! The generator's parts, for tests. The program itself is main.zig.

pub const descriptor = @import("descriptor.zig");

test {
    _ = @import("wire_test.zig");
    _ = @import("service_config_test.zig");
}
