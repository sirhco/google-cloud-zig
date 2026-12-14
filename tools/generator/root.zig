//! The generator's parts, for tests. The program itself is main.zig.

pub const descriptor = @import("descriptor.zig");
pub const generate = @import("generate.zig").generate;
pub const Api = @import("generate.zig").Api;
pub const Discovery = @import("generate.zig").Discovery;
pub const writeModules = @import("generate.zig").writeModules;

test {
    _ = @import("discovery_test.zig");
    _ = @import("wire_test.zig");
    _ = @import("service_config_test.zig");
    _ = @import("service_yaml_test.zig");
    _ = @import("model_test.zig");
    _ = @import("writer_test.zig");
}
