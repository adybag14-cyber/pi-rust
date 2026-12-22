//! AI package: multi-provider model clients.
const std = @import("std");

pub const pricing = @import("pricing.zig");
pub const images = @import("images.zig");
pub const sse = @import("sse.zig");
pub const transport = @import("transport.zig");
pub const replay = @import("replay.zig");
pub const wire = @import("wire.zig");
pub const providers = @import("providers.zig");
pub const ant_ling = @import("ant_ling.zig");
pub const responses = @import("responses.zig");
const openai_impl = @import("openai.zig");
pub const openai = struct {
    pub const OpenAIClient = openai_impl.OpenAIClient;
    pub const parseOpenAIResponse = openai_impl.parseOpenAIResponse;
    pub const buildRequestBody = openai_impl.buildRequestBody;
};
pub const anthropic = @import("anthropic.zig");
pub const google = @import("google.zig");
pub const mock = @import("mock.zig");

pub const Provider = providers.Provider;
pub const resolveApiKey = providers.resolveApiKey;
pub const resolveProvider = providers.resolveProvider;

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    /// JSON object string for tool arguments.
    arguments: []const u8,

    pub fn init(gpa: std.mem.Allocator, id: []const u8, name: []const u8, arguments: []const u8) !ToolCall {
        const id_copy = try gpa.dupe(u8, id);
        errdefer gpa.free(id_copy);
        const name_copy = try gpa.dupe(u8, name);
        errdefer gpa.free(name_copy);
        return .{ .id = id_copy, .name = name_copy, .arguments = try gpa.dupe(u8, arguments) };
    }

    pub fn deinit(self: *ToolCall, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.name);
        gpa.free(self.arguments);
        self.* = undefined;
    }
};

pub const Usage = @import("usage.zig").Usage;

pub const ModelResponse = struct {
    usage: ?Usage = null,
    image_output_split: ?pricing.ImageOutputSplit = null,
    continuation: ?[]const u8 = null,
    content: []const u8,
    tool_calls: []ToolCall,

    pub fn deinit(self: *ModelResponse, gpa: std.mem.Allocator) void {
        if (self.continuation) |v| gpa.free(v);
        gpa.free(self.content);
        for (self.tool_calls) |*tc| tc.deinit(gpa);
        gpa.free(self.tool_calls);
        self.* = undefined;
    }
};

pub const ChatMessage = struct {
    images: []const images.Image = &.{},
    role: []const u8,
    content: []const u8,
    tool_call_id: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,
    continuation: ?[]const u8 = null,
    is_error: bool = false,
    tool_calls_json: ?[]const u8 = null,
};

pub const ModelClient = struct {
    ptr: *anyopaque,
    streamFn: ?*const fn (ptr: *anyopaque, gpa: std.mem.Allocator, messages: []const ChatMessage, tools_json: []const u8, sink: sse.Sink) anyerror!ModelResponse = null,
    completeFn: *const fn (ptr: *anyopaque, gpa: std.mem.Allocator, messages: []const ChatMessage, tools_json: []const u8) anyerror!ModelResponse,

    pub fn stream(self: ModelClient, gpa: std.mem.Allocator, messages: []const ChatMessage, tools_json: []const u8, sink: sse.Sink) !ModelResponse {
        if (self.streamFn) |f| return f(self.ptr, gpa, messages, tools_json, sink);
        var result = try self.complete(gpa, messages, tools_json);
        errdefer result.deinit(gpa);
        try sink.emit(result.content);
        return result;
    }
    pub fn complete(self: ModelClient, gpa: std.mem.Allocator, messages: []const ChatMessage, tools_json: []const u8) !ModelResponse {
        return self.completeFn(self.ptr, gpa, messages, tools_json);
    }
};

test {
    _ = @import("websocket_frame.zig");
    _ = @import("websocket_text.zig");
    std.testing.refAllDecls(@This());
}
