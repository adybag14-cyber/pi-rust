//! A fixture consumer compiled from this standalone package. It depends on
//! the public pi_zig module only, with no provider, tools or filesystem.
const std = @import("std");
const sdk = @import("pi_zig").sdk;
const eq = std.mem.eql;

const first_line =
    \\{"type":"session","version":3,"id":"standalone-archive","timestamp":"2026-12-15T00:00:00.000Z","cwd":"."}
;
const lines =
    \\{"type":"message","id":"begin","parentId":null,"message":{"role":"user","content":"Question"}}
    \\{"type":"message","id":"left","parentId":"begin","message":{"role":"assistant","content":"Alternate fixture"}}
    \\{"type":"message","id":"right","parentId":"begin","message":{"role":"assistant","content":"Active fixture"}}
;

fn validate(a: std.mem.Allocator) !void {
    const bytes = try a.dupe(u8, first_line ++ "\n" ++ lines ++ "\n");
    defer a.free(bytes);

    var scanned = try sdk.inspectJsonlHeader(a, bytes);
    defer scanned.deinit();
    var current = try sdk.inspectJsonl(a, bytes, .active);
    defer current.deinit();
    var alternative = try sdk.inspectPiProjection(a, bytes, "left");
    defer alternative.deinit();

    // The independent results must not borrow even the header strings from
    // the caller's archived input, and selecting one branch must not leak
    // a sibling into the other branch.
    @memset(bytes, 0);

    if (scanned.format != .pi or (scanned.version orelse 0) != 3 or
        !eq(u8, scanned.id, "standalone-archive")) return error.HeaderNotOwned;
    if (current.entries.len != 2 or current.leaf == null or
        !eq(u8, current.leaf.?, "right") or !eq(u8, current.entries[0].content, "Question") or
        !eq(u8, current.entries[1].content, "Active fixture")) return error.ActiveScopeMismatch;
    const history = alternative.history;
    if (history.entries.len != 2 or history.leaf == null or
        !eq(u8, history.leaf.?, "left") or !eq(u8, history.entries[0].content, "Question") or
        !eq(u8, history.entries[1].content, "Alternate fixture")) return error.AlternateScopeMismatch;

    // The header-only reader deliberately does not certify the body.
    const broken = first_line ++ "\n" ++ "{broken document";
    var header_only = try sdk.inspectJsonlHeader(a, broken);
    defer header_only.deinit();
    if (!eq(u8, header_only.id, scanned.id)) return error.HeaderScopeMismatch;
    if (sdk.inspectJsonl(a, broken, .active)) |value| {
        var unexpected = value;
        unexpected.deinit();
        return error.AcceptedMalformedBody;
    } else |err| {
        if (err == error.OutOfMemory) return err;
    }
}

pub fn main(init: std.process.Init) !void {
    try validate(init.gpa);
    try std.Io.File.stdout().writeStreamingAll(init.io, "Independent archive SDK contract passed\n");
}
