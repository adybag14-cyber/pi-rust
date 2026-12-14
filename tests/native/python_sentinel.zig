//! Verification-only executable. If a standard check invokes Python by
//! name, record it beside this locally built guard and fail. Never installed.
const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) void {
    note(init) catch |err| {
        std.debug.print("Python guard could not record the attempted invocation: {s}\n", .{@errorName(err)});
        std.process.exit(98);
    };
    std.debug.print("Python was invoked in a Zig-only check\n", .{});
    std.process.exit(99);
}

fn note(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const folder = try std.process.executableDirPathAlloc(init.io, a);
    const target = try std.fs.path.join(a, &.{ folder, "python-invocation" });
    const file = try Io.Dir.cwd().createFile(init.io, target, .{ .truncate = true });
    defer file.close(init.io);
    try file.writeStreamingAll(init.io, "python invoked\n");
}
