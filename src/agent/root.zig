//! Agent package: loop, tools, session, compaction.
const std = @import("std");

pub const transcript = @import("transcript.zig");
pub const discovery = @import("discovery.zig");
pub const inbox = @import("inbox.zig");
pub const tool_path = @import("tool_path.zig");
pub const tools = @import("tools.zig");
pub const loop = @import("loop.zig");
pub const session = @import("session.zig");
pub const budget = @import("budget.zig");
pub const compaction = @import("compaction.zig");

pub const MutationQueue = @import("mutations.zig").Queue;
pub const ToolResult = tools.ToolResult;
pub const ToolContext = tools.ToolContext;
pub const ToolFilter = tools.ToolFilter;
pub const execute = tools.execute;
pub const toolSchemasJson = tools.toolSchemasJson;

pub const AgentConfig = loop.AgentConfig;
pub const RunResult = loop.RunResult;
pub const AgentEvent = loop.AgentEvent;
pub const EventKind = loop.EventKind;
pub const run = loop.run;
pub const runStored = loop.runStored;
pub const default_system_prompt = loop.default_system_prompt;

pub const Session = session.Session;
pub const SessionEntry = session.SessionEntry;

test {
    _ = @import("normalization.zig");
    _ = @import("summary_model.zig");
    _ = @import("summary_decode.zig");
    _ = @import("summary_receipt.zig");
    _ = @import("summary_attempt_factory.zig");
    _ = @import("summary_dedicated.zig");
    _ = @import("../coding_agent/summary_binding.zig");
    _ = @import("../coding_agent/summary_confirmation.zig");
    std.testing.refAllDecls(@This());
}
