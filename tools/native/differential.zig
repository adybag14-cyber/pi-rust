//! Compare per-host native case manifests against the preserved legacy suite.
const std = @import("std");
const c = @import("common.zig");
const Context = c.Context;

const Status = enum { passed, skipped, failed };
const Result = struct { status: Status, skip_reason: []const u8 = "" };
const Outcomes = std.StringArrayHashMapUnmanaged(Result);
const legacy_cases = 229;

fn nameIsClean(name: []const u8) bool {
    if (!c.hasPrefix(name, "test_") and !c.hasPrefix(name, "native_") and !c.hasPrefix(name, "runner_")) return false;
    for (name) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '_') return false;
    return true;
}

fn add(ctx: Context, cases: *Outcomes, name: []const u8, verdict: Result) !void {
    if (!nameIsClean(name)) return error.InvalidCaseIdentifier;
    const slot = try cases.getOrPut(ctx.a, name);
    if (slot.found_existing) {
        if (!@import("builtin").is_test) std.debug.print("duplicate case identifier: {s}\n", .{name});
        return error.DuplicateCaseIdentifier;
    }
    slot.value_ptr.* = verdict;
}

fn legacyOutcome(value: []const u8) !Result {
    const outcome = c.trim(value);
    if (c.eql(outcome, "ok")) return .{ .status = .passed };
    if (c.hasPrefix(outcome, "skipped '") and c.hasSuffix(outcome, "'")) {
        const reason = outcome["skipped '".len .. outcome.len - 1];
        if (reason.len == 0) return error.MissingSkipReason;
        return .{ .status = .skipped, .skip_reason = reason };
    }
    if (c.eql(outcome, "FAIL") or c.eql(outcome, "ERROR")) return .{ .status = .failed };
    return error.InvalidLegacyVerdict;
}

fn readLegacy(ctx: Context, raw: []const u8) !Outcomes {
    var cases: Outcomes = .empty;
    var lines = c.lines(raw);
    var docstring_case: ?[]const u8 = null;
    while (lines.next()) |raw_line| {
        const line = c.trim(raw_line);
        if (docstring_case) |name| {
            // unittest puts a non-empty test docstring on a second line
            // before the result separator; no other line may intervene.
            const sep = std.mem.lastIndexOf(u8, line, " ... ") orelse return error.MissingDocstringVerdict;
            if (sep == 0) return error.MissingTestDocstring;
            try add(ctx, &cases, name, try legacyOutcome(line[sep + " ... ".len ..]));
            docstring_case = null;
            continue;
        }
        if (!c.hasPrefix(line, "test_")) continue;
        const fields = try c.splitAt(line, " (");
        if (c.hasSuffix(fields.after, ")")) {
            docstring_case = fields.before;
            continue;
        }
        const outcome = (try c.splitAt(fields.after, ") ... ")).after;
        try add(ctx, &cases, fields.before, try legacyOutcome(outcome));
    }
    if (docstring_case != null) return error.MissingDocstringVerdict;
    return cases;
}

fn readNative(ctx: Context, raw: []const u8) !Outcomes {
    var cases: Outcomes = .empty;
    var lines = c.lines(raw);
    while (lines.next()) |raw_line| {
        const line = c.trim(raw_line);
        if (c.hasPrefix(line, "PASS ")) {
            try add(ctx, &cases, line[5..], .{ .status = .passed });
        } else if (c.hasPrefix(line, "SKIP ")) {
            const fields = try c.splitAt(line[5..], ": ");
            if (fields.after.len == 0) return error.MissingSkipReason;
            try add(ctx, &cases, fields.before, .{ .status = .skipped, .skip_reason = fields.after });
        } else if (c.hasPrefix(line, "FAIL ")) {
            const fields = try c.splitAt(line[5..], ": ");
            try add(ctx, &cases, fields.before, .{ .status = .failed });
        }
    }
    return cases;
}

pub fn compare(ctx: Context, legacy_path: []const u8, native_path: []const u8, partial: bool) !void {
    const legacy = try readLegacy(ctx, try ctx.read(legacy_path, 1024 * 1024));
    const native = try readNative(ctx, try ctx.read(native_path, 1024 * 1024));
    if (legacy.count() != legacy_cases or native.count() == 0) return error.IncompleteCaseLog;
    var missing: usize = 0;
    var checked: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    for (legacy.keys(), legacy.values()) |name, old| {
        if (old.status == .failed) {
            std.debug.print("legacy case failed: {s}\n", .{name});
            failed += 1;
        }
        const current = native.get(name) orelse {
            missing += 1;
            if (!partial) std.debug.print("missing native case: {s}\n", .{name});
            continue;
        };
        checked += 1;
        if (current.status == .skipped) skipped += 1;
        if (current.status != old.status or !c.eql(current.skip_reason, old.skip_reason)) {
            std.debug.print("mismatched case {s}: {s} ({s}) vs {s} ({s})\n", .{
                name, @tagName(old.status), old.skip_reason, @tagName(current.status), current.skip_reason,
            });
            failed += 1;
        }
    }
    for (native.keys(), native.values()) |name, new| {
        if (!legacy.contains(name) and (new.status == .failed or c.hasPrefix(name, "test_"))) {
            std.debug.print("failed native-only assertion or unmapped legacy ID: {s}\n", .{name});
            failed += 1;
        }
    }
    std.debug.print("{d}/{d} named legacy results compared; {d} mapped platform skips; {d} not yet native; {d} errors\n", .{
        checked, legacy_cases, skipped, missing, failed,
    });
    if (failed != 0) return error.CaseResultsDiffer;
    if (missing != 0 and !partial) return error.IncompleteNativeMigration;
    if (missing != 0) std.debug.print("Partial comparison only: the Python suite must stay enabled.\n", .{});
}

test "case log parsers distinguish exact skips and reject duplicate names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: Context = .{ .a = arena.allocator(), .io = std.testing.io };
    const legacy = try readLegacy(ctx,
        \\test_a (__main__.Cli.test_a) ... ok
        \\test_b (__main__.Cli.test_b) ... skipped 'PTY-backed terminal color test'
        \\test_c (__main__.Cli.test_c)
        \\Has a descriptive name on a separate line. ... ok
        \\
    );
    const native = try readNative(ctx, "PASS test_a\r\nSKIP test_b: PTY-backed terminal color test\r\nPASS test_c\r\n");
    try std.testing.expectEqual(@as(usize, 3), legacy.count());
    try std.testing.expectEqual(@as(usize, 3), native.count());
    try std.testing.expectEqualStrings(legacy.get("test_b").?.skip_reason, native.get("test_b").?.skip_reason);
    try std.testing.expectError(error.MissingDocstringVerdict, readLegacy(ctx, "test_a (__main__.Cli.test_a)\n"));
    try std.testing.expectError(error.DuplicateCaseIdentifier, readNative(ctx, "PASS test_a\nPASS test_a\n"));
}
