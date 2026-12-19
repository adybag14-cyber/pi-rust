//! Coding agent package: CLI args, context, skills, modes, packages.
const std = @import("std");

pub const mcp = @import("mcp.zig");
pub const args = @import("args.zig");
pub const auth_check = @import("auth_check.zig");
pub const context = @import("context.zig");
pub const followup_drafts = @import("followup_drafts.zig");
pub const local_attachment = @import("local_attachment.zig");
pub const skills = @import("skills.zig");
pub const resources = @import("resources.zig");
pub const prompts = @import("prompts.zig");
pub const models = @import("models.zig");
pub const model_listing = @import("model_listing.zig");
pub const model_reference = @import("model_reference.zig");
pub const settings = @import("settings.zig");
pub const pickers = @import("pickers.zig");
pub const slash = @import("slash.zig");
pub const live_state = @import("live_state.zig");
pub const rpc = @import("rpc.zig");
pub const modes = @import("modes.zig");
pub const pi_archive = @import("pi_archive.zig");
pub const export_html = @import("export_html.zig");
pub const packages = @import("packages.zig");
pub const system_prompt = @import("system_prompt.zig");

test {
    std.testing.refAllDecls(@This());
}

test {
    _ = @import("model_aliases.zig");
}
