//! One explicitly staged local PNG for a future interactive prompt.
//! No path search, outbound action, project resource discovery or persistence.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const images = @import("../ai/images.zig");

pub const Conversation = struct {
    id: []const u8,
    tip: ?[]const u8 = null,
};

fn validName(name: []const u8) bool {
    if (name.len < 5 or name.len > 128 or !std.ascii.eqlIgnoreCase(name[name.len - 4 ..], ".png")) return false;
    if (!std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != ' ' and c != '.') return false;
    }
    const end = std.mem.indexOfScalar(u8, name, '.').?;
    const device = std.mem.trimEnd(u8, name[0..end], " ");
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(device, reserved)) return false;
    }
    if (device.len == 4 and std.ascii.isDigit(device[3]) and
        (std.ascii.eqlIgnoreCase(device[0..3], "COM") or std.ascii.eqlIgnoreCase(device[0..3], "LPT"))) return false;
    return true;
}

fn ordinary(meta: Io.File.Stat) bool {
    return meta.kind == .file and meta.nlink == 1;
}

fn same(left: Io.File.Stat, right: Io.File.Stat) bool {
    return ordinary(left) and ordinary(right) and left.inode == right.inode and left.size == right.size and
        std.meta.eql(left.mtime, right.mtime);
}

fn load(a: Allocator, io: Io, directory: Io.Dir, leaf: []const u8) ![]const u8 {
    if (!validName(leaf)) return error.AttachmentMustBeLocalPng;
    const named = try directory.statFile(io, leaf, .{ .follow_symlinks = false });
    if (!ordinary(named)) return error.AttachmentMustBeRegularFile;
    if (named.size > images.max_file_bytes) return error.ImageLimitExceeded;
    const opened = try directory.openFile(io, leaf, .{
        .mode = .read_only,
        .follow_symlinks = false,
        .allow_directory = false,
        .resolve_beneath = true,
    });
    const version = builtin.zig_version;
    const file = if (comptime builtin.os.tag == .windows and version.major == 0 and version.minor == 16 and version.patch == 0) fixed: {
        var adjusted = opened;
        adjusted.flags.nonblocking = true;
        break :fixed adjusted;
    } else opened;
    defer file.close(io);
    if (!same(named, try file.stat(io))) return error.AttachmentChanged;
    var buffer: [4096]u8 = undefined;
    var reader: Io.File.Reader = .init(file, io, &buffer);
    const bytes = try reader.interface.allocRemaining(a, .limited(images.max_file_bytes + 1));
    errdefer a.free(bytes);
    if (bytes.len > images.max_file_bytes) return error.ImageLimitExceeded;
    if (bytes.len != named.size or !same(named, try file.stat(io)) or
        !same(named, try directory.statFile(io, leaf, .{ .follow_symlinks = false }))) return error.AttachmentChanged;
    if (images.identify(bytes) != .png) return error.AttachmentMustBeLocalPng;
    return bytes;
}

fn sameTip(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |id| return if (b) |other| std.mem.eql(u8, id, other) else false;
    return b == null;
}

