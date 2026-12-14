//! Protobuf well-known types and the ProtoJSON codec shared by every client.

const api = @import("api.zig");
const types = @import("types.zig");

pub const Any = types.Any;
pub const Duration = types.Duration;
pub const Empty = types.Empty;
pub const FieldMask = types.FieldMask;
pub const HttpBody = types.HttpBody;
pub const ListValue = types.ListValue;
pub const Map = types.Map;
pub const MapOf = types.MapOf;
pub const NullValue = types.NullValue;
pub const Struct = types.Struct;
pub const Timestamp = types.Timestamp;
pub const Value = types.Value;

pub const Api = api.Api;
pub const Enum = api.Enum;
pub const EnumValue = api.EnumValue;
pub const Field = api.Field;
pub const Method = api.Method;
pub const Mixin = api.Mixin;
pub const Option = api.Option;
pub const SourceContext = api.SourceContext;
pub const Syntax = api.Syntax;
pub const Type = api.Type;

pub const json = @import("json.zig");
pub const Meta = json.Meta;

test {
    _ = @import("api_test.zig");
    _ = @import("types_test.zig");
    _ = @import("json_test.zig");
}
