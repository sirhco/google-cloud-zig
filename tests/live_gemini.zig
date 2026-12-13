//! Exercises the real Vertex AI API with Gemini:
//! zig build test-live-gemini -Dproject=<id> [-Dlocation=<region>] [-Dmodel=<model>]
//!
//! It sends three short prompts, which is billed, and creates nothing. The
//! project needs the Vertex AI API enabled, and you need permission to use
//! models, such as the role roles/aiplatform.user.

const std = @import("std");
const aiplatform = @import("google_cloud_aiplatform_v1");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const Client = aiplatform.PredictionService;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4 or args[1].len == 0 or args[2].len == 0 or args[3].len == 0) {
        std.debug.print("usage: zig build test-live-gemini -Dproject=<Google Cloud project ID> [-Dlocation=<region>] [-Dmodel=<model>]\n", .{});
        return 2;
    }
    const project, const location, const model = .{ args[1], args[2], args[3] };

    var auth_diagnostics: auth.Diagnostics = .{};
    var adc = auth.ApplicationDefault.init(init.gpa, init.io, init.environ_map, .{ .diagnostics = &auth_diagnostics }) catch |err| {
        std.debug.print("credentials: {t}: {s}\n", .{ err, auth_diagnostics.message() });
        return 1;
    };
    defer adc.deinit();
    var client = try Client.init(.{
        .gpa = init.gpa,
        .io = init.io,
        .credentials = adc.credentials(),
        // Each region has an endpoint of its own.
        .endpoint = if (std.mem.eql(u8, location, "global")) null else try std.fmt.allocPrint(arena, "https://{s}-aiplatform.googleapis.com", .{location}),
    });
    defer client.deinit();

    var diagnostics: gax.Diagnostics = .init(init.gpa);
    defer diagnostics.deinit();
    run(arena, init.io, &client, project, location, model, &diagnostics) catch |err| {
        std.debug.print("FAILED: {t}: {s}\n", .{ err, diagnostics.message });
        return 1;
    };
    std.debug.print("live test passed\n", .{});
    return 0;
}

pub fn run(
    arena: std.mem.Allocator,
    io: std.Io,
    client: *Client,
    project: []const u8,
    location: []const u8,
    model: []const u8,
    diagnostics: *gax.Diagnostics,
) !void {
    const options: gax.CallOptions = .{ .diagnostics = diagnostics };
    const models = try std.fmt.allocPrint(arena, "projects/{s}/locations/{s}/publishers/google/models", .{ project, location });
    const name = try std.fmt.allocPrint(arena, "{s}/{s}", .{ models, model });
    const counting = prompt(name, "Write the numbers from 1 to 100 in order, separated by single spaces, and nothing else.");

    std.debug.print("1. stream an answer from {s}\n", .{name});
    {
        const start = std.Io.Clock.awake.now(io);
        var stream = try client.streamGenerateContent(counting, options);
        defer stream.deinit();
        var answer: std.ArrayList(u8) = .empty;
        var responses: usize = 0;
        var finish_reason: aiplatform.Candidate.FinishReason = .finish_reason_unspecified;
        while (try stream.next()) |response| {
            responses += 1;
            const elapsed = start.durationTo(std.Io.Clock.awake.now(io));
            const len = answer.items.len;
            try appendText(arena, &answer, response);
            std.debug.print("   after {d} ms: {d} more bytes\n", .{ elapsed.toMilliseconds(), answer.items.len - len });
            if (response.candidates.len > 0 and response.candidates[0].finish_reason != .finish_reason_unspecified) {
                finish_reason = response.candidates[0].finish_reason;
            }
        }
        std.debug.print("   {d} responses: {s}\n", .{ responses, answer.items });
        if (finish_reason != .stop) {
            std.debug.print("   the model stopped for another reason: {d}\n", .{@backingInt(finish_reason)});
            return error.UnexpectedFinishReason;
        }
        // Every piece must have arrived, in order.
        var numbers = std.mem.tokenizeAny(u8, answer.items, " \r\n");
        for (1..101) |expected| {
            const number = numbers.next() orelse return error.MissingNumber;
            if (try std.fmt.parseInt(usize, number, 10) != expected) return error.WrongNumber;
        }
        if (numbers.next() != null) return error.ExtraText;
    }

    std.debug.print("2. stop reading another answer after its first response\n", .{});
    {
        var stream = try client.streamGenerateContent(counting, options);
        defer stream.deinit();
        if (try stream.next() == null) return error.NoResponse;
    }

    std.debug.print("3. get an answer in one response\n", .{});
    {
        var response = try client.generateContent(prompt(name, "Reply with the single word: hello"), options);
        defer response.deinit();
        var answer: std.ArrayList(u8) = .empty;
        try appendText(arena, &answer, &response.value);
        std.debug.print("   {s}\n", .{std.mem.trim(u8, answer.items, " \r\n")});
        if (answer.items.len == 0) return error.NoText;
    }

    std.debug.print("4. ask for a model that does not exist\n", .{});
    const missing = try std.fmt.allocPrint(arena, "{s}/zig-live-no-such-model", .{models});
    if (client.streamGenerateContent(prompt(missing, "hello"), options)) |started| {
        var stream = started;
        stream.deinit();
        return error.UnexpectedSuccess;
    } else |err| {
        std.debug.print("   {t}: {s}\n", .{ err, diagnostics.message });
        if (err != error.NotFound) return err;
        if (diagnostics.message.len == 0) return error.MissingMessage;
    }
}

/// "text" must be known at compile time, so that the request can point to it.
fn prompt(model: []const u8, comptime text: []const u8) aiplatform.GenerateContentRequest {
    return .{
        .model = model,
        .contents = &.{.{ .role = "user", .parts = &.{.{ .data = .{ .text = text } }} }},
        // Includes what the model uses for thinking.
        .generation_config = .{ .temperature = 0, .max_output_tokens = 4000 },
    };
}

/// Appends the text of the first candidate, without any thoughts.
fn appendText(arena: std.mem.Allocator, answer: *std.ArrayList(u8), response: *const aiplatform.GenerateContentResponse) !void {
    if (response.candidates.len == 0) return;
    const content = response.candidates[0].content orelse return;
    for (content.parts) |part| {
        if (part.thought) continue;
        switch (part.data orelse continue) {
            .text => |text| try answer.appendSlice(arena, text),
            else => {},
        }
    }
}
