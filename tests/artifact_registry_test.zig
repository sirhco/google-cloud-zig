const std = @import("std");
const artifactregistry = @import("google_devtools_artifactregistry_v1");
const auth = @import("google_cloud_auth");
const fake = @import("fake_server");
const gax = @import("google_cloud_gax");
const iam = @import("google_iam_v1");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const gpa = testing.allocator;
const io = testing.io;
const Client = artifactregistry.ArtifactRegistry;

const alt = "%24alt=json%3Benum-encoding%3Dint";
const project = "projects/p";
const parent = project ++ "/locations/us-east1";
const repo = parent ++ "/repositories/r";
const package = repo ++ "/packages/k";
const version = package ++ "/versions/1.0";
const tag = package ++ "/tags/latest";
const operation_name = parent ++ "/operations/o";
const mask: @import("google_cloud_wkt").FieldMask = .{ .paths = &.{"description"} };

fn connect(server: *fake.FakeServer) !Client {
    return .init(.{ .gpa = gpa, .io = io, .credentials = auth.anonymous, .endpoint = try server.url("") });
}

const Checker = struct {
    client: *Client,
    server: *fake.FakeServer,

    /// Calls a method, frees what it returns, and checks what the server
    /// received. "path" comes after "/v1/", and "query" before the fixed part.
    fn check(
        c: Checker,
        comptime method: []const u8,
        request: @typeInfo(@TypeOf(@field(Client, method))).@"fn".param_types[1].?,
        http_method: std.http.Method,
        comptime path: []const u8,
        comptime query: []const u8,
        body: []const u8,
    ) !void {
        const index = c.server.requestCount();
        const result = try @field(Client, method)(c.client, request, .{});
        if (@TypeOf(result) != void) {
            var response = result;
            response.deinit();
        }
        const sent = c.server.request(index);
        errdefer std.debug.print("method {s} sent {s} {s}\n", .{ method, sent.target, sent.body });
        try testing.expectEqual(http_method, sent.method);
        try testing.expectEqualStrings("/v1/" ++ path ++ "?" ++ query ++ alt, sent.target);
        try testing.expectEqualStrings(body, sent.body);
    }
};

fn anyOperation(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
    return .{ .body = "{\"name\":\"" ++ operation_name ++ "\"}" };
}

