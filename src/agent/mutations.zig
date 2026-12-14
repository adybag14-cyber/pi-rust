//! In-process, caller-owned queue for concurrent low-level tool sessions.
//! Reserve *every* spelling an edit might choose before looking up its target.
//! Disjoint requests can run concurrently; overlapping requests wait in
//! registration order. This is neither an OS lock nor a file permission check.
const std = @import("std");
const names = @import("tool_path.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const windows = @import("builtin").os.tag == .windows;

pub const Queue = struct {
    /// One queue per cooperating group on the same Io runtime. Keep the queue
    /// at a stable address until all tool calls (including cancellation) end.
    io: Io,
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    requests: std.DoublyLinkedList = .{},
    count: usize = 0,

    fn begin(self: *Queue, lease: *Lease) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (self.count >= 512) return error.MutationQueueFull;
        lease.* = .{ .owner = self };
        self.requests.append(&lease.node);
        self.count += 1;
    }
};

fn equal(a: []const u8, b: []const u8) bool {
    if (windows) return std.os.windows.eqlIgnoreCaseWtf8(a, b);
    return std.mem.eql(u8, a, b);
}

const Key = struct {
    lexical: []const u8,
    canonical: ?[]const u8 = null,

    fn matches(a: Key, b: Key) bool {
        if (equal(a.lexical, b.lexical)) return true;
        if (a.canonical) |path| {
            if (equal(path, b.lexical)) return true;
            if (b.canonical) |other| if (equal(path, other)) return true;
        }
        return if (b.canonical) |path| equal(path, a.lexical) else false;
    }

    fn init(a: Allocator, io: Io, path: []const u8) !Key {
        const absolute = if (std.fs.path.isAbsolute(path)) path else try std.fs.path.resolve(a, &.{ try std.process.currentPathAlloc(io, a), path });
        if (windows and !std.unicode.wtf8ValidateSlice(absolute)) return error.InvalidPath;
        var key = Key{ .lexical = absolute };
        // Key only; neither read nor write through the canonicalized path.
        // File tools reject link targets. Resolve the *parent*, which also
        // handles a missing leaf in an aliased but existing directory.
        const parent = std.fs.path.dirname(absolute) orelse return key;
        const real = Io.Dir.cwd().realPathFileAlloc(io, parent, a) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            // Missing parents and inaccessible *alternate* spellings must
            // not invalidate a mutation. Probe only after taking our turn.
            else => return key,
        };
        const canonical = try std.fs.path.join(a, &.{ real, std.fs.path.basename(absolute) });
        if (windows and !std.unicode.wtf8ValidateSlice(canonical)) return key;
        if (!equal(canonical, absolute)) key.canonical = canonical;
        return key;
    }
};

pub const Lease = struct {
    owner: ?*Queue = null,
    node: std.DoublyLinkedList.Node = .{},
    keys: ?[]const Key = null,

    /// Use a per-call arena and keep the lease and arena in place until
    /// release. No queue-owned heap allocation or background thread.
    pub fn acquire(self: *Lease, queue: ?*Queue, a: Allocator, options: []const names.Located) !void {
        const q = queue orelse return;
        try self.register(q, a, options);
        try self.wait();
    }

    fn register(self: *Lease, q: *Queue, a: Allocator, options: []const names.Located) !void {
        std.debug.assert(self.owner == null and options.len != 0);
        // Publish registration first, before a filesystem call can yield.
        // No mutex is held while computing the keys.
        try q.begin(self);
        errdefer self.release();
        const keys = try a.alloc(Key, options.len);
        for (options, keys) |option, *key| key.* = try Key.init(a, q.io, option.full);
        try q.mutex.lock(q.io);
        defer q.mutex.unlock(q.io);
        self.keys = keys;
        q.changed.broadcast(q.io);
    }

    // Requires the queue mutex when concurrent operations are possible.
    fn blocked(self: *const Lease) bool {
        var cursor = self.node.prev;
        while (cursor) |node| : (cursor = node.prev) {
            const older: *Lease = @fieldParentPtr("node", node);
            const prior = older.keys orelse return true;
            for (self.keys.?) |key| {
                for (prior) |other| if (key.matches(other)) return true;
            }
        }
        return false;
    }

    fn wait(self: *Lease) !void {
        const q = self.owner.?;
        errdefer self.release();
        try q.mutex.lock(q.io);
        defer q.mutex.unlock(q.io);
        while (self.blocked()) try q.changed.wait(q.io, &q.mutex);
    }

    pub fn release(self: *Lease) void {
        const q = self.owner orelse return;
        q.mutex.lockUncancelable(q.io);
        defer q.mutex.unlock(q.io);
        q.requests.remove(&self.node);
        q.count -= 1;
        self.* = .{};
        q.changed.broadcast(q.io);
    }
};

test "alternatives reserve their union in request order and a disjoint name can proceed" {
    const t = std.testing;
    var temp = std.heap.ArenaAllocator.init(t.allocator);
    defer temp.deinit();
    const a = temp.allocator();
    var queue = Queue{ .io = t.io };
    const a_name = try names.destination(a, ".", null, "10 AM.txt");
    const b_name = try names.destination(a, ".", null, "10\u{202f}AM.txt");
    const both = try names.candidates(a, ".", null, "10 AM.txt");
    const other = try names.destination(a, ".", null, "other");
    var first = Lease{};
    defer first.release();
    var joined = Lease{};
    defer joined.release();
    var third = Lease{};
    defer third.release();
    var distinct = Lease{};
    defer distinct.release();
    try first.acquire(&queue, a, &.{a_name});
    try joined.register(&queue, a, both);
    try third.register(&queue, a, &.{b_name});
    try distinct.register(&queue, a, &.{other});
    try t.expect(joined.blocked() and third.blocked() and !distinct.blocked());
    first.release();
    try t.expect(!joined.blocked() and third.blocked());
    joined.release();
    try t.expect(!third.blocked());
    third.release();
    distinct.release();
    try t.expectEqual(0, queue.count);
    try t.expect(queue.requests.first == null and queue.requests.last == null);
}

test "cancelled wait and failed registration release the exact reservation" {
    const t = std.testing;
    var temp = std.heap.ArenaAllocator.init(t.allocator);
    defer temp.deinit();
    const a = temp.allocator();
    var queue = Queue{ .io = t.io };
    const options = try names.candidates(a, ".", null, "10 AM");
    var active = Lease{};
    defer active.release();
    var waiting = Lease{};
    defer waiting.release();
    try active.acquire(&queue, a, options);
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, waiting.register(&queue, failing.allocator(), options));
    try t.expectEqual(1, queue.count);
    try waiting.register(&queue, a, options);
    var future = try t.io.concurrent(Lease.wait, .{&waiting});
    try t.expectError(error.Canceled, future.cancel(t.io));
    try t.expectEqual(1, queue.count);
    active.release();
    try waiting.acquire(&queue, a, options);
    waiting.release();
    try t.expectEqual(0, queue.count);
}

test "queue keys include canonical parent aliases and Windows case folding" {
    const t = std.testing;
    const a = Key{ .lexical = "alias/path", .canonical = "real/path" };
    const b = Key{ .lexical = "second/path", .canonical = "real/path" };
    const c = Key{ .lexical = "real/path" };
    try t.expect(a.matches(b) and b.matches(c) and c.matches(a));
    try t.expectEqual(windows, equal("path/É", "path/é"));
}
