//! Exercises the real BigQuery API:
//! zig build test-live-bigquery -Dproject=<id> [-Dlocation=<region>]
//!
//! It creates a dataset with a small table, adds rows with a query, reads them
//! back, and deletes the dataset. Its queries read a few kilobytes, so they fall
//! within BigQuery's free monthly amount. You need permission to create datasets
//! and run queries, such as the roles roles/bigquery.dataEditor and
//! roles/bigquery.jobUser.

const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const wkt = @import("google_cloud_wkt");
const bigquery = @import("google_cloud_bigquery_v2");

pub const Clients = struct {
    datasets: bigquery.DatasetService,
    tables: bigquery.TableService,
    jobs: bigquery.JobService,
};

/// Beyond 2^53, so it is exact only if it travels as a string.
const big = "9007199254740993";

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or args[1].len == 0 or args[2].len == 0) {
        std.debug.print("usage: zig build test-live-bigquery -Dproject=<Google Cloud project ID> [-Dlocation=<region>]\n", .{});
        return 2;
    }

    var auth_diagnostics: auth.Diagnostics = .{};
    var adc = auth.ApplicationDefault.init(init.gpa, init.io, init.environ_map, .{ .diagnostics = &auth_diagnostics }) catch |err| {
        std.debug.print("credentials: {t}: {s}\n", .{ err, auth_diagnostics.message() });
        return 1;
    };
    defer adc.deinit();
    const client_options: gax.ClientOptions = .{ .gpa = init.gpa, .io = init.io, .credentials = adc.credentials() };
    var clients: Clients = undefined;
    clients.datasets = try .init(client_options);
    defer clients.datasets.deinit();
    clients.tables = try .init(client_options);
    defer clients.tables.deinit();
    clients.jobs = try .init(client_options);
    defer clients.jobs.deinit();

    var diagnostics: gax.Diagnostics = .init(init.gpa);
    defer diagnostics.deinit();
    run(init.arena.allocator(), init.io, &clients, args[1], args[2], &diagnostics) catch |err| {
        std.debug.print("FAILED: {t}: {s}\n", .{ err, diagnostics.message });
        return 1;
    };
    std.debug.print("live test passed\n", .{});
    return 0;
}

