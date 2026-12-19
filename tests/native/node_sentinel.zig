//! CI proof only: record any attempt to invoke a guarded Node executable.
const std = @import("std");

pub fn main(init: std.process.Init) void {
    note(init) catch |err| {
        std.debug.print("Node guard could not record the attempted invocation: {s}\n", .{@errorName(err)});
        std.process.exit(98);
    };
    std.debug.print("A Node tool was invoked during a native Zig check\n", .{});
    std.process.exit(99);
}

fn note(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const folder = try std.process.executableDirPathAlloc(init.io, arena);
    const trace = try std.fs.path.join(arena, &.{ folder, "node-invocation" });
    const file = try std.Io.Dir.cwd().createFile(init.io, trace, .{ .truncate = true });
    defer file.close(init.io);
    try file.writeStreamingAll(init.io, "node invoked\n");
}