test "all 50 methods send the documented request" {
    const server = try fake.FakeServer.create(gpa, io, null, anyOperation);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    const c: Checker = .{ .client = &client, .server = server };

    try c.check("listDockerImages", .{ .parent = repo, .page_size = 5, .order_by = "name" }, .GET, repo ++ "/dockerImages", "pageSize=5&orderBy=name&", "");
    try c.check("getDockerImage", .{ .name = repo ++ "/dockerImages/nginx@sha256:e9" }, .GET, repo ++ "/dockerImages/nginx%40sha256%3Ae9", "", "");
    try c.check("listMavenArtifacts", .{ .parent = repo }, .GET, repo ++ "/mavenArtifacts", "", "");
    try c.check("getMavenArtifact", .{ .name = repo ++ "/mavenArtifacts/a" }, .GET, repo ++ "/mavenArtifacts/a", "", "");
    try c.check("listNpmPackages", .{ .parent = repo }, .GET, repo ++ "/npmPackages", "", "");
    try c.check("getNpmPackage", .{ .name = repo ++ "/npmPackages/a" }, .GET, repo ++ "/npmPackages/a", "", "");
    try c.check("listPythonPackages", .{ .parent = repo }, .GET, repo ++ "/pythonPackages", "", "");
    try c.check("getPythonPackage", .{ .name = repo ++ "/pythonPackages/a" }, .GET, repo ++ "/pythonPackages/a", "", "");
    try c.check("importAptArtifacts", .{ .parent = repo, .source = .{ .gcs_source = .{ .uris = &.{"gs://b/o"}, .use_wildcards = true } } }, .POST, repo ++ "/aptArtifacts:import", "", "{\"gcsSource\":{\"uris\":[\"gs://b/o\"],\"useWildcards\":true}}");
    try c.check("importYumArtifacts", .{ .parent = repo, .source = .{ .gcs_source = .{ .uris = &.{"gs://b/o"} } } }, .POST, repo ++ "/yumArtifacts:import", "", "{\"gcsSource\":{\"uris\":[\"gs://b/o\"]}}");

    try c.check("listRepositories", .{ .parent = parent, .filter = "name=\"a\"" }, .GET, parent ++ "/repositories", "filter=name%3D%22a%22&", "");
    try c.check("getRepository", .{ .name = repo }, .GET, repo, "", "");
    try c.check("createRepository", .{
        .parent = parent,
        .repository_id = "r",
        .repository = .{
            .format = .docker,
            .format_config = .{ .docker_config = .{ .immutable_tags = true } },
            .cleanup_policies = .{ .entries = &.{.{ .key = "old", .value = .{
                .id = "old",
                .action = .delete,
                .condition_type = .{ .condition = .{ .tag_state = .untagged, .older_than = .fromSeconds(86400) } },
            } }} },
        },
    }, .POST, parent ++ "/repositories", "repositoryId=r&", "{\"dockerConfig\":{\"immutableTags\":true},\"format\":1,\"cleanupPolicies\":{\"old\":" ++
        "{\"condition\":{\"tagState\":2,\"olderThan\":\"86400s\"},\"id\":\"old\",\"action\":1}}}");
    try c.check("updateRepository", .{ .repository = .{ .name = repo, .description = "d" }, .update_mask = mask }, .PATCH, repo, "updateMask=description&", "{\"name\":\"" ++ repo ++ "\",\"description\":\"d\"}");
    try c.check("deleteRepository", .{ .name = repo }, .DELETE, repo, "", "");

    try c.check("listPackages", .{ .parent = repo }, .GET, repo ++ "/packages", "", "");
    try c.check("getPackage", .{ .name = package }, .GET, package, "", "");
    try c.check("updatePackage", .{ .package = .{ .name = package, .annotations = .{ .entries = &.{.{ .key = "a", .value = "b" }} } } }, .PATCH, package, "", "{\"name\":\"" ++ package ++ "\",\"annotations\":{\"a\":\"b\"}}");
    try c.check("deletePackage", .{ .name = package }, .DELETE, package, "", "");
    try c.check("listVersions", .{ .parent = package, .view = .full }, .GET, package ++ "/versions", "view=2&", "");
    try c.check("getVersion", .{ .name = version, .view = .basic }, .GET, version, "view=1&", "");
    try c.check("updateVersion", .{ .version = .{
        .name = version,
        .metadata = .{ .entries = &.{.{ .key = "size", .value = .{ .number = 1 } }} },
    } }, .PATCH, version, "", "{\"name\":\"" ++ version ++ "\",\"metadata\":{\"size\":1}}");
    try c.check("deleteVersion", .{ .name = version, .force = true }, .DELETE, version, "force=true&", "");
    try c.check("batchDeleteVersions", .{ .parent = package, .names = &.{version}, .validate_only = true }, .POST, package ++ "/versions:batchDelete", "", "{\"names\":[\"" ++ version ++ "\"],\"validateOnly\":true}");

    try c.check("listFiles", .{ .parent = repo }, .GET, repo ++ "/files", "", "");
    // The name holds an escaped slash, whose "%" is escaped again in the URL.
    try c.check("getFile", .{ .name = repo ++ "/files/a%2Fb.txt" }, .GET, repo ++ "/files/a%252Fb.txt", "", "");
    try c.check("getFile", .{ .name = repo ++ "/files/a/b.txt" }, .GET, repo ++ "/files/a/b.txt", "", "");
    try c.check("updateFile", .{ .file = .{ .name = repo ++ "/files/a%2Fb", .annotations = .{ .entries = &.{.{ .key = "a", .value = "b" }} } } }, .PATCH, repo ++ "/files/a%252Fb", "", "{\"name\":\"" ++ repo ++ "/files/a%2Fb\",\"annotations\":{\"a\":\"b\"}}");
    try c.check("deleteFile", .{ .name = repo ++ "/files/f" }, .DELETE, repo ++ "/files/f", "", "");

    try c.check("listTags", .{ .parent = package }, .GET, package ++ "/tags", "", "");
    try c.check("getTag", .{ .name = tag }, .GET, tag, "", "");
    try c.check("createTag", .{ .parent = package, .tag_id = "latest", .tag = .{ .version = version } }, .POST, package ++ "/tags", "tagId=latest&", "{\"version\":\"" ++ version ++ "\"}");
    try c.check("updateTag", .{ .tag = .{ .name = tag, .version = version } }, .PATCH, tag, "", "{\"name\":\"" ++ tag ++ "\",\"version\":\"" ++ version ++ "\"}");
    try c.check("deleteTag", .{ .name = tag }, .DELETE, tag, "", "");
    const rule = repo ++ "/rules/u";
    try c.check("createRule", .{ .parent = repo, .rule_id = "u", .rule = .{ .action = .deny, .operation = .download, .condition = .{ .expression = "true" } } }, .POST, repo ++ "/rules", "ruleId=u&", "{\"action\":2,\"operation\":1,\"condition\":{\"expression\":\"true\"}}");
    try c.check("listRules", .{ .parent = repo }, .GET, repo ++ "/rules", "", "");
    try c.check("getRule", .{ .name = rule }, .GET, rule, "", "");
    try c.check("updateRule", .{ .rule = .{ .name = rule, .action = .allow } }, .PATCH, rule, "", "{\"name\":\"" ++ rule ++ "\",\"action\":1}");
    try c.check("deleteRule", .{ .name = rule }, .DELETE, rule, "", "");

    try c.check("setIamPolicy", .{ .resource = repo, .policy = .{ .version = 3 } }, .POST, repo ++ ":setIamPolicy", "", "{\"policy\":{\"version\":3}}");
    try c.check("getIamPolicy", .{ .resource = repo, .options = .{ .requested_policy_version = 3 } }, .GET, repo ++ ":getIamPolicy", "options.requestedPolicyVersion=3&", "");
    try c.check("testIamPermissions", .{ .resource = repo, .permissions = &.{"a.b.c"} }, .POST, repo ++ ":testIamPermissions", "", "{\"permissions\":[\"a.b.c\"]}");
    try c.check("getProjectSettings", .{ .name = project ++ "/projectSettings" }, .GET, project ++ "/projectSettings", "", "");
    try c.check("updateProjectSettings", .{ .project_settings = .{ .name = project ++ "/projectSettings", .pull_percent = 5 } }, .PATCH, project ++ "/projectSettings", "", "{\"name\":\"" ++ project ++ "/projectSettings\",\"pullPercent\":5}");
    try c.check("getVPCSCConfig", .{ .name = parent ++ "/vpcscConfig" }, .GET, parent ++ "/vpcscConfig", "", "");
    try c.check("updateVPCSCConfig", .{ .vpcsc_config = .{ .name = parent ++ "/vpcscConfig", .vpcsc_policy = .deny } }, .PATCH, parent ++ "/vpcscConfig", "", "{\"name\":\"" ++ parent ++ "/vpcscConfig\",\"vpcscPolicy\":1}");

    const attachment = repo ++ "/attachments/t";
    try c.check("listAttachments", .{ .parent = repo }, .GET, repo ++ "/attachments", "", "");
    try c.check("getAttachment", .{ .name = attachment }, .GET, attachment, "", "");
    try c.check("createAttachment", .{ .parent = repo, .attachment_id = "t", .attachment = .{ .target = version, .type = "text/plain" } }, .POST, repo ++ "/attachments", "attachmentId=t&", "{\"target\":\"" ++ version ++ "\",\"type\":\"text/plain\"}");
    try c.check("deleteAttachment", .{ .name = attachment }, .DELETE, attachment, "", "");
    try c.check("exportArtifact", .{
        .repository = repo,
        .source_artifact = .{ .source_tag = tag },
        .destination = .{ .gcs_path = "b/o" },
    }, .POST, repo ++ ":exportArtifact", "", "{\"sourceTag\":\"" ++ tag ++ "\",\"gcsPath\":\"b/o\"}");

    // Every method once, and getFile twice.
    try testing.expectEqual(51, server.requestCount());
    const names = @typeInfo(Client.methods).@"struct".decl_names;
    try testing.expectEqual(51, names.len); // The 50 methods, and the check on operations.
    inline for (names) |name| {
        if (comptime std.mem.eql(u8, name, "get_operation")) continue;
        const method: gax.Method = @field(Client.methods, name);
        try testing.expectEqual(60, method.timeout.toSeconds());
        try testing.expectEqual(1, method.retry.max_attempts);
    }
}

