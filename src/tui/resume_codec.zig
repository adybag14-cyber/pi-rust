//! Memory-only OSC 7577 hint encoding for a narrow local Pi session.
//! There is no environment lookup, terminal write, command execution,
//! terminal trust decision, externally supplied argument list, or path.
const std = @import("std");
const Io = std.Io;
const b64 = std.base64.standard.Encoder;

const prefix = "\x1b]7577;";
const terminator = "\x1b\\";
const id_limit = 64;

pub const Record = union(enum) {
    clear,
    local_session: []const u8,
};

pub const Frame = struct {
    storage: [640]u8 = @splat(0),
    length: usize = 0,

    pub fn packet(self: *const Frame) []const u8 {
        return self.storage[0..self.length];
    }
};

fn safeName(bytes: []const u8) bool {
    for (bytes) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    }
    return true;
}

/// The provided token is used only for the published OSC 7577 authenticator.
/// The caller must establish real terminal ownership and may choose not to
/// send this hint. No raw token, CWD, command text or secret flag is encoded.
pub fn encodeHint(pid: u32, seconds: u64, token: []const u8, record: Record) !Frame {
    if (pid == 0 or seconds == 0) return error.InvalidResumeOwner;
    if (token.len < 22 or token.len > 64 or !safeName(token)) return error.InvalidResumeToken;
    var frame: Frame = .{};
    var sink: Io.Writer = .fixed(&frame.storage);
    try sink.writeAll(prefix);
    try sink.print("pid={d}:time={d}", .{ pid, seconds });
    switch (record) {
        .clear => try sink.writeAll(":clear=1"),
        .local_session => |id| {
            if (id.len == 0 or id.len > id_limit or !std.ascii.isAlphanumeric(id[0]) or !safeName(id))
                return error.InvalidResumeSession;
            const argv = [_][]const u8{
                "pi",                 "--session",   id,                      "--no-tools",  "--no-extensions",
                "--no-context-files", "--no-skills", "--no-prompt-templates", "--no-themes",
            };
            try sink.writeAll(":argv=");
            for (argv, 0..) |arg, i| {
                if (i != 0) try sink.writeByte(',');
                var scratch: [b64.calcSize(id_limit)]u8 = undefined;
                try sink.writeAll(b64.encode(scratch[0..b64.calcSize(arg.len)], arg));
            }
        },
    }

    var authenticator = std.crypto.hash.sha2.Sha256.init(.{});
    defer std.crypto.secureZero(u8, std.mem.asBytes(&authenticator));
    authenticator.update(sink.buffered()[prefix.len..]);
    authenticator.update(":");
    authenticator.update(token);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    authenticator.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    try sink.writeAll(":mac=");
    try sink.writeAll(&hex);
    try sink.writeAll(terminator);
    frame.length = sink.buffered().len;
    return frame;
}

test "terminal resume clear matches the published fake-token protocol vector" {
    const t = std.testing;
    const frame = try encodeHint(74877, 1795543200, "dummy-token-replace-me", .clear);
    try t.expectEqualStrings(
        "\x1b]7577;pid=74877:time=1795543200:clear=1:mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93\x1b\\",
        frame.packet(),
    );
}

test "terminal resume only represents the fixed restricted argv and no raw token or path" {
    const t = std.testing;
    const token = "dummy-token-replace-me";
    const frame = try encodeHint(51, 33, token, .{ .local_session = "abc-123" });
    const packet_bytes = frame.packet();
    try t.expect(std.mem.indexOf(u8, packet_bytes, token) == null);
    try t.expect(std.mem.indexOf(u8, packet_bytes, ":cwd=") == null);
    try t.expect(std.mem.indexOf(u8, packet_bytes, "abc-123") == null);
    const argv_at = std.mem.indexOf(u8, packet_bytes, ":argv=").? + ":argv=".len;
    const mac_at = std.mem.indexOfPos(u8, packet_bytes, argv_at, ":mac=").?;
    var items = std.mem.splitScalar(u8, packet_bytes[argv_at..mac_at], ',');
    const decoder = std.base64.standard.Decoder;
    for ([_][]const u8{
        "pi",                 "--session",   "abc-123",               "--no-tools",  "--no-extensions",
        "--no-context-files", "--no-skills", "--no-prompt-templates", "--no-themes",
    }) |expected| {
        const item = items.next() orelse return error.InvalidResumeFixture;
        var value: [id_limit]u8 = undefined;
        const length = try decoder.calcSizeForSlice(item);
        try decoder.decode(value[0..length], item);
        try t.expectEqualStrings(expected, value[0..length]);
    }
    try t.expect(items.next() == null);
}

test "terminal resume refuses absent tokens invalid ownership and flag or path forms" {
    const t = std.testing;
    const token = "dummy-token-replace-me";
    try t.expectError(error.InvalidResumeOwner, encodeHint(0, 1, token, .clear));
    try t.expectError(error.InvalidResumeOwner, encodeHint(1, 0, token, .clear));
    try t.expectError(error.InvalidResumeToken, encodeHint(1, 1, "short", .clear));
    try t.expectError(error.InvalidResumeToken, encodeHint(1, 1, "dummy-token:replace-me", .clear));
    for ([_][]const u8{ "", "--provider", "a/b", "a.b", "a\x1b", "x" ** (id_limit + 1) }) |id| {
        try t.expectError(error.InvalidResumeSession, encodeHint(1, 1, token, .{ .local_session = id }));
    }
}
