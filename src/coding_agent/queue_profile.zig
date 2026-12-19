//! Scalar preferences for the existing queue lanes. No file authority here.
const std = @import("std");
const Mode = @import("../agent/inbox.zig").Mode;
const Value = std.json.Value;

pub const Modes = struct {
    steering: ?Mode = null,
    follow_up: ?Mode = null,

    fn read(value: Value) !Mode {
        if (value != .string or value.string.len == 0 or std.mem.indexOfAny(u8, value.string, "\r\n\x00") != null)
            return error.InvalidSetting;
        return std.meta.stringToEnum(Mode, value.string) orelse error.InvalidQueueMode;
    }

    pub fn parse(obj: std.json.ObjectMap) !Modes {
        // Migrate the legacy spelling only when the modern key is absent.
        const steering = obj.get("steeringMode") orelse obj.get("queueMode");
        return .{
            .steering = if (steering) |value| try read(value) else null,
            .follow_up = if (obj.get("followUpMode")) |value| try read(value) else null,
        };
    }
};