test "a file name that fits no URL is refused" {
    const server = try fake.FakeServer.create(gpa, io, null, anyOperation);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    for ([_][]const u8{ repo, repo ++ "/files/", repo ++ "/files/../x", repo ++ "/packages/a" }) |name| {
        try testing.expectError(error.InvalidRequest, client.getFile(.{ .name = name }, .{}));
    }
    // Only getFile accepts slashes in the file's own name.
    try testing.expectError(error.InvalidRequest, client.deleteFile(.{ .name = repo ++ "/files/a/b" }, .{}));
    try testing.expectEqual(0, server.requestCount());
}

test "free-form metadata, hashes and cleanup policies are decoded" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .body = switch (index) {
                0 => "{\"name\":\"" ++ version ++ "\",\"metadata\":{\"imageSizeBytes\":\"12\",\"layers\":[1.5,null],\"nested\":{\"ok\":true}}," ++
                    "\"relatedTags\":[{\"name\":\"" ++ tag ++ "\"}]}",
                1 => "{\"name\":\"f\",\"sizeBytes\":\"5\",\"hashes\":[{\"type\":1,\"value\":\"aGk=\"}],\"createTime\":\"2024-02-29T12:34:56Z\"}",
                else => "{\"format\":11,\"mode\":1,\"sizeBytes\":\"7\",\"cleanupPolicies\":{\"k\":{\"action\":\"KEEP\",\"mostRecentVersions\":{\"keepCount\":0}}}}",
            } };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();

    var read = try client.getVersion(.{ .name = version }, .{});
    defer read.deinit();
    const metadata = read.value.metadata.?;
    try testing.expectEqualStrings("12", metadata.get("imageSizeBytes").?.string);
    try testing.expectEqual(1.5, metadata.get("layers").?.list[0].number);
    try testing.expectEqual(.null, metadata.get("layers").?.list[1]);
    try testing.expect(metadata.get("nested").?.object.get("ok").?.bool);
    try testing.expectEqualStrings(tag, read.value.related_tags[0].name);

    var file = try client.getFile(.{ .name = repo ++ "/files/f" }, .{});
    defer file.deinit();
    try testing.expectEqual(5, file.value.size_bytes);
    try testing.expectEqual(.sha256, file.value.hashes[0].type);
    try testing.expectEqualStrings("hi", file.value.hashes[0].value);
    try testing.expectEqual(1709210096, file.value.create_time.?.seconds);

    var repository = try client.getRepository(.{ .name = repo }, .{});
    defer repository.deinit();
    try testing.expectEqual(.generic, repository.value.format);
    try testing.expectEqual(.standard_repository, repository.value.mode);
    const policy = repository.value.cleanup_policies.get("k").?;
    try testing.expectEqual(.keep, policy.action);
    try testing.expectEqual(0, policy.condition_type.?.most_recent_versions.keep_count);
}