pub fn run(arena: std.mem.Allocator, io: std.Io, clients: *Clients, project: []const u8, location: []const u8, diagnostics: *gax.Diagnostics) !void {
    const options: gax.CallOptions = .{ .diagnostics = diagnostics };
    var random: [8]u8 = undefined;
    io.random(&random);
    // Dataset names cannot hold hyphens.
    const dataset = try std.fmt.allocPrint(arena, "zig_live_{x:0>16}", .{std.mem.readInt(u64, &random, .little)});
    const table = "people";

    std.debug.print("1. create the dataset {s} in {s}\n", .{ dataset, location });
    // Registered first, because a create that fails here may still succeed on
    // the server.
    var dataset_remains = true;
    defer if (dataset_remains) {
        if (clients.datasets.deleteDataset(.{ .project_id = project, .dataset_id = dataset, .delete_contents = true }, .{})) {
            std.debug.print("deleted the dataset\n", .{});
        } else |err| std.debug.print("could not delete the dataset: {t}. If it exists, delete it with\n" ++
            "  bq rm -r -f --project_id={s} {s}\n", .{ err, project, dataset });
    };
    {
        var created = try clients.datasets.insertDataset(.{
            .project_id = project,
            .dataset = .{
                .dataset_reference = .{ .project_id = project, .dataset_id = dataset },
                .location = location,
                .description = "A test of google-cloud-zig. It can be deleted.",
                .labels = .{ .entries = &.{.{ .key = "created-by", .value = "zig-live-test" }} },
                // Tables delete themselves after an hour, even if this test is interrupted.
                .default_table_expiration_ms = 60 * 60 * 1000,
            },
        }, options);
        defer created.deinit();
        if (!std.mem.eql(u8, (created.value.dataset_reference orelse return error.NoReference).dataset_id, dataset)) return error.WrongName;
        if (!std.ascii.eqlIgnoreCase(created.value.location, location)) return error.WrongLocation;
        if (created.value.default_table_expiration_ms != 60 * 60 * 1000) return error.WrongExpiration;
        if (created.value.creation_time == 0) return error.NoCreationTime;
    }

    std.debug.print("2. create a table with a nested and a repeated field\n", .{});
    {
        var created = try clients.tables.insertTable(.{ .project_id = project, .dataset_id = dataset, .table = .{
            .table_reference = .{ .project_id = project, .dataset_id = dataset, .table_id = table },
            .schema = .{ .fields = &.{
                .{ .name = "name", .type = "STRING", .mode = "REQUIRED" },
                .{ .name = "count", .type = "INT64" },
                .{ .name = "score", .type = "FLOAT64" },
                .{ .name = "tags", .type = "STRING", .mode = "REPEATED" },
                .{ .name = "address", .type = "RECORD", .fields = &.{
                    .{ .name = "city", .type = "STRING" },
                } },
            } },
        } }, options);
        defer created.deinit();
        const schema = created.value.schema orelse return error.NoSchema;
        if (schema.fields.len != 5 or schema.fields[4].fields.len != 1) return error.WrongSchema;
    }

    std.debug.print("3. add three rows with a query that has parameters\n", .{});
    {
        const insert = try std.fmt.allocPrint(arena,
            \\INSERT INTO {s}.{s} (name, count, score, tags, address) VALUES
            \\  (@name, @count, 0.5, ['a', 'b'], STRUCT('Zürich')),
            \\  ('second', 2, NULL, CAST([] AS ARRAY<STRING>), NULL),
            \\  ('third', 3, -1.25, ['c'], STRUCT(CAST(NULL AS STRING)))
        , .{ dataset, table });
        var inserted = try query(clients, project, location, .{
            .query = insert,
            .use_legacy_sql = false,
            .parameter_mode = "NAMED",
            .query_parameters = &.{
                .{ .name = "name", .parameter_type = .{ .type = "STRING" }, .parameter_value = .{ .value = "first \"quoted\" ✓" } },
                .{ .name = "count", .parameter_type = .{ .type = "INT64" }, .parameter_value = .{ .value = big } },
            },
        }, null, options);
        defer inserted.deinit();
        if (inserted.value.num_dml_affected_rows != 3) return error.WrongRowCount;
    }

    std.debug.print("4. read them back, one row on a page\n", .{});
    {
        const select = try std.fmt.allocPrint(arena, "SELECT name, count, score, tags, address FROM {s}.{s} ORDER BY name", .{ dataset, table });
        var first = try query(clients, project, location, .{ .query = select, .use_legacy_sql = false }, 1, options);
        defer first.deinit();
        if (first.value.total_rows != 3) return error.WrongRowCount;
        if (first.value.rows.len != 1) return error.WrongPageSize;
        const row = first.value.rows[0];
        if (!std.mem.eql(u8, try string(try at(row, 0)), "first \"quoted\" ✓")) return error.WrongName;
        if (!std.mem.eql(u8, try string(try at(row, 1)), big)) return error.WrongCount;
        if (try std.fmt.parseFloat(f64, try string(try at(row, 2))) != 0.5) return error.WrongScore;
        const tags = try list(try at(row, 3));
        if (tags.len != 2 or !std.mem.eql(u8, try string(try cell(tags[1])), "b")) return error.WrongTags;
        if (!std.mem.eql(u8, try string(try at(try object(try at(row, 4)), 0)), "Zürich")) return error.WrongCity;

        const job = first.value.job_reference orelse return error.NoJob;
        var token = first.value.page_token;
        var names: [3][]const u8 = undefined;
        names[0] = try string(try at(row, 0));
        var count: usize = 1;
        while (token.len != 0) : (count += 1) {
            if (count == names.len) return error.TooManyRows;
            var page = try clients.jobs.getQueryResults(.{
                .project_id = project,
                .job_id = job.job_id,
                .location = job.location orelse location,
                .page_token = token,
                .max_results = 1,
            }, options);
            defer page.deinit();
            if (page.value.rows.len != 1) return error.WrongPageSize;
            const next = page.value.rows[0];
            names[count] = try arena.dupe(u8, try string(try at(next, 0)));
            // The second row has no score.
            if (count == 1 and try at(next, 2) != .null) return error.ExpectedNull;
            token = try arena.dupe(u8, page.value.page_token);
        }
        if (count != 3) return error.WrongRowCount;
        if (!std.mem.eql(u8, names[1], "second") or !std.mem.eql(u8, names[2], "third")) return error.WrongOrder;
    }

    std.debug.print("5. list the tables, and change the dataset's description\n", .{});
    {
        var pager = clients.tables.listTablesPager(.{ .project_id = project, .dataset_id = dataset, .max_results = 10 }, options);
        defer pager.deinit();
        var count: usize = 0;
        while (try pager.nextItem()) |item| {
            count += 1;
            if (!std.mem.eql(u8, (item.table_reference orelse return error.NoReference).table_id, table)) return error.WrongTable;
        }
        if (count != 1) return error.WrongTableCount;
        var patched = try clients.datasets.patchDataset(.{ .project_id = project, .dataset_id = dataset, .dataset = .{
            .description = "Changed",
        } }, options);
        defer patched.deinit();
        if (!std.mem.eql(u8, patched.value.description orelse "", "Changed")) return error.NotPatched;
        if (!std.mem.eql(u8, patched.value.labels.get("created-by") orelse "", "zig-live-test")) return error.LabelsLost;
    }

    std.debug.print("6. a query with a mistake fails\n", .{});
    if (clients.jobs.query(.{ .project_id = project, .query_request = .{ .query = "SELECT FROM nowhere", .use_legacy_sql = false, .location = location } }, options)) |response| {
        var unexpected = response;
        unexpected.deinit();
        return error.UnexpectedSuccess;
    } else |err| if (err != error.InvalidArgument) return err;

    std.debug.print("7. delete the dataset and its table\n", .{});
    try clients.datasets.deleteDataset(.{ .project_id = project, .dataset_id = dataset, .delete_contents = true }, options);
    dataset_remains = false;
    if (clients.datasets.getDataset(.{ .project_id = project, .dataset_id = dataset }, options)) |response| {
        var unexpected = response;
        unexpected.deinit();
        return error.StillExists;
    } else |err| if (err != error.NotFound) return err;
}

