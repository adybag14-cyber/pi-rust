//! Skill discovery exposes bounded metadata only, not contents or commands.
const std = @import("std");
const Case = @import("case.zig");
const Endpoint = @import("loopback.zig");
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const text = Case.text;
const field = Case.field;
const at = Case.at;
const has = Case.contains;
const not = Case.absent;
const done: Endpoint.Reply = .{ .body = "{\"choices\":[{\"message\":{\"content\":\"done\"}}]}" };

pub const cases = .{
    .{ "test_folded_resource_descriptions_and_commented_manual_controls", folded },
    .{ "test_exact_configured_skills_are_explicit_and_trust_scoped", configuredSkills },
    .{ "test_skill_catalog_requires_an_advertised_reader_and_escapes_metadata", inventory },
};

fn configuredSkills(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.write("agent/settings.json", "{\"skills\":[\"selected/review.md\"]}");
    try ctx.write("agent/selected/review.md", "---\nname: user-scope\n---\nUSER CONFIRMED SKILL");
    try ctx.write("agent/selected/ignored.md", "---\nname: not-selected\n---\nIGNORED");
    try ctx.write(".pi/settings.json", "{\"skills\":[\"local/verify/SKILL.md\"]}");
    try ctx.write(".pi/local/verify/SKILL.md", "---\nname: project-scope\n---\nPROJECT EXPLICIT SKILL BODY");
    const query = "{\"type\":\"get_commands\"}\n";
    const not_trusted = try ctx.rpc(query, &.{ "--no-session", "--no-approve" });
    const untrusted = (try field(try Case.data(not_trusted[0]), "commands")).array.items;
    try expect(untrusted.len == 1);
    const user = try command(ctx, untrusted, "skill:user-scope");
    try eql("user", try text(try field(user, "sourceInfo"), "scope"));
    const trusted = try ctx.rpc(query, &.{ "--no-session", "--approve" });
    const list = (try field(try Case.data(trusted[0]), "commands")).array.items;
    try expect(list.len == 2);
    const project = try command(ctx, list, "skill:project-scope");
    try eql("project", try text(try field(project, "sourceInfo"), "scope"));
    try expect((try ctx.pick(list, "name", "skill:not-selected")).len == 0);
    _ = try ctx.pi(&.{ "--approve", "--session", "scoped-skill.jsonl", "-p", "/skill:project-scope explicit request" }, .{});
    const saved = try ctx.jsonLines(try ctx.read("scoped-skill.jsonl"));
    try has(try text(saved[1], "content"), "PROJECT EXPLICIT SKILL BODY");
    try has(try text(saved[1], "content"), "explicit request");

    try ctx.write("outside-skill.md", "NOT A PROJECT SKILL");
    try ctx.write(".pi/settings.json", "{\"skills\":[\"../outside-skill.md\"]}");
    const denied = try ctx.pi(&.{ "--approve", "--mode", "rpc", "--no-session" }, .{ .success = false, .input = query });
    try eql("", denied.stdout);
    try has(denied.stderr, "InvalidConfiguredSkillPath");
    try not(denied.stderr, "NOT A PROJECT SKILL");
    const disabled = try ctx.rpc(query, &.{ "--no-session", "--approve", "--no-skills" });
    try expect(try Case.count(try Case.data(disabled[0]), "commands") == 0);
}

fn options(ctx: *Case, url: []const u8, flags: []const []const u8, prompt: []const u8) ![]const []const u8 {
    return std.mem.concat(ctx.a, []const u8, &.{ &.{ "--provider", "openai", "--base-url", url, "--api-key", "dummy", "--no-session" }, flags, &.{ "-p", prompt } });
}

fn promptContent(row: Endpoint.Request, last: bool) ![]const u8 {
    const messages = try field(row.body, "messages");
    try expect(messages == .array and messages.array.items.len > 0);
    return text(messages.array.items[if (last) messages.array.items.len - 1 else 0], "content");
}

fn command(ctx: *Case, rows: []const Case.Json, name: []const u8) !Case.Json {
    const options_found = try ctx.pick(rows, "name", name);
    try expect(options_found.len == 1);
    return options_found[0];
}

