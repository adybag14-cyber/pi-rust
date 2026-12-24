//! TUI package: ANSI colors and simple render helpers.
const std = @import("std");

pub const keys = @import("keys.zig");
pub const picker = @import("picker.zig");
pub const model_search = @import("model_search.zig");
pub const editor = @import("editor.zig");
pub const input = @import("input.zig");
pub const theme = @import("theme.zig");
pub const colors = @import("colors.zig");
pub const ansi = @import("ansi.zig");
pub const markdown = @import("markdown.zig");
pub const render = @import("render.zig");
pub const capabilities = @import("capabilities.zig");
pub const resume_codec = @import("resume_codec.zig");
pub const clipboard = @import("clipboard.zig");
pub const draft_exchange = @import("draft_exchange.zig");

test {
    _ = @import("terminal.zig");
    std.testing.refAllDecls(@This());
}