test "every pager walks items across pages" {
    inline for (.{
        .{ "listDockerImagesPager", repo, "dockerImages" },
        .{ "listMavenArtifactsPager", repo, "mavenArtifacts" },
        .{ "listNpmPackagesPager", repo, "npmPackages" },
        .{ "listPythonPackagesPager", repo, "pythonPackages" },
        .{ "listRepositoriesPager", parent, "repositories" },
        .{ "listPackagesPager", repo, "packages" },
        .{ "listVersionsPager", package, "versions" },
        .{ "listFilesPager", repo, "files" },
        .{ "listTagsPager", package, "tags" },
        .{ "listRulesPager", repo, "rules" },
        .{ "listAttachmentsPager", repo, "attachments" },
    }) |case| {
        const function, const container, const field = case;
        errdefer std.debug.print("pager: {s}\n", .{function});
        const server = try fake.FakeServer.create(gpa, io, null, struct {
            fn handle(_: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
                return .{ .body = if (index == 0)
                    "{\"" ++ field ++ "\":[{\"name\":\"a\"}],\"nextPageToken\":\"two\"}"
                else
                    "{\"" ++ field ++ "\":[{\"name\":\"b\"}]}" };
            }
        }.handle);
        defer server.destroy();
        var client = try connect(server);
        defer client.deinit();
        var pager = @field(Client, function)(&client, .{ .parent = container }, .{});
        defer pager.deinit();
        for ([_][]const u8{ "a", "b" }) |expected| try testing.expectEqualStrings(expected, (try pager.nextItem()).?.name);
        try testing.expectEqual(null, try pager.nextItem());
        try testing.expectEqualStrings("/v1/" ++ container ++ "/" ++ field ++ "?pageToken=two&" ++ alt, server.request(1).target);
    }
}

