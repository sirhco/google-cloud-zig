const std = @import("std");
const errors = @import("errors.zig");
const options_ = @import("options.zig");
const Transport = @import("Transport.zig");
const Error = errors.Error;

/// Walks through the pages of a List method. Use either nextPage or nextItem,
/// not both. Memory behind the request and the options is borrowed until deinit.
pub fn Pager(
    comptime Request: type,
    comptime Page: type,
    comptime method: options_.Method,
    /// The repeated field of Page that holds the items.
    comptime items_field: []const u8,
) type {
    return struct {
        transport: *Transport,
        request: Request,
        options: options_.CallOptions,
        /// Owned copy of the token for the next page.
        token: ?[]u8 = null,
        finished: bool = false,
        style: enum { undecided, pages, items } = .undecided,
        page: ?options_.Response(Page) = null,
        index: usize = 0,

        const Self = @This();
        pub const Item = @typeInfo(@FieldType(Page, items_field)).pointer.child;

        pub fn init(transport: *Transport, request: Request, options: options_.CallOptions) Self {
            return .{ .transport = transport, .request = request, .options = options };
        }

        pub fn deinit(pager: *Self) void {
            if (pager.page) |*page| page.deinit();
            if (pager.token) |token| pager.transport.gpa.free(token);
            pager.* = undefined;
        }

        /// Returns the next page, which the caller must deinit, or null at the end.
        pub fn nextPage(pager: *Self) Error!?options_.Response(Page) {
            std.debug.assert(pager.style != .items);
            pager.style = .pages;
            return pager.fetch();
        }

        /// Returns the next item, or null at the end. The item is valid until
        /// the next call or deinit.
        pub fn nextItem(pager: *Self) Error!?*const Item {
            std.debug.assert(pager.style != .pages);
            pager.style = .items;
            while (true) {
                if (pager.page) |*page| {
                    const items = @field(page.value, items_field);
                    if (pager.index < items.len) {
                        defer pager.index += 1;
                        return &items[pager.index];
                    }
                }
                const next = try pager.fetch() orelse return null;
                if (pager.page) |*page| page.deinit();
                pager.page = next;
                pager.index = 0;
            }
        }

        fn fetch(pager: *Self) Error!?options_.Response(Page) {
            if (pager.finished) return null;
            var page = try pager.transport.call(Page, method, pager.request, pager.options);
            errdefer page.deinit();
            const gpa = pager.transport.gpa;
            // Some services declare their tokens as optional fields.
            const next: []const u8 = @as(?[]const u8, page.value.next_page_token) orelse "";
            const token: ?[]u8 = if (next.len > 0) try gpa.dupe(u8, next) else null;
            if (pager.token) |old| gpa.free(old);
            pager.token = token;
            pager.request.page_token = token orelse "";
            pager.finished = token == null;
            return page;
        }
    };
}
