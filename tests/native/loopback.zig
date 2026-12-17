//! Explicit, ephemeral IPv4 loopback provider for offline CLI tests. Never
//! calls a real provider and never inherits user credentials or endpoint URLs.
const std = @import("std");
const Case = @import("case.zig");
const proc = @import("process.zig");
const Io = std.Io;
const net = Io.net;
const Endpoint = @This();

const max_body = 1024 * 1024;
const max_requests = 64;
const barrier = "/__native_fixture_finished";
const stop = "GET " ++ barrier ++ " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
const default = Reply{ .status = 500, .body = "{}" };

pub const Gate = struct {
    released: std.atomic.Value(bool) = .init(false),
    expired: std.atomic.Value(bool) = .init(false),
    pub fn release(g: *Gate) void {
        g.released.store(true, .release);
    }
};

pub const Mutation = struct { file: []const u8, data: []const u8 };

pub const Reply = struct {
    replace_fixture: ?Mutation = null,
    capture_fixture: ?[]const u8 = null,
    status: u16 = 200,
    content_type: []const u8 = "application/json",
    body: []const u8,
    extra_headers: []const u8 = "",
    silent_until_gate: bool = false,
    wait_gate: ?*Gate = null,
    after_gate: []const u8 = "",
    extra_length: usize = 0, // mismatch intentionally exercises incomplete response
    gate_ms: i64 = 5000,
    paced_parts: []const []const u8 = &.{},
    pace_ms: i64 = 0,
};

pub const Header = struct { name: []const u8, value: []const u8 };
pub const Request = struct {
    target: []const u8,
    headers: []const Header,
    body: Case.Json,
    bytes: []const u8,
    snapshot: ?[]const u8 = null,

    pub fn header(row: Request, name: []const u8) ?[]const u8 {
        for (row.headers) |item| if (std.ascii.eqlIgnoreCase(item.name, name)) return item.value;
        return null;
    }
};

ctx: *Case,
server: net.Server,
records: std.ArrayList(Request) = .empty,
memory: std.heap.ArenaAllocator,
replies: []const Reply,
future: ?Io.Future(anyerror!void) = null,

pub fn create(self: *Endpoint, ctx: *Case, replies: []const Reply) ![]const u8 {
    const address = try net.IpAddress.parse("127.0.0.1", 0);
    self.* = .{
        .ctx = ctx,
        .server = try address.listen(ctx.io, .{ .reuse_address = false }),
        .memory = std.heap.ArenaAllocator.init(std.heap.page_allocator),
        .replies = replies,
    };
    errdefer self.destroy();
    const port = self.server.socket.address.getPort();
    if (port == 0) return error.FixtureNeedsAssignedPort;
    const addr = try std.fmt.allocPrint(ctx.a, "http://127.0.0.1:{d}/", .{port});
    self.future = try ctx.io.concurrent(Endpoint.serve, .{self});
    return addr;
}

pub fn destroy(self: *Endpoint) void {
    for (self.replies) |reply| if (reply.wait_gate) |gate| gate.release();
    if (self.future) |*future| {
        _ = future.cancel(self.ctx.io) catch {};
        self.future = null;
    }
    self.server.deinit(self.ctx.io);
    self.memory.deinit();
}

pub fn finish(self: *Endpoint) ![]const Request {
    const future = if (self.future) |*running| running else return error.FixtureAlreadyFinished;
    // The shutdown sentinel is handled in the same accept loop after any
    // accepted client requests. Await before inspecting the capture.
    var gate_buffer: [2]union(enum) { signal: anyerror!void, deadline: Io.Cancelable!void } = undefined;
    var select = Io.Select(@TypeOf(gate_buffer[0])).init(self.ctx.io, &gate_buffer);
    defer select.cancelDiscard();
    try select.concurrent(.signal, sendSentinel, .{ self.ctx.io, self.server.socket.address });
    try select.concurrent(.deadline, sleepTwoSeconds, .{self.ctx.io});
    switch (try select.await()) {
        .signal => |sent| try sent,
        .deadline => |elapsed| {
            try elapsed;
            return error.FixtureStopTimeout;
        },
    }
    const served = future.await(self.ctx.io);
    self.future = null;
    try served;
    return self.records.items;
}

fn sleepTwoSeconds(io: Io) Io.Cancelable!void {
    return Io.sleep(io, .fromSeconds(2), .awake);
}

fn sendSentinel(io: Io, address: net.IpAddress) anyerror!void {
    const stream = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer stream.close(io);
    var out_buf: [512]u8 = undefined;
    var out = stream.writer(io, &out_buf);
    try out.interface.writeAll(stop);
    try out.interface.flush();
    var in_buf: [512]u8 = undefined;
    var in = stream.reader(io, &in_buf);
    const ok = try in.interface.takeDelimiterInclusive('\n');
    if (!std.mem.startsWith(u8, ok, "HTTP/1.1 204 ")) return error.StopNotAcknowledged;
}