pub const Pending = struct {
    current: ?Entry = null,

    const Entry = struct {
        id: []u8,
        tip: ?[]u8,
        images: []const images.Image,
    };

    pub fn clear(self: *Pending, a: Allocator) void {
        const entry = self.current orelse return;
        images.free(a, entry.images);
        if (entry.tip) |tip| a.free(tip);
        a.free(entry.id);
        self.current = null;
    }

    pub fn hasImage(self: Pending) bool {
        return self.current != null;
    }

    pub fn sync(self: *Pending, a: Allocator, active: Conversation) bool {
        const entry = self.current orelse return false;
        if (std.mem.eql(u8, entry.id, active.id) and sameTip(entry.tip, active.tip)) return false;
        self.clear(a);
        return true;
    }

    pub fn view(self: Pending) []const images.Image {
        return if (self.current) |entry| entry.images else &.{};
    }

    /// Replace only after the complete next image and its session binding
    /// are validated and owned. A refused attempt keeps the prior preview.
    pub fn stage(self: *Pending, a: Allocator, io: Io, directory: Io.Dir, leaf: []const u8, active: Conversation, blocked: bool, resize: bool) !void {
        if (blocked) return error.ImagesBlocked;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const memory = scratch.allocator();
        const bytes = try load(memory, io, directory, leaf);
        return self.replace(a, memory, bytes, active, resize);
    }

    pub fn stageCaptured(self: *Pending, a: Allocator, canonical_png: []const u8, active: Conversation, blocked: bool, resize: bool) !void {
        if (blocked) return error.ImagesBlocked;
        if (images.identify(canonical_png) != .png) return error.UnsupportedImage;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        return self.replace(a, scratch.allocator(), canonical_png, active, resize);
    }

    fn replace(self: *Pending, a: Allocator, memory: Allocator, bytes: []const u8, active: Conversation, resize: bool) !void {
        var builder: images.Builder = .{ .local_png_resize_allocator = if (resize) a else null };
        try builder.add(memory, bytes);
        const owned = try images.clone(a, builder.items.items);
        errdefer images.free(a, owned);
        const id = try a.dupe(u8, active.id);
        errdefer a.free(id);
        const tip = if (active.tip) |value| try a.dupe(u8, value) else null;
        self.clear(a);
        self.current = .{ .id = id, .tip = tip, .images = owned };
    }
};

test "explicit local PNG retains previous bytes on refusal and clears on conversation change" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var owned = t.tmpDir(.{});
    defer owned.cleanup();
    var p: Pending = .{};
    defer p.clear(a);
    const b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+Xc4sAAAAASUVORK5CYII=";
    const decoder = std.base64.standard.Decoder;
    const bytes = try a.alloc(u8, try decoder.calcSizeForSlice(b64));
    defer a.free(bytes);
    try decoder.decode(bytes, b64);
    try owned.dir.writeFile(io, .{ .sub_path = "tile 1.png", .data = bytes });
    try owned.dir.writeFile(io, .{ .sub_path = "not.png", .data = "not an image" });
    try owned.dir.createDir(io, "folder.png", .default_dir);
    const scope: Conversation = .{ .id = "sample-session", .tip = "entry-1" };

    try t.expectError(error.ImagesBlocked, p.stage(a, io, owned.dir, "missing.png", scope, true, false));
    try t.expect(!p.hasImage());
    try p.stage(a, io, owned.dir, "tile 1.png", scope, false, true);
    try t.expectEqual(@as(usize, 1), p.view().len);
    try t.expectEqual(images.Format.png, p.view()[0].format);
    try t.expectEqualStrings(b64, p.view()[0].data);
    try t.expectError(error.AttachmentMustBeLocalPng, p.stage(a, io, owned.dir, "not.png", scope, false, false));
    try t.expectError(error.AttachmentMustBeRegularFile, p.stage(a, io, owned.dir, "folder.png", scope, false, false));
    try t.expectEqualStrings(b64, p.view()[0].data);
    try t.expect(!p.sync(a, scope));
    try t.expect(p.sync(a, .{ .id = scope.id, .tip = "entry-2" }));
    try t.expect(!p.hasImage() and p.view().len == 0);
}

test "interactive PNG filenames are single ordinary names" {
    const t = std.testing;
    try t.expect(validName("plain A.PNG"));
    for ([_][]const u8{
        ".hidden.png", "../x.png",        "sub/x.png", "sub\\x.png",   "C:x.png",   "NUL.png", "AuX.photo.png",
        "COM2.png",    "LPT7.backup.png", "x.png ",    "x.png:secret", "x\x1b.png", "not.jpg",
    }) |unsafe_name| try t.expect(!validName(unsafe_name));
}

test "interactive PNG reader refuses symbolic links" {
    const t = std.testing;
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const io = t.io;
    var owned = t.tmpDir(.{});
    defer owned.cleanup();
    try owned.dir.writeFile(io, .{ .sub_path = "actual.png", .data = "not read through the alias" });
    try owned.dir.symLink(io, "actual.png", "alias.png", .{});
    try t.expectError(error.AttachmentMustBeRegularFile, load(t.allocator, io, owned.dir, "alias.png"));
}
