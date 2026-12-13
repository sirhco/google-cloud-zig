//! Finds one HTTP rule in the service YAML files published with googleapis.
//!
//! This is not a YAML parser. It knows only how those files write the rules it
//! needs, and reports anything else in such a rule as an error.

const std = @import("std");
const Binding = @import("descriptor.zig").Binding;
const Allocator = std.mem.Allocator;

/// Returns the GET bindings that the "http:" section of "text" gives "selector",
/// such as "google.longrunning.Operations.GetOperation".
pub fn getBindings(arena: Allocator, text: []const u8, selector: []const u8) error{ InvalidServiceYaml, OutOfMemory }![]const Binding {
    var bindings: std.ArrayList(Binding) = .empty;
    var in_http = false;
    var in_rule = false;
    var in_additional = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] != ' ') {
            // A comment does not end the section.
            if (in_rule and line[0] == '#') return error.InvalidServiceYaml;
            if (in_rule) break;
            in_http = std.mem.eql(u8, line, "http:");
            continue;
        }
        if (!in_http) continue;
        if (std.mem.cutPrefix(u8, line, "  - selector: ")) |name| {
            if (in_rule) break;
            in_rule = std.mem.eql(u8, name, selector);
            continue;
        }
        if (!in_rule) continue;
        if (std.mem.eql(u8, line, "    additional_bindings:")) {
            if (in_additional or bindings.items.len == 0) return error.InvalidServiceYaml;
            in_additional = true;
            continue;
        }
        const start = if (in_additional) "    - get: '" else "    get: '";
        if (!in_additional and bindings.items.len > 0) return error.InvalidServiceYaml;
        const rest = std.mem.cutPrefix(u8, line, start) orelse return error.InvalidServiceYaml;
        const path = std.mem.cutSuffix(u8, rest, "'") orelse return error.InvalidServiceYaml;
        // YAML doubles a quote inside quotes.
        if (path.len == 0 or std.mem.findScalar(u8, path, '\'') != null) return error.InvalidServiceYaml;
        const binding: Binding = .{ .verb = "GET", .path = path };
        if (!binding.hasUsableWildcards()) return error.InvalidServiceYaml;
        try bindings.append(arena, binding);
    }
    if (bindings.items.len == 0) return error.InvalidServiceYaml;
    return bindings.items;
}
