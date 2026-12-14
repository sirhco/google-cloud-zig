//! Exercises the real Cloud Healthcare API:
//! zig build test-live-healthcare -Dproject=<id> [-Dlocation=<region>]
//!
//! It creates a dataset with one made-up patient and one tiny made-up image file
//! without pixels, and deletes it again. You need permission to create and delete
//! datasets and what is in them, such as the roles roles/healthcare.datasetAdmin,
//! roles/healthcare.fhirStoreAdmin, roles/healthcare.fhirResourceEditor,
//! roles/healthcare.dicomStoreAdmin and roles/healthcare.dicomEditor.

const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const healthcare = @import("google_cloud_healthcare_v1");
const Settling = @import("support/Settling.zig");
const Allocator = std.mem.Allocator;
const Client = healthcare.CloudHealthcare;

const fhir_json = "application/fhir+json; charset=utf-8";

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or args[1].len == 0 or args[2].len == 0) {
        std.debug.print("usage: zig build test-live-healthcare -Dproject=<Google Cloud project ID> [-Dlocation=<region>]\n", .{});
        return 2;
    }

    var auth_diagnostics: auth.Diagnostics = .{};
    var adc = auth.ApplicationDefault.init(init.gpa, init.io, init.environ_map, .{ .diagnostics = &auth_diagnostics }) catch |err| {
        std.debug.print("credentials: {t}: {s}\n", .{ err, auth_diagnostics.message() });
        return 1;
    };
    defer adc.deinit();
    var client = try Client.init(.{ .gpa = init.gpa, .io = init.io, .credentials = adc.credentials() });
    defer client.deinit();

    var diagnostics: gax.Diagnostics = .init(init.gpa);
    defer diagnostics.deinit();
    run(init.arena.allocator(), init.io, &client, args[1], args[2], &diagnostics) catch |err| {
        std.debug.print("FAILED: {t}: {s}\n", .{ err, diagnostics.message });
        return 1;
    };
    std.debug.print("live test passed\n", .{});
    return 0;
}

