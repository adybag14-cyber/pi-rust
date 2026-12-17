//! Bounded vendor-neutral replay through actual client encoders/decoders.
const std = @import("std");
const Case = @import("case.zig");
const Endpoint = @import("loopback.zig");
const Json = Case.Json;
const Output = @import("process.zig").Output;
const eql = std.testing.expectEqualStrings;
const expect = std.testing.expect;
const field = Case.field;
const at = Case.at;
const text = Case.text;
const num = Case.number;
const truth = Case.truth;
const not = Case.absent;
const done = "[DONE]";
const prompt = "{\"type\":\"prompt\",\"message\":\"hello\"}\n";

pub const cases = .{
    .{ "test_stream_chat_fragments_and_no_partial_execution", chat },
    .{ "test_pi_wire_deltas_preserve_authoritative_messages_and_legacy_updates", compactDeltas },
    .{ "test_stream_responses_uses_authoritative_completion_only", responseCompletion },
    .{ "test_stream_responses_boundaries_suffix_and_conflicting_completion_prevent_tool_effects", boundaries },
    .{ "test_anthropic_stream_reassembles_tool_arguments_and_usage", anthropic },
    .{ "test_google_stream_visible_text_and_opaque_signatures", google },
};

pub fn stream(ctx: *Case, frames: []const []const u8) !Endpoint.Reply {
    var bytes: std.ArrayList(u8) = .empty;
    for (frames) |value| {
        try bytes.appendSlice(ctx.a, "data: ");
        try bytes.appendSlice(ctx.a, value);
        try bytes.appendSlice(ctx.a, "\r\n\r\n");
    }
    return .{ .content_type = "text/event-stream", .body = bytes.items };
}

fn pi(ctx: *Case, provider: []const u8, endpoint: []const u8, flags: []const []const u8, input: []const u8, success: bool) !Output {
    const argv = try std.mem.concat(ctx.a, []const u8, &.{ &.{ "--provider", provider, "--base-url", endpoint, "--api-key", "dummy", "--stream" }, flags });
    return ctx.pi(argv, .{ .mock = false, .success = success, .input = input });
}

fn last(array: Json) !Json {
    if (array != .array or array.array.items.len == 0) return error.MissingLastRecord;
    return array.array.items[array.array.items.len - 1];
}

fn countUsage(ctx: *Case, path: []const u8, wanted: i64) !void {
    const rows = try ctx.jsonLines(try ctx.read(path));
    try expect(rows.len > 0);
    try expect(try num(try field(rows[rows.len - 1], "usage"), "totalTokens") == wanted);
}

fn chat(ctx: *Case) !void {
    const first =
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"c1","type":"function","function":{"name":"wr","arguments":"{\"path\":\"safe.txt\","}}]},"finish_reason":null}]}
    ;
    const end =
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"name":"ite","arguments":"\"content\":\"fixture\"}"}}]},"finish_reason":"tool_calls"}]}
    ;
    const length =
        \\{"choices":[{"index":0,"delta":{},"finish_reason":"length"}]}
    ;
    for ([_][]const []const u8{ &.{ first, end }, &.{ first, end, "{\"error\":{\"message\":\"not-public\"}}" }, &.{ first, length, done }, &.{ first, done } }) |invalid| {
        var fixture: Endpoint = undefined;
        const url = try fixture.create(ctx, &.{try stream(ctx, invalid)});
        defer fixture.destroy();
        const rejected = try pi(ctx, "openai", url, &.{ "--no-session", "-p", "hello" }, "", false);
        try expect(!(try ctx.exists("safe.txt")));
        try not(rejected.stdout, "not-public");
        try not(rejected.stderr, "not-public");
        try expect((try fixture.finish()).len == 1);
    }
    const do = "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"do\"},\"finish_reason\":null}]}";
    const ne = "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ne\"},\"finish_reason\":\"stop\"}]}";
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{ try stream(ctx, &.{ first, end, done }), try stream(ctx, &.{ do, ne, done }) });
    defer fixture.destroy();
    const result = try pi(ctx, "openai", url, &.{ "--mode", "rpc", "--no-session" }, prompt, true);
    try eql("fixture", try ctx.read("safe.txt"));
    const seen = try fixture.finish();
    try expect(seen.len == 2);
    try eql("c1", try text(try last(try field(seen[1].body, "messages")), "tool_call_id"));
    const events = try ctx.jsonLines(result.stdout);
    const updates = try ctx.pick(events, "type", "message_update");
    const tags = [_][]const u8{ "toolcall_start", "toolcall_end", "text_start", "text_delta", "text_delta", "text_end" };
    try expect(updates.len == tags.len);
    for (updates, tags) |row, tag| try eql(tag, try text(try field(row, "assistantMessageEvent"), "type"));
    const call_end = try field(updates[1], "assistantMessageEvent");
    const call = try field(call_end, "toolCall");
    try ctx.expectJson("{\"path\":\"safe.txt\",\"content\":\"fixture\"}", try field(call, "arguments"));
    try expect(Case.jsonEqual(call, try at(try field(try field(call_end, "partial"), "content"), 0)));
    try eql("do", try text(try field(updates[3], "assistantMessageEvent"), "delta"));
    try eql("ne", try text(try field(updates[4], "assistantMessageEvent"), "delta"));
    try expect((try ctx.pick(events, "type", "message_start")).len == 4);
    try expect((try ctx.pick(events, "type", "message_end")).len == 4);
    try expect(events.len > 0);
    try eql("agent_end", try text(events[events.len - 1], "type"));
    const answer = try last(try field(events[events.len - 1], "messages"));
    try eql("done", try text(try at(try field(answer, "content"), 0), "text"));
}

