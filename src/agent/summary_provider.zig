const std = @import("std");

pub const Purpose = enum { compaction, branch };
pub const Row = struct { role: []const u8, text: []const u8 };
pub const Request = struct {
    purpose: Purpose,
    rows: []const Row,
    custom_instructions: []const u8,
};
pub const max_rows = 4096;
pub const max_input_bytes = 512 * 1024;
pub const max_output_bytes = 64 * 1024;
pub const max_instructions_bytes = 1024;

/// A synchronously borrowed, explicitly injected summarizer, not a model
/// client or a grant to send context. The host owns cancellation and callback
/// lifetime. The callback must not retain inputs or reenter the session.
pub const Provider = struct {
    context: ?*anyopaque = null,
    summarize: *const fn (?*anyopaque, Request, []u8) anyerror!usize,
    cancelled: ?*const fn (?*anyopaque) bool = null,

    pub fn checkCancelled(self: Provider) !void {
        if (self.cancelled) |check| if (check(self.context)) return error.Aborted;
    }

    pub fn generate(self: Provider, request: Request, output: []u8) ![]const u8 {
        if (request.rows.len == 0 or request.rows.len > max_rows or request.custom_instructions.len > max_instructions_bytes or
            output.len == 0 or output.len > max_output_bytes) return error.SummaryLimit;
        var left: usize = max_input_bytes;
        try charge(&left, request.custom_instructions);
        for (request.rows) |row| {
            if (row.role.len == 0) return error.InvalidSummaryInput;
            try charge(&left, row.role);
            try charge(&left, row.text);
        }
        try self.checkCancelled();
        // Initialize the bounded output before admitting untrusted length.
        @memset(output, 0);
        const n = self.summarize(self.context, request, output) catch |err| {
            try self.checkCancelled();
            return err;
        };
        try self.checkCancelled();
        if (n == 0 or n > output.len) return error.InvalidGeneratedSummary;
        const text = output[0..n];
        if (!validText(text) or @import("command_space.zig").trim(text).len == 0) return error.InvalidGeneratedSummary;
        return text;
    }
};

fn validText(text: []const u8) bool {
    return std.mem.indexOfScalar(u8, text, 0) == null and std.unicode.utf8ValidateSlice(text);
}

fn charge(left: *usize, text: []const u8) !void {
    if (text.len > left.*) return error.SummaryLimit;
    if (!validText(text)) return error.InvalidSummaryInput;
    left.* -= text.len;
}