pub fn run(
    arena: Allocator,
    io: std.Io,
    client: *Client,
    project: []const u8,
    location: []const u8,
    diagnostics: *gax.Diagnostics,
) !void {
    const options: gax.CallOptions = .{ .diagnostics = diagnostics };
    var random: [8]u8 = undefined;
    io.random(&random);
    const number = std.mem.readInt(u64, &random, .little);
    const dataset_id = try std.fmt.allocPrint(arena, "zig-live-{x:0>16}", .{number});
    const parent = try std.fmt.allocPrint(arena, "projects/{s}/locations/{s}", .{ project, location });
    const dataset = try std.fmt.allocPrint(arena, "{s}/datasets/{s}", .{ parent, dataset_id });

    std.debug.print("1. create {s}\n", .{dataset});
    // Registered first, because a create that fails here may still succeed on
    // the server.
    var dataset_remains = true;
    defer if (dataset_remains) {
        if (client.projectsLocationsDatasetsDelete(.{ .name = dataset }, .{})) {
            std.debug.print("deleted the dataset\n", .{});
        } else |err| std.debug.print("could not delete the dataset: {t}. If it exists, remove it with:\n" ++
            "  gcloud healthcare datasets delete {s} --project={s} --location={s}\n", .{ err, dataset_id, project, location });
    };
    var creating = try client.projectsLocationsDatasetsCreate(.{ .parent = parent, .dataset_id = dataset_id, .body = .{} }, options);
    defer creating.deinit();
    std.debug.print("   the service is creating it: {s}\n", .{creating.value.name});
    const creation: Settling = .initLimit(io, .fromSeconds(15 * 60));
    while (true) {
        var now = try client.projectsLocationsDatasetsOperationsGet(.{ .name = creating.value.name }, options);
        defer now.deinit();
        if (now.value.@"error") |status| {
            std.debug.print("   {s}\n", .{status.message});
            return error.DatasetNotCreated;
        }
        if (now.value.done orelse false) break;
        if (!try creation.pause()) {
            for ([_][]const u8{ "createTime", "endTime", "logsUrl" }) |key| {
                const value = if (now.value.metadata) |metadata| metadata.get(key) else null;
                if (value) |v| if (v == .string) std.debug.print("   {s}: {s}\n", .{ key, v.string });
            }
            return error.DatasetNotCreated;
        }
    }

    std.debug.print("2. create a store for patient records\n", .{});
    var records = try client.projectsLocationsDatasetsFhirStoresCreate(.{
        .parent = dataset,
        .fhir_store_id = "records",
        .body = .{ .version = "R4" },
    }, options);
    defer records.deinit();
    const record_store = try std.fmt.allocPrint(arena, "{s}/fhirStores/records", .{dataset});
    if (!std.mem.eql(u8, records.value.version, "R4")) return error.WrongVersion;

    std.debug.print("3. store a made-up patient\n", .{});
    var created = try client.projectsLocationsDatasetsFhirStoresFhirCreate(.{
        .parent = record_store,
        .type = "Patient",
        .body = .{
            .content_type = fhir_json,
            .data =
            \\{"resourceType":"Patient","active":true,"name":[{"family":"Müller-Test","given":["Zig"]}]}
            ,
        },
    }, options);
    defer created.deinit();
    if (created.http_status != 201) return error.WrongStatus;
    const first = try parsePatient(arena, created.data);
    const patient = try std.fmt.allocPrint(arena, "{s}/fhir/Patient/{s}", .{ record_store, first.id });

    std.debug.print("4. read the patient\n", .{});
    var read = try client.projectsLocationsDatasetsFhirStoresFhirRead(.{ .name = patient }, options);
    defer read.deinit();
    if (!std.mem.startsWith(u8, read.content_type, "application/fhir+json")) return error.WrongContentType;
    const stored = try parsePatient(arena, read.data);
    if (!stored.active or stored.name.len != 1 or !std.mem.eql(u8, stored.name[0].family, "Müller-Test")) return error.WrongPatient;
    const version = try arena.dupe(u8, read.header("ETag") orelse return error.MissingVersion);

    std.debug.print("5. change the patient, but only the version just read\n", .{});
    const changed_data = try std.fmt.allocPrint(arena,
        \\{{"resourceType":"Patient","id":"{s}","active":false,"name":[{{"family":"Müller-Test"}}]}}
    , .{first.id});
    const update: healthcare.ProjectsLocationsDatasetsFhirStoresFhirUpdateRequest = .{
        .name = patient,
        .body = .{ .content_type = fhir_json, .data = changed_data },
    };
    const only_version: gax.CallOptions = .{ .diagnostics = diagnostics, .headers = &.{.{ .name = "If-Match", .value = version }} };
    var updated = try client.projectsLocationsDatasetsFhirStoresFhirUpdate(update, only_version);
    defer updated.deinit();
    if ((try parsePatient(arena, updated.data)).active) return error.NotUpdated;
    if (client.projectsLocationsDatasetsFhirStoresFhirUpdate(update, only_version)) |response| {
        var replaced = response;
        replaced.deinit();
        return error.Replaced;
    } else |err| if (err != error.FailedPrecondition) return err;

    std.debug.print("6. patch the patient\n", .{});
    var patched = try client.projectsLocationsDatasetsFhirStoresFhirPatch(.{ .name = patient, .body = .{
        .content_type = "application/json-patch+json",
        .data =
        \\[{"op":"replace","path":"/active","value":true}]
        ,
    } }, options);
    defer patched.deinit();
    if (!(try parsePatient(arena, patched.data)).active) return error.NotPatched;

    std.debug.print("7. search for the patient, and for someone else\n", .{});
    const searching: Settling = .init(io);
    while (try countPatients(arena, client, record_store, "Müller-Test", diagnostics) != 1) {
        if (!try searching.pause()) return error.NotFoundBySearch;
    }
    if (try countPatients(arena, client, record_store, "Nobody", diagnostics) != 0) return error.ParameterIgnored;

    std.debug.print("8. ask for a patient who does not exist\n", .{});
    const nobody = try std.fmt.allocPrint(arena, "{s}/fhir/Patient/nobody", .{record_store});
    if (client.projectsLocationsDatasetsFhirStoresFhirRead(.{ .name = nobody }, options)) |response| {
        var unexpected = response;
        unexpected.deinit();
        return error.UnexpectedPatient;
    } else |err| if (err != error.NotFound) return err;
    if (std.mem.find(u8, diagnostics.message, "OperationOutcome") == null) return error.MissingErrorDetails;

    std.debug.print("9. create a store for images\n", .{});
    var images = try client.projectsLocationsDatasetsDicomStoresCreate(.{ .parent = dataset, .dicom_store_id = "images", .body = .{} }, options);
    defer images.deinit();
    const image_store = try std.fmt.allocPrint(arena, "{s}/dicomStores/images", .{dataset});

    std.debug.print("10. store an image file\n", .{});
    const study = try std.fmt.allocPrint(arena, "2.25.{d}1", .{number});
    const series = try std.fmt.allocPrint(arena, "2.25.{d}2", .{number});
    const instance = try std.fmt.allocPrint(arena, "2.25.{d}3", .{number});
    var image_stored = try client.projectsLocationsDatasetsDicomStoresStoreInstances(.{
        .parent = image_store,
        .dicom_web_path = "studies",
        .body = .{ .content_type = "application/dicom", .data = try imageFile(arena, study, series, instance) },
    }, .{ .diagnostics = diagnostics, .headers = &.{.{ .name = "Accept", .value = "application/dicom+json" }} });
    defer image_stored.deinit();
    if (image_stored.http_status != 200) return error.NotStored;

    std.debug.print("11. search for it\n", .{});
    const finding: Settling = .init(io);
    while (true) {
        var found = try client.projectsLocationsDatasetsDicomStoresSearchForStudies(.{ .parent = image_store, .dicom_web_path = "studies" }, .{
            .diagnostics = diagnostics,
            .headers = &.{.{ .name = "Accept", .value = "application/dicom+json" }},
            .query = &.{.{ .name = "PatientID", .value = "zig-test" }},
        });
        defer found.deinit();
        if (std.mem.find(u8, found.data, study) != null) break;
        if (!try finding.pause()) return error.NotFoundBySearch;
    }

    std.debug.print("12. fetch it as a file\n", .{});
    var image = try client.projectsLocationsDatasetsDicomStoresStudiesSeriesInstancesRetrieveInstance(.{
        .parent = image_store,
        .dicom_web_path = try std.fmt.allocPrint(arena, "studies/{s}/series/{s}/instances/{s}", .{ study, series, instance }),
    }, .{ .diagnostics = diagnostics, .headers = &.{.{ .name = "Accept", .value = "application/dicom; transfer-syntax=*" }} });
    defer image.deinit();
    // The service may write the header of the file anew, but not what follows.
    if (image.data.len < 132 or !std.mem.eql(u8, image.data[128..132], "DICM")) return error.WrongFile;
    if (!std.mem.endsWith(u8, image.data, try imageContent(arena, study, series, instance))) return error.WrongFile;

    std.debug.print("13. delete the patient and the dataset\n", .{});
    var deleted = try client.projectsLocationsDatasetsFhirStoresFhirDelete(.{ .name = patient }, options);
    deleted.deinit();
    if (client.projectsLocationsDatasetsFhirStoresFhirRead(.{ .name = patient }, options)) |response| {
        var unexpected = response;
        unexpected.deinit();
        return error.PatientRemains;
        // FHIR says 410 Gone for a resource that was deleted.
    } else |err| if (err != error.NotFound and diagnostics.http_status != 410) return err;
    try client.projectsLocationsDatasetsDelete(.{ .name = dataset }, options);
    dataset_remains = false;
}