fn compactDeltas(ctx: *Case) !void {
    try ctx.write("fixture-delta-input.txt", "owned fixture text");
    const call =
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"fixture-call","type":"function","function":{"name":"read","arguments":"{\"path\":\"fixture-delta-input.txt\"}"}}]},"finish_reason":"tool_calls"}]}
    ;
    const first =
        \\{"choices":[{"index":0,"delta":{"content":"first "},"finish_reason":null}]}
    ;
    const last_text =
        \\{"choices":[{"index":0,"delta":{"content":"answer!"},"finish_reason":"stop"}]}
    ;
    const usage =
        \\{"choices":[],"usage":{"prompt_tokens":13,"completion_tokens":4,"total_tokens":17}}
    ;
    const rpc_args: []const []const u8 = &.{ "--mode", "rpc", "--tools", "read", "--no-session", "--tool-call-deltas" };
    var prior: Endpoint = undefined;
    const prior_url = try prior.create(ctx, &.{ try stream(ctx, &.{ call, done }), try stream(ctx, &.{ first, last_text, usage, done }) });
    defer prior.destroy();
    const legacy = try pi(ctx, "openai", prior_url, rpc_args, prompt, true);
    try expect((try prior.finish()).len == 2);

    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{ try stream(ctx, &.{ call, done }), try stream(ctx, &.{ first, last_text, usage, done }) });
    defer fixture.destroy();
    const compact_args = try std.mem.concat(ctx.a, []const u8, &.{ rpc_args, &.{"--pi-wire-deltas"} });
    const slim = try pi(ctx, "openai", url, compact_args, prompt, true);
    try expect((try fixture.finish()).len == 2);
    const original_events = try ctx.jsonLines(legacy.stdout);
    const events = try ctx.jsonLines(slim.stdout);
    const original = try ctx.pick(original_events, "type", "message_update");
    const updates = try ctx.pick(events, "type", "message_update");
    const kinds = [_][]const u8{ "toolcall_start", "toolcall_delta", "toolcall_end", "text_start", "text_delta", "text_delta", "text_end" };
    try expect(original.len == kinds.len and updates.len == kinds.len);
    for (original, updates, kinds) |legacy_row, row, kind| {
        const update = try field(row, "assistantMessageEvent");
        try eql(kind, try text(update, "type"));
        try expect(row.object.get("message") == null and update.object.get("partial") == null);
        try expect((try field(row, "usage")) == .object);
        try expect(legacy_row.object.get("message") != null);
        try expect((try field(legacy_row, "assistantMessageEvent")).object.get("partial") != null);
    }
    const start = try field(updates[0], "assistantMessageEvent");
    try eql("fixture-call", try text(start, "id"));
    try eql("read", try text(start, "toolName"));
    const delta = try field(updates[1], "assistantMessageEvent");
    try eql("{\"path\":\"fixture-delta-input.txt\"}", try text(delta, "delta"));
    const final_call = try field(try field(updates[2], "assistantMessageEvent"), "toolCall");
    try eql("fixture-call", try text(final_call, "id"));
    const text_end = try field(updates[6], "assistantMessageEvent");
    try eql("first answer!", try text(text_end, "content"));
    try eql("first ", try text(try field(updates[4], "assistantMessageEvent"), "delta"));
    try eql("answer!", try text(try field(updates[5], "assistantMessageEvent"), "delta"));
    const original_ends = try ctx.pick(original_events, "type", "message_end");
    const compact_ends = try ctx.pick(events, "type", "message_end");
    try expect(original_ends.len > 0 and original_ends.len == compact_ends.len);
    const left = try field(original_ends[original_ends.len - 1], "message");
    const right = try field(compact_ends[compact_ends.len - 1], "message");
    try expect(Case.jsonEqual(try field(left, "content"), try field(right, "content")));
    try expect(Case.jsonEqual(try field(left, "usage"), try field(right, "usage")));
    try expect(try num(try field(right, "usage"), "totalTokens") == 17);
    try expect(slim.stdout.len < legacy.stdout.len);
    try eql("owned fixture text", try ctx.read("fixture-delta-input.txt"));

    var json_fixture: Endpoint = undefined;
    const json_url = try json_fixture.create(ctx, &.{try stream(ctx, &.{ first, last_text, usage, done })});
    defer json_fixture.destroy();
    const output = try pi(ctx, "openai", json_url, &.{ "--mode", "json", "--event-format", "pi", "--pi-wire-deltas", "--no-tools", "--no-session", "synthetic prompt" }, "", true);
    try expect((try json_fixture.finish()).len == 1);
    const json_updates = try ctx.pick(try ctx.jsonLines(output.stdout), "type", "message_update");
    try expect(json_updates.len == 4);
    for (json_updates) |row| {
        try expect(row.object.get("message") == null);
        try expect((try field(row, "assistantMessageEvent")).object.get("partial") == null);
    }

    try ctx.answers(&.{"unused answer"});
    const unsupported = try ctx.pi(&.{ "--pi-wire-deltas", "--mode", "rpc", "--no-session" }, .{ .success = false });
    try Case.contains(unsupported.stderr, "ExpectedPiStream");
    try eql("", unsupported.stdout);
}

