//! Protobuf well-known types and the ProtoJSON codec shared by every client.

const types = @import("types.zig");

pub const Any = types.Any;
pub const Duration = types.Duration;
pub const Empty = types.Empty;
pub const FieldMask = types.FieldMask;
pub const ListValue = types.ListValue;
pub const Map = types.Map;
pub const MapOf = types.MapOf;
pub const NullValue = types.NullValue;
pub const Struct = types.Struct;
pub const Timestamp = types.Timestamp;
pub const Value = types.Value;

pub const json = @import("json.zig");
pub const Meta = json.Meta;

test {
    _ = @import("types_test.zig");
    _ = @import("json_test.zig");
}