const Patient = struct {
    id: []const u8,
    active: bool = false,
    name: []const struct { family: []const u8 = "" } = &.{},
};

fn parsePatient(arena: Allocator, data: []const u8) !Patient {
    return std.json.parseFromSliceLeaky(Patient, arena, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

fn countPatients(arena: Allocator, client: *Client, store: []const u8, family: []const u8, diagnostics: *gax.Diagnostics) !usize {
    var found = try client.projectsLocationsDatasetsFhirStoresFhirSearchType(.{
        .parent = store,
        .resource_type = "Patient",
        .body = .{ .content_type = fhir_json },
    }, .{ .diagnostics = diagnostics, .query = &.{.{ .name = "family:exact", .value = family }} });
    defer found.deinit();
    const Bundle = struct { entry: []const struct { resource: Patient } = &.{} };
    const bundle = try std.json.parseFromSliceLeaky(Bundle, arena, found.data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    return bundle.entry.len;
}

const secondary_capture = "1.2.840.10008.5.1.4.1.1.7";

/// Returns a DICOM file without pixels.
fn imageFile(arena: Allocator, study: []const u8, series: []const u8, instance: []const u8) ![]const u8 {
    var header: std.Io.Writer.Allocating = .init(arena);
    try writeElement(&header.writer, 0x0002, 0x0001, "OB", "\x00\x01");
    try writeElement(&header.writer, 0x0002, 0x0002, "UI", secondary_capture);
    try writeElement(&header.writer, 0x0002, 0x0003, "UI", instance);
    // Explicit VR Little Endian, which writeElement writes.
    try writeElement(&header.writer, 0x0002, 0x0010, "UI", "1.2.840.10008.1.2.1");
    try writeElement(&header.writer, 0x0002, 0x0012, "UI", "2.25.1");

    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.splatByteAll(0, 128);
    try out.writer.writeAll("DICM");
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(header.written().len), .little);
    try writeElement(&out.writer, 0x0002, 0x0000, "UL", &length);
    try out.writer.writeAll(header.written());
    try out.writer.writeAll(try imageContent(arena, study, series, instance));
    return out.written();
}

fn imageContent(arena: Allocator, study: []const u8, series: []const u8, instance: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try writeElement(&out.writer, 0x0008, 0x0016, "UI", secondary_capture);
    try writeElement(&out.writer, 0x0008, 0x0018, "UI", instance);
    try writeElement(&out.writer, 0x0008, 0x0060, "CS", "OT");
    try writeElement(&out.writer, 0x0010, 0x0010, "PN", "Test^Zig");
    try writeElement(&out.writer, 0x0010, 0x0020, "LO", "zig-test");
    try writeElement(&out.writer, 0x0020, 0x000d, "UI", study);
    try writeElement(&out.writer, 0x0020, 0x000e, "UI", series);
    return out.written();
}

fn writeElement(w: *std.Io.Writer, group: u16, element: u16, vr: *const [2]u8, value: []const u8) !void {
    // Values have an even length. Text is padded with a space, the others with zero.
    const is_padded = value.len % 2 == 1;
    const length = value.len + @intFromBool(is_padded);
    try w.writeInt(u16, group, .little);
    try w.writeInt(u16, element, .little);
    try w.writeAll(vr);
    if (std.mem.eql(u8, vr, "OB")) {
        try w.writeInt(u16, 0, .little);
        try w.writeInt(u32, @intCast(length), .little);
    } else try w.writeInt(u16, @intCast(length), .little);
    try w.writeAll(value);
    if (is_padded) try w.writeByte(if (std.mem.eql(u8, vr, "UI") or std.mem.eql(u8, vr, "OB")) 0 else ' ');
}