fn responseCompletion(ctx: *Case) !void {
    const before = "{\"type\":\"response.created\"}";
    const call = "{\"type\":\"function_call\",\"call_id\":\"id1\",\"name\":\"read\",\"status\":\"completed\",\"arguments\":\"{\\\"path\\\":\\\"input.txt\\\"}\"}";
    const reply = "{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"olé!\"}]}";
    const ended = "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":11,\"output_tokens\":3},\"output\":[";
    const a = "{\"type\":\"response.output_text.delta\",\"delta\":\"olé\"}";
    const b = "{\"type\":\"response.output_text.delta\",\"delta\":\"!\"}";
    try ctx.write("input.txt", "fixture");
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{ try stream(ctx, &.{ before, ended ++ call ++ "]} }" }), try stream(ctx, &.{ a, b, ended ++ reply ++ "]} }" }) });
    defer fixture.destroy();
    const p = try pi(ctx, "openai", url, &.{ "--api", "openai-responses", "--mode", "json", "--session", "answer.jsonl", "hey" }, "", true);
    const seen = try fixture.finish();
    try expect(seen.len == 2);
    try expect(try truth(seen[0].body, "stream"));
    try expect(!try truth(seen[0].body, "store"));
    try eql("fixture", try text(try last(try field(seen[1].body, "input")), "output"));
    const deltas = try ctx.pick(try ctx.jsonLines(p.stdout), "type", "text_delta");
    try expect(deltas.len == 2);
    try eql("olé", try text(deltas[0], "text"));
    try eql("!", try text(deltas[1], "text"));
    try countUsage(ctx, "answer.jsonl", 14);
}