/// Runs a query, waits until it is done, and returns its first page of rows.
fn query(clients: *Clients, project: []const u8, location: []const u8, request: bigquery.QueryRequest, max_results: ?u32, options: gax.CallOptions) !gax.Response(bigquery.GetQueryResultsResponse) {
    var with_location = request;
    with_location.location = location;
    with_location.timeout_ms = 30_000;
    var started = try clients.jobs.query(.{ .project_id = project, .query_request = with_location }, options);
    defer started.deinit();
    for (started.value.errors) |item| std.debug.print("   query error: {s}\n", .{item.message});
    const job = started.value.job_reference orelse return error.NoJob;
    // Each call returns when the job is done, or after the time limit it gives.
    for (0..20) |_| {
        var results = try clients.jobs.getQueryResults(.{
            .project_id = project,
            .job_id = job.job_id,
            .location = job.location orelse location,
            .max_results = max_results,
            .timeout_ms = 10_000,
        }, options);
        if (results.value.job_complete orelse false) return results;
        results.deinit();
    }
    return error.QueryNotDone;
}

/// The value of cell "index" of a row, or of a record in a row.
/// Rows come as {"f": [{"v": <value>}, ...]}, with every number as a string.
fn at(row: wkt.Struct, index: usize) !wkt.Value {
    const f = row.get("f") orelse return error.NotARow;
    if (f != .list or index >= f.list.len) return error.NotARow;
    return cell(f.list[index]);
}

fn cell(item: wkt.Value) !wkt.Value {
    if (item != .object) return error.NotACell;
    return item.object.get("v") orelse error.NotACell;
}

fn string(value: wkt.Value) ![]const u8 {
    return if (value == .string) value.string else error.NotAString;
}

fn list(value: wkt.Value) ![]const wkt.Value {
    return if (value == .list) value.list else error.NotAList;
}

fn object(value: wkt.Value) !wkt.Struct {
    return if (value == .object) value.object else error.NotAnObject;
}