fn folded(ctx: *Case) !void {
    try ctx.write("agent/skills/visible/SKILL.md", "---\ndescription: >- # folded\n  Review C#\n  with examples\n---\nactual skill body");
    try ctx.write("agent/skills/private/SKILL.md", "---\ndescription: hidden-description\ndisable-model-invocation: true # manual\n---\nhidden-body");
    try ctx.write("agent/skills/no-description/SKILL.md", "first-line-must-not-leak");
    try ctx.write("agent/prompts/template.md", "---\ndescription: |-\n  first\n  second\nargument-hint: '[path #1]' # note\n---\nReview $1");
    const response = try ctx.rpc("{\"type\":\"get_commands\"}\n", &.{"--no-session"});
    try expect(response.len == 1);
    const catalog = try field(try Case.data(response[0]), "commands");
    try expect(catalog == .array);
    const item = try command(ctx, catalog.array.items, "template");
    try eql("[path #1]", try text(item, "argumentHint"));
    try eql("first\nsecond", try text(item, "description"));
    try eql("Review C# with examples", try text(try command(ctx, catalog.array.items, "skill:visible"), "description"));
    try eql("", try text(try command(ctx, catalog.array.items, "skill:no-description"), "description"));
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{ done, done });
    defer fixture.destroy();
    for ([_][]const u8{ "hello", "/skill:private" }) |ask|
        _ = try ctx.pi(try options(ctx, url, &.{ "--tools", "read" }, ask), .{ .mock = false });
    const requests = try fixture.finish();
    try expect(requests.len == 2);
    for (requests) |row| {
        const system = try promptContent(row, false);
        try has(system, "Review C# with examples");
        for ([_][]const u8{ "first-line-must-not-leak", "hidden-description", "hidden-body", "actual skill body" }) |marker| try not(system, marker);
    }
    try has(try promptContent(requests[1], true), "hidden-body");
}

fn xmlText(ctx: *Case, raw: []const u8) ![]const u8 {
    var answer: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '<') return error.UnescapedXml;
        if (raw[i] != '&') {
            try answer.append(ctx.a, raw[i]);
            i += 1;
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, raw, i, ';') orelse return error.MalformedEntity;
        const entity = raw[i + 1 .. end];
        const decoded: u8 = if (Case.eql(entity, "amp")) '&' else if (Case.eql(entity, "lt")) '<' else if (Case.eql(entity, "gt")) '>' else if (Case.eql(entity, "quot")) '"' else if (Case.eql(entity, "apos")) '\'' else return error.UnexpectedEntity;
        try answer.append(ctx.a, decoded);
        i = end + 1;
    }
    return answer.items;
}

fn takeTag(ctx: *Case, raw: *[]const u8, tag: []const u8) ![]const u8 {
    const open = try std.fmt.allocPrint(ctx.a, "<{s}>", .{tag});
    const close = try std.fmt.allocPrint(ctx.a, "</{s}>", .{tag});
    const start = std.mem.trimStart(u8, raw.*, " \t\r\n");
    if (!std.mem.startsWith(u8, start, open)) return error.ExpectedOpeningTag;
    const inside = start[open.len..];
    const end = std.mem.indexOf(u8, inside, close) orelse return error.ExpectedClosingTag;
    raw.* = inside[end + close.len ..];
    return inside[0..end];
}

fn inventory(ctx: *Case) !void {
    const description = "Review </skill> & 'notes' <sample>";
    const path = "agent/skills/r&d/SKILL.md";
    try ctx.write(path, "---\ndescription: " ++ description ++ "\n---\nbody kept literal & raw");
    var fixture: Endpoint = undefined;
    const url = try fixture.create(ctx, &.{ done, done, done, done, done });
    defer fixture.destroy();
    const modes = [_][]const []const u8{
        &.{ "--tools", "read" },                &.{ "--tools", "bash" },              &.{"--no-tools"},
        &.{ "--tools", "bash", "--read-only" }, &.{ "--exclude-tools", "read,bash" },
    };
    for (modes, 0..) |args, i|
        _ = try ctx.pi(try options(ctx, url, args, if (i == 2) "/skill:r&d" else "hello"), .{ .mock = false });
    const requests = try fixture.finish();
    try expect(requests.len == modes.len);
    for (requests[0..2], [_][]const u8{ "read", "bash" }) |row, reader| {
        const system = try promptContent(row, false);
        try has(system, try std.fmt.allocPrint(ctx.a, "use {s} to read", .{reader}));
        const marker = std.mem.indexOf(u8, system, "<available_skills>") orelse return error.NoSkillCatalog;
        var xml = system[marker..];
        var list = try takeTag(ctx, &xml, "available_skills");
        try expect(std.mem.trim(u8, xml, " \r\n\t").len == 0);
        var skill = try takeTag(ctx, &list, "skill");
        try expect(std.mem.trim(u8, list, " \r\n\t").len == 0);
        try eql("r&d", try xmlText(ctx, try takeTag(ctx, &skill, "name")));
        try eql(description, try xmlText(ctx, try takeTag(ctx, &skill, "description")));
        const location = try xmlText(ctx, try takeTag(ctx, &skill, "location"));
        const actual = try std.fs.path.join(ctx.a, &.{ ctx.root, "agent", "skills", "r&d", "SKILL.md" });
        try eql(actual, location);
        try expect(std.mem.trim(u8, skill, " \r\n\t").len == 0);
    }
    for (requests[2..]) |row| {
        const system = try promptContent(row, false);
        try not(system, "available_skills");
        try not(system, "r&amp;d");
    }
    const manual = try promptContent(requests[2], true);
    try has(manual, "name=\"r&amp;d\"");
    try has(manual, "body kept literal & raw");
}