fn boundaries(ctx: *Case) !void {
    const fragment = "{\"type\":\"response.output_text.delta\",\"output_index\":0,\"content_index\":";
    const parts = "\"content\":[{\"type\":\"output_text\",\"text\":\"first\"},{\"type\":\"output_text\",\"text\":\"second!\"}]";
    const item = "{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\"," ++ parts ++ "}";
    const unfinished = "{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"incomplete\"," ++ parts ++ "}";
    const not_allowed =
        \\{"type":"function_call","call_id":"test","name":"write","arguments":"{\"path\":\"not-authorized\",\"content\":\"no\"}"}
    ;
    const done_response = "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[";
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{
        try stream(ctx, &.{ fragment ++ "0,\"delta\":\"first\"}", fragment ++ "1,\"delta\":\"se\"}", fragment ++ "1,\"delta\":\"cond\"}", done_response ++ item ++ "]} }" }),
        try stream(ctx, &.{ fragment ++ "0,\"delta\":\"conflicting\"}", done_response ++ item ++ "," ++ not_allowed ++ "]} }" }),
        try stream(ctx, &.{ fragment ++ "1,\"delta\":\"bad\"}", fragment ++ "0,\"delta\":\"order\"}", done_response ++ item ++ "," ++ not_allowed ++ "]} }" }),
        try stream(ctx, &.{done_response ++ unfinished ++ "," ++ not_allowed ++ "]} }"}),
    });
    defer fixture.destroy();
    const args = &.{ "--api", "openai-responses", "--mode", "json", "--tools", "write", "--no-session", "hi" };
    const success = try pi(ctx, "openai", url, args, "", true);
    const rows = try ctx.jsonLines(success.stdout);
    const deltas = try ctx.pick(rows, "type", "text_delta");
    var joined: std.ArrayList(u8) = .empty;
    for (deltas) |row| try joined.appendSlice(ctx.a, try text(row, "text"));
    try eql("first\nsecond!", joined.items);
    const answers = try ctx.pick(rows, "type", "assistant");
    try expect(answers.len == 1);
    try eql(joined.items, try text(answers[0], "text"));
    for (0..3) |_| {
        const failure = try pi(ctx, "openai", url, args, "", false);
        try not(failure.stdout, "\"type\":\"tool_call\"");
        try expect(!(try ctx.exists("not-authorized")));
    }
    try expect((try fixture.finish()).len == 4);
}

fn anthropic(ctx: *Case) !void {
    const begin = "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":17,\"output_tokens\":1}}}";
    const stop = "{\"type\":\"content_block_stop\",\"index\":0}";
    const end = "{\"type\":\"message_stop\"}";
    const block = "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":";
    const frag = "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":";
    const finished = "{\"type\":\"message_delta\",\"usage\":{\"output_tokens\":4},\"delta\":{\"stop_reason\":";
    const first = try stream(ctx, &.{
        begin,
        block ++ "{\"type\":\"tool_use\",\"id\":\"x\",\"name\":\"read\",\"input\":{}}}",
        frag ++ "{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"in\"}}",
        frag ++ "{\"type\":\"input_json_delta\",\"partial_json\":\"put.txt\\\"}\"}}",
        stop,
        finished ++ "\"tool_use\"}}",
        end,
    });
    const last_reply = try stream(ctx, &.{
        begin,                                                 block ++ "{\"type\":\"text\",\"text\":\"\"}}", "{\"type\":\"ping\"}",
        frag ++ "{\"type\":\"text_delta\",\"text\":\"fin\"}}", stop,                                          finished ++ "\"end_turn\"}}",
        end,
    });
    try ctx.write("input.txt", "data");
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{ first, last_reply });
    defer fixture.destroy();
    const response = try pi(ctx, "anthropic", url, &.{ "--session", "anthropic.jsonl", "-p", "hello" }, "", true);
    try eql("fin", std.mem.trim(u8, response.stdout, " \t\r\n"));
    const seen = try fixture.finish();
    try expect(seen.len == 2);
    try expect(try truth(seen[0].body, "stream"));
    try eql("x", try text(try at(try field(try last(try field(seen[1].body, "messages")), "content"), 0), "tool_use_id"));
    try countUsage(ctx, "anthropic.jsonl", 21);
}

fn google(ctx: *Case) !void {
    const lead = "{\"candidates\":[{\"content\":{\"parts\":[";
    const first = lead ++ "{\"functionCall\":{\"name\":\"read\",\"args\":{\"path\":\"answers.json\"}},\"thoughtSignature\":\"opaque-fixture\"}]},\"finishReason\":\"STOP\"}]}";
    const opaque_reply = lead ++ "{\"thought\":true,\"text\":\"not-for-display\"}]}}]}";
    const go = lead ++ "{\"text\":\"go\"}]}}]}";
    const od = lead ++ "{\"text\":\"od\"}]},\"finishReason\":\"STOP\"}]}";
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{ try stream(ctx, &.{first}), try stream(ctx, &.{ opaque_reply, go, od }) });
    defer fixture.destroy();
    const reply = try pi(ctx, "google", url, &.{ "--model", "gemini-3-fixture", "--session", "google.jsonl", "-p", "hello" }, "", true);
    try eql("good", std.mem.trim(u8, reply.stdout, " \t\r\n"));
    const seen = try fixture.finish();
    try expect(seen.len == 2);
    try eql("/models/gemini-3-fixture:streamGenerateContent?alt=sse", seen[0].target);
    try Case.contains(seen[1].bytes, "opaque-fixture");
    const saved = try ctx.read("google.jsonl");
    try not(saved, "not-for-display");
    try not(saved, "opaque-fixture");
}
