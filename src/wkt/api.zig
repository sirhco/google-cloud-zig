//! Hand-written Zig versions of the protobuf types that describe other APIs:
//! google/protobuf/api.proto, type.proto and source_context.proto.

const Any = @import("types.zig").Any;

/// google.protobuf.Api: a service, as one version of an API offers it.
pub const Api = struct {
    /// The full name of the service, such as "google.pubsub.v1.Publisher".
    name: []const u8 = "",
    methods: []const Method = &.{},
    options: []const Option = &.{},
    version: []const u8 = "",
    source_context: ?SourceContext = null,
    mixins: []const Mixin = &.{},
    syntax: Syntax = .syntax_proto2,
    /// Set only if "syntax" is syntax_editions.
    edition: []const u8 = "",
};

/// google.protobuf.Method
pub const Method = struct {
    name: []const u8 = "",
    request_type_url: []const u8 = "",
    request_streaming: bool = false,
    response_type_url: []const u8 = "",
    response_streaming: bool = false,
    options: []const Option = &.{},
    syntax: Syntax = .syntax_proto2,
    edition: []const u8 = "",
};

/// google.protobuf.Mixin: another service whose methods this one has too.
pub const Mixin = struct {
    name: []const u8 = "",
    /// The start of the path of the HTTP addresses of those methods.
    root: []const u8 = "",
};

/// google.protobuf.Type: a message.
pub const Type = struct {
    name: []const u8 = "",
    fields: []const Field = &.{},
    oneofs: []const []const u8 = &.{},
    options: []const Option = &.{},
    source_context: ?SourceContext = null,
    syntax: Syntax = .syntax_proto2,
    /// Set only if "syntax" is syntax_editions.
    edition: []const u8 = "",
};

/// google.protobuf.Field
pub const Field = struct {
    kind: Kind = .type_unknown,
    cardinality: Cardinality = .cardinality_unknown,
    number: i32 = 0,
    name: []const u8 = "",
    /// The type of a message or enum field, such as
    /// "type.googleapis.com/google.protobuf.Timestamp".
    type_url: []const u8 = "",
    /// The position of the field's oneof in Type.oneofs, from 1. Zero if it is
    /// in none.
    oneof_index: i32 = 0,
    @"packed": bool = false,
    options: []const Option = &.{},
    json_name: []const u8 = "",
    default_value: []const u8 = "",

    pub const Kind = enum(i32) {
        type_unknown = 0,
        type_double = 1,
        type_float = 2,
        type_int64 = 3,
        type_uint64 = 4,
        type_int32 = 5,
        type_fixed64 = 6,
        type_fixed32 = 7,
        type_bool = 8,
        type_string = 9,
        type_group = 10,
        type_message = 11,
        type_bytes = 12,
        type_uint32 = 13,
        type_enum = 14,
        type_sfixed32 = 15,
        type_sfixed64 = 16,
        type_sint32 = 17,
        type_sint64 = 18,
        _,
    };

    pub const Cardinality = enum(i32) {
        cardinality_unknown = 0,
        cardinality_optional = 1,
        cardinality_required = 2,
        cardinality_repeated = 3,
        _,
    };
};

/// google.protobuf.Enum
pub const Enum = struct {
    name: []const u8 = "",
    enumvalue: []const EnumValue = &.{},
    options: []const Option = &.{},
    source_context: ?SourceContext = null,
    syntax: Syntax = .syntax_proto2,
    /// Set only if "syntax" is syntax_editions.
    edition: []const u8 = "",
};

/// google.protobuf.EnumValue
pub const EnumValue = struct {
    name: []const u8 = "",
    number: i32 = 0,
    options: []const Option = &.{},
};

/// google.protobuf.Option: a setting of a service, method, message or field.
pub const Option = struct {
    name: []const u8 = "",
    value: ?Any = null,
};

/// google.protobuf.SourceContext: the proto file that declares something.
pub const SourceContext = struct {
    file_name: []const u8 = "",
};

/// google.protobuf.Syntax
pub const Syntax = enum(i32) {
    syntax_proto2 = 0,
    syntax_proto3 = 1,
    syntax_editions = 2,
    _,
};
