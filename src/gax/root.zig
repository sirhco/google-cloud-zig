//! Runtime shared by all generated clients: options, errors, retries and transport.

const errors = @import("errors.zig");
const options = @import("options.zig");

pub const Error = errors.Error;
pub const Code = errors.Code;
pub const Diagnostics = errors.Diagnostics;

pub const CallOptions = options.CallOptions;
pub const ClientOptions = options.ClientOptions;
pub const Method = options.Method;
pub const RawResponse = options.RawResponse;
pub const Response = options.Response;
pub const RetryPolicy = options.RetryPolicy;

pub const InitError = Transport.InitError;
pub const Operation = @import("operation.zig").Operation;
pub const Pager = @import("pager.zig").Pager;
pub const RawStream = @import("stream.zig").RawStream;
pub const Stream = @import("stream.zig").Stream;
pub const Transport = @import("Transport.zig");
pub const WaitOptions = @import("operation.zig").WaitOptions;

/// Shared with google_cloud_storage. Not part of the public API.
pub const internal = struct {
    pub const bind = @import("binding.zig").bind;
    pub const Failure = errors.Failure;
    pub const Reporter = errors.Reporter;
    pub const randomFraction = Transport.randomFraction;
};

test {
    _ = @import("errors_test.zig");
    _ = @import("options_test.zig");
    _ = @import("binding_test.zig");
    _ = @import("operation_test.zig");
}