fn serve(self: *Endpoint) anyerror!void {
    while (true) {
        const stream = try self.server.accept(self.ctx.io);
        defer stream.close(self.ctx.io);
        if (try self.one(stream)) return;
    }
}

fn one(self: *Endpoint, stream: net.Stream) !bool {
    const io = self.ctx.io;
    const a = self.memory.allocator();
    var rbuf: [8192]u8 = undefined;
    var read = stream.reader(io, &rbuf);
    const first = try read.interface.takeDelimiterInclusive('\n');
    var fields = std.mem.tokenizeAny(u8, first, " \t\r\n");
    const verb = fields.next() orelse return error.BadFixtureMethod;
    const uri = fields.next() orelse return error.BadFixtureTarget;
    const version = fields.next() orelse return error.BadFixtureHttpVersion;
    if ((!Case.eql(version, "HTTP/1.1") and !Case.eql(version, "HTTP/1.0")) or fields.next() != null)
        return error.BadFixtureHttpVersion;
    const done = Case.eql(verb, "GET") and Case.eql(uri, barrier);
    if (!done and !Case.eql(verb, "POST")) return error.BadFixtureMethod;

    const target = try a.dupe(u8, uri);
    var headers: std.ArrayList(Header) = .empty;
    var length: ?usize = null;
    var budget: usize = 16 * 1024;
    while (true) {
        const line = try read.interface.takeDelimiterInclusive('\n');
        if (line.len > budget or headers.items.len >= 128) return error.FixtureHeadTooLong;
        budget -= line.len;
        const value = std.mem.trim(u8, line, "\r\n");
        if (value.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, value, ':') orelse return error.BadFixtureHeader;
        const key = value[0..colon];
        const data = std.mem.trim(u8, value[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(key, "Content-Length")) {
            if (length != null) return error.BadFixtureContentLength;
            length = try std.fmt.parseInt(usize, data, 10);
        }
        if (std.ascii.eqlIgnoreCase(key, "Transfer-Encoding")) return error.UnexpectedFixtureTransferEncoding;
        try headers.append(a, .{ .name = try a.dupe(u8, key), .value = try a.dupe(u8, data) });
    }
    var wbuf: [4096]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    const out = &writer.interface;
    if (done) {
        try out.writeAll("HTTP/1.1 204 No Content\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
        try out.flush();
        return true;
    }

    if (self.records.items.len >= max_requests) return error.FixtureRequestLimit;
    const content_length = length orelse return error.MissingFixtureContentLength;
    if (content_length == 0 or content_length > max_body) return error.FixtureBodyTooLong;
    const bytes = try read.interface.readAlloc(a, content_length);
    const body = try std.json.parseFromSliceLeaky(Case.Json, a, bytes, .{});
    const planned = if (self.records.items.len < self.replies.len) self.replies[self.records.items.len] else default;
    const snapshot = if (planned.capture_fixture) |path| blk: {
        try Case.relative(path);
        break :blk self.ctx.dir.readFileAlloc(io, path, a, .limited(512 * 1024)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
    } else null;
    try self.records.append(a, .{ .target = target, .headers = headers.items, .body = body, .bytes = bytes, .snapshot = snapshot });
    if (planned.replace_fixture) |file| try self.ctx.write(file.file, file.data);
    if (planned.silent_until_gate) {
        try waitReplyGate(io, planned);
        return false;
    }
    var total = planned.body.len + planned.extra_length + planned.after_gate.len;
    for (planned.paced_parts) |part| total += part.len;
    try out.print("HTTP/1.1 {d} Fixture\r\nConnection: close\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n{s}\r\n", .{ planned.status, planned.content_type, total, planned.extra_headers });
    try out.writeAll(planned.body);
    try out.flush();
    try waitReplyGate(io, planned);
    if (planned.after_gate.len != 0) {
        try out.writeAll(planned.after_gate);
        try out.flush();
    }
    for (planned.paced_parts) |part| {
        try Io.sleep(io, .fromMilliseconds(planned.pace_ms), .awake);
        try out.writeAll(part);
        try out.flush();
    }
    return false;
}

fn waitReplyGate(io: Io, planned: Reply) !void {
    const gate = planned.wait_gate orelse return;
    const deadline = proc.now(io, planned.gate_ms);
    while (!gate.released.load(.acquire)) {
        if (proc.expired(io, deadline)) {
            gate.expired.store(true, .release);
            return;
        }
        try Io.sleep(io, .fromMilliseconds(2), .awake);
    }
}
