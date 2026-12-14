//! Credentials for Google Cloud clients.

const credentials = @import("credentials.zig");

pub const ApplicationDefault = @import("ApplicationDefault.zig");
pub const AuthorizedUser = @import("AuthorizedUser.zig");
pub const Credentials = credentials.Credentials;
pub const Diagnostics = credentials.Diagnostics;
pub const Error = credentials.Error;
pub const ExternalAccount = @import("ExternalAccount.zig");
pub const MetadataServer = @import("MetadataServer.zig");
pub const ServiceAccount = @import("ServiceAccount.zig");
pub const TokenCache = @import("TokenCache.zig");
pub const anonymous = credentials.anonymous;

/// Shared with the gax module. Not part of the public API.
pub const internal = struct {
    pub const CancelSafeAllocator = @import("cancel_safe.zig").CancelSafeAllocator;
    pub const cancelSafeIo = @import("cancel_safe.zig").cancelSafeIo;
    pub const waitUntilWritable = @import("cancel_safe.zig").waitUntilWritable;
    pub const http = @import("http.zig");
    pub const callWithTimeout = @import("timeout.zig").callWithTimeout;
    pub const callWatched = @import("timeout.zig").callWatched;
    pub const Watch = @import("timeout.zig").Watch;
};
