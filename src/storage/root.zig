//! Cloud Storage: the generated client, and transfers of objects' content.

/// The generated types and client.
pub const v1 = @import("google_storage_v1");
pub const Client = v1.Storage;

pub const download = @import("download.zig").download;
pub const Downloaded = @import("download.zig").Downloaded;
pub const DownloadError = @import("download.zig").DownloadError;
pub const DownloadOptions = @import("download.zig").DownloadOptions;

pub const upload = @import("upload.zig").upload;
pub const UploadError = @import("upload.zig").UploadError;
pub const UploadOptions = @import("upload.zig").UploadOptions;

test {
    _ = @import("upload.zig");
}
