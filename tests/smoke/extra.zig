//! Calls the smoke run makes by hand, for modules whose call cannot be chosen
//! automatically. A module listed here uses this call instead. In the texts,
//! "{project}" and "{location}" are replaced by the run's values. "zig-smoke-none"
//! names something that does not exist, so those calls should answer "not found".
//! An entry with an endpoint is sent to that host instead of the client's default,
//! for APIs that are served only from regional hosts.

const std = @import("std");

pub const Fill = struct { field: []const u8, text: []const u8 };

pub const Excluded = struct { key: []const u8, reason: []const u8 };

/// Modules with no call, because none works without more than a project.
pub const excluded: []const Excluded = &.{
    .{ .key = "google/cloud/resourcemanager/v2", .reason = "ListFolders needs an organization or folder" },
    .{ .key = "google/cloud/resourcemanager/v3", .reason = "ListFolders needs an organization or folder" },
    .{ .key = "google/cloud/productregistry/v1", .reason = "ListProductSuites rejects a call without parameters" },
};

/// Why the module with this key has no call, or null if it is not excluded.
pub fn exclusionReason(comptime key: []const u8) ?[]const u8 {
    inline for (excluded) |e| {
        if (comptime std.mem.eql(u8, e.key, key)) return e.reason;
    }
    return null;
}

pub const Entry = struct { key: []const u8, method: []const u8, fills: []const Fill, endpoint: ?[]const u8 = null };

pub const entries: []const Entry = &.{
    // Calls that should succeed.
    .{ .key = "google/appengine/v1", .method = "ListServices", .fills = &.{.{ .field = "parent", .text = "apps/{project}" }} },
    .{ .key = "google/cloud/recommender/v1", .method = "ListInsights", .fills = &.{.{ .field = "parent", .text = "projects/{project}/locations/global/insightTypes/google.iam.policy.Insight" }} },
    .{ .key = "google/cloud/managedidentities/v1", .method = "ListDomains", .fills = &.{.{ .field = "parent", .text = "projects/{project}/locations/global" }} },
    .{ .key = "google/cloud/apigee/v1", .method = "HybridIssuersList", .fills = &.{.{ .field = "name", .text = "hybrid/issuers" }} },
    .{ .key = "google/cloud/serviceconsumermanagement/v1", .method = "OperationsList", .fills = &.{.{ .field = "name", .text = "operations" }} },
    // GKE Multi-Cloud has no global host, and only some regions.
    .{ .key = "google/cloud/gkemulticloud/v1", .method = "ListAwsClusters", .fills = &.{.{ .field = "parent", .text = "projects/{project}/locations/us-west1" }}, .endpoint = "https://us-west1-gkemulticloud.googleapis.com" },
    // Calls with a made-up parent.
    .{ .key = "google/cloud/agentregistryendpoint/v1", .method = "ListAiApplicationAgents", .fills = &.{.{ .field = "parent", .text = "projects/{project}/locations/{location}/aiApplications/zig-smoke-none" }} },
    .{ .key = "google/cloud/apigeeconnect/v1", .method = "ListConnections", .fills = &.{.{ .field = "parent", .text = "projects/{project}/endpoints/zig-smoke-none" }} },
    .{ .key = "google/cloud/chronicle/v1", .method = "ListFeeds", .fills = &.{.{ .field = "parent", .text = "projects/{project}/locations/{location}/instances/zig-smoke-none" }} },
    .{ .key = "google/cloud/connectors/v2", .method = "ProjectsLocationsConnectionsToolsList", .fills = &.{.{ .field = "parent", .text = "projects/{project}/locations/{location}/connections/zig-smoke-none" }} },
    .{ .key = "google/cloud/integrations/v2", .method = "ProjectsLocationsIntegrationsExecutionsList", .fills = &.{.{ .field = "parent", .text = "projects/{project}/locations/{location}/integrations/zig-smoke-none" }} },
    .{ .key = "google/cloud/policysimulator/v1", .method = "ListReplayResults", .fills = &.{.{ .field = "parent", .text = "projects/{project}/locations/global/replays/zig-smoke-none" }} },
    .{ .key = "google/cloud/workflows/executions/v1", .method = "ListExecutions", .fills = &.{.{ .field = "parent", .text = "projects/{project}/locations/{location}/workflows/zig-smoke-none" }} },
    .{ .key = "google/spanner/admin/database/v1", .method = "ListDatabases", .fills = &.{.{ .field = "parent", .text = "projects/{project}/instances/zig-smoke-none" }} },
    .{ .key = "google/spanner/v1", .method = "ListSessions", .fills = &.{.{ .field = "database", .text = "projects/{project}/instances/zig-smoke-none/databases/zig-smoke-none" }} },
    .{ .key = "google/firestore/v1", .method = "ListDocuments", .fills = &.{ .{ .field = "parent", .text = "projects/{project}/databases/(default)/documents" }, .{ .field = "collection_id", .text = "zig-smoke-none" } } },
    .{ .key = "google/devtools/resultstore/v2", .method = "ListTargets", .fills = &.{.{ .field = "parent", .text = "invocations/00000000-0000-4000-8000-000000000000" }} },
};