test "operations have the documented results and metadata" {
    const ar = artifactregistry;
    const Empty = @import("google_cloud_wkt").Empty;
    inline for (.{
        .{ "ImportAptArtifacts", ar.ImportAptArtifactsResponse, ar.ImportAptArtifactsMetadata },
        .{ "ImportYumArtifacts", ar.ImportYumArtifactsResponse, ar.ImportYumArtifactsMetadata },
        .{ "CreateRepository", ar.Repository, ar.OperationMetadata },
        .{ "DeleteRepository", Empty, ar.OperationMetadata },
        .{ "DeletePackage", Empty, ar.OperationMetadata },
        .{ "DeleteVersion", Empty, ar.OperationMetadata },
        .{ "BatchDeleteVersions", Empty, ar.BatchDeleteVersionsMetadata },
        .{ "DeleteFile", Empty, ar.OperationMetadata },
        .{ "CreateAttachment", ar.Attachment, ar.OperationMetadata },
        .{ "DeleteAttachment", Empty, ar.OperationMetadata },
        .{ "ExportArtifact", ar.ExportArtifactResponse, ar.ExportArtifactMetadata },
    }) |case| {
        const name, const Result, const Metadata = case;
        errdefer std.debug.print("operation: {s}\n", .{name});
        try testing.expect(@field(Client, name ++ "Operation") == gax.Operation(Result, Metadata, Client.methods.get_operation));
    }
}

test "creating and deleting a repository wait for their operations" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
            const start = "{\"name\":\"" ++ operation_name ++ "\",\"metadata\":{\"@type\":\"type.googleapis.com/google.devtools.artifactregistry.v1.OperationMetadata\"}";
            return .{ .body = switch (index) {
                0, 2 => start ++ "}",
                1 => start ++ ",\"done\":true,\"response\":{\"@type\":\"type.googleapis.com/google.devtools.artifactregistry.v1.Repository\",\"name\":\"" ++ repo ++ "\"}}",
                else => start ++ ",\"done\":true,\"response\":{\"@type\":\"type.googleapis.com/google.protobuf.Empty\",\"value\":{}}}",
            } };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    const wait: gax.WaitOptions = .{ .initial_interval = .fromMilliseconds(1) };

    var creating = try client.createRepository(.{ .parent = parent, .repository_id = "r", .repository = .{ .format = .generic } }, .{});
    defer creating.deinit();
    var created = try creating.wait(wait);
    defer created.deinit();
    try testing.expectEqualStrings(repo, created.value.name);
    try testing.expectEqualStrings("/v1/" ++ operation_name ++ "?" ++ alt, server.request(1).target);

    var deleting = try client.deleteRepository(.{ .name = repo }, .{});
    defer deleting.deinit();
    try deleting.wait(wait);
    try testing.expectEqual(4, server.requestCount());
}
