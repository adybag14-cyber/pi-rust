//! A small, fixed action vocabulary, never arbitrary commands, expansions or
//! executable keymaps. Only consulted by the enhanced fullscreen editor.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Key = enum {
    @"ctrl+p",
    @"ctrl+r",
    @"ctrl+l",
    @"ctrl+o",
    @"ctrl+n",
    @"ctrl+t",
    @"ctrl+x",
    @"alt+p",
    @"shift+tab",
    @"ctrl+shift+p",
    @"ctrl+shift+f",
    @"ctrl+shift+g",
    @"ctrl+up",
    @"ctrl+down",
    @"ctrl+shift+up",
    @"ctrl+shift+down",
    @"ctrl+home",
    @"ctrl+end",
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    @"ctrl+s",
    @"ctrl+a",
    @"ctrl+u",
    @"ctrl+shift+o",
    @"shift+t",
    @"shift+l",
    @"ctrl+left",
    @"ctrl+right",
    @"alt+left",
    @"alt+right",
    @"alt+up",
    @"alt+down",
    up,
    down,
    pageUp,
    pageDown,
    left,
    right,
    home,
    end,
    backspace,
    delete,
    @"shift+backspace",
    @"shift+delete",
    @"ctrl+pageUp",
    @"ctrl+pageDown",
    @"alt+backspace",
    @"alt+delete",
    @"alt+b",
    @"alt+d",
    @"alt+f",
    @"alt+y",
    @"alt+enter",
    @"shift+enter",
    @"ctrl+b",
    @"ctrl+e",
    @"ctrl+f",
    @"ctrl+g",
    @"ctrl+j",
    @"ctrl+k",
    @"ctrl+q",
    @"alt+q",
    @"alt+v",
    @"ctrl+w",
    @"ctrl+y",
    @"ctrl+z",
    @"ctrl+-",
    @"ctrl+]",
    @"ctrl+alt+]",
    @"alt+z",
    escape,
    @"ctrl+d", // Only the native tree may receive or bind this key.

    /// Raw Ctrl+C, Ctrl+D, CR, LF and Tab have no generic editor identity.
    /// Windows ASCII LF is not distinguishable
    /// from Enter; an unambiguous CSI-u Ctrl+J is supported below.
    pub fn editorControl(b: u8) ?Key {
        return switch (b) {
            0x01 => .@"ctrl+a",
            0x02 => .@"ctrl+b",
            0x05 => .@"ctrl+e",
            0x06 => .@"ctrl+f",
            0x07 => .@"ctrl+g",
            0x08, 0x7f => .backspace,
            0x0b => .@"ctrl+k",
            0x11 => .@"ctrl+q",
            0x15 => .@"ctrl+u",
            0x17 => .@"ctrl+w",
            0x19 => .@"ctrl+y",
            0x1a => .@"ctrl+z",
            0x1d => .@"ctrl+]",
            0x1f => .@"ctrl+-",
            else => control(b),
        };
    }

    /// Only recognized terminal events get identities. Never turn a
    /// release, arbitrary printable key, paste marker or mouse input into
    /// an editor binding.
    pub fn editorSequence(code: []const u8, csi: bool) ?Key {
        if (sequence(code)) |key| return key;
        for ([_]struct { []const u8, Key }{
            .{ "C", .right }, .{ "D", .left },  .{ "H", .home },
            .{ "1~", .home }, .{ "7~", .home }, .{ "F", .end },
            .{ "4~", .end },  .{ "8~", .end },  .{ "3~", .delete },
        }) |pair| {
            if (std.mem.eql(u8, code, pair[0])) return pair[1];
        }
        if (!csi) return null;
        for ([_]struct { []const u8, Key }{
            .{ "3;2~", .@"shift+delete" },  .{ "3;3~", .@"alt+delete" },
            .{ "5;5~", .@"ctrl+pageUp" },   .{ "5^", .@"ctrl+pageUp" },
            .{ "6;5~", .@"ctrl+pageDown" }, .{ "6^", .@"ctrl+pageDown" },
            .{ "1;5A", .@"ctrl+up" },       .{ "1;5B", .@"ctrl+down" },
            .{ "1;6A", .@"ctrl+shift+up" }, .{ "1;6B", .@"ctrl+shift+down" },
            .{ "1;5H", .@"ctrl+home" },     .{ "1;5~", .@"ctrl+home" },
            .{ "1;5F", .@"ctrl+end" },      .{ "4;5~", .@"ctrl+end" },
        }) |pair| {
            if (std.mem.eql(u8, code, pair[0])) return pair[1];
        }
        for ([_]struct { []const u8, Key }{
            .{ "13;2", .@"shift+enter" },      .{ "13;3", .@"alt+enter" },
            .{ "127;2", .@"shift+backspace" }, .{ "127;3", .@"alt+backspace" },
            .{ "98;3", .@"alt+b" },            .{ "100;3", .@"alt+d" },
            .{ "102;3", .@"alt+f" },           .{ "121;3", .@"alt+y" },
            .{ "122;3", .@"alt+z" },           .{ "97;5", .@"ctrl+a" },
            .{ "98;5", .@"ctrl+b" },           .{ "101;5", .@"ctrl+e" },
            .{ "102;5", .@"ctrl+f" },          .{ "103;5", .@"ctrl+g" },
            .{ "106;5", .@"ctrl+j" },          .{ "107;5", .@"ctrl+k" },
            .{ "118;3", .@"alt+v" },           .{ "113;5", .@"ctrl+q" },
            .{ "113;3", .@"alt+q" },           .{ "117;5", .@"ctrl+u" },
            .{ "119;5", .@"ctrl+w" },          .{ "121;5", .@"ctrl+y" },
            .{ "122;5", .@"ctrl+z" },          .{ "102;6", .@"ctrl+shift+f" },
            .{ "70;6", .@"ctrl+shift+f" },     .{ "103;6", .@"ctrl+shift+g" },
            .{ "71;6", .@"ctrl+shift+g" },     .{ "45;5", .@"ctrl+-" },
            .{ "93;5", .@"ctrl+]" },           .{ "93;7", .@"ctrl+alt+]" },
        }) |pair| {
            if (!std.mem.startsWith(u8, code, pair[0])) continue;
            const suffix = code[pair[0].len..];
            if (std.mem.eql(u8, suffix, "u") or std.mem.eql(u8, suffix, ":1u") or std.mem.eql(u8, suffix, ":2u"))
                return pair[1];
        }
        return null;
    }

    fn isAppShortcut(self: Key) bool {
        return switch (self) {
            .@"ctrl+p",
            .@"ctrl+r",
            .@"ctrl+l",
            .@"ctrl+o",
            .@"ctrl+n",
            .@"ctrl+t",
            .@"ctrl+x",
            .@"alt+p",
            .@"shift+tab",
            .@"ctrl+shift+p",
            .f1,
            .f2,
            .f3,
            .f4,
            .f5,
            .f6,
            .f7,
            .f8,
            .f9,
            .f10,
            .f11,
            .f12,
            => true,
            else => false,
        };
    }

    pub fn nativeEdit(self: Key) ?Edit {
        return switch (self) {
            .up => .@"tui.editor.cursorUp",
            .down => .@"tui.editor.cursorDown",
            .left, .@"ctrl+b" => .@"tui.editor.cursorLeft",
            .right, .@"ctrl+f" => .@"tui.editor.cursorRight",
            .@"alt+left", .@"ctrl+left", .@"alt+b" => .@"tui.editor.cursorWordLeft",
            .@"alt+right", .@"ctrl+right", .@"alt+f" => .@"tui.editor.cursorWordRight",
            .home, .@"ctrl+a" => .@"tui.editor.cursorLineStart",
            .end, .@"ctrl+e" => .@"tui.editor.cursorLineEnd",
            .@"ctrl+]" => .@"tui.editor.jumpForward",
            .@"ctrl+alt+]" => .@"tui.editor.jumpBackward",
            .pageUp, .@"ctrl+pageUp" => .@"tui.editor.pageUp",
            .pageDown, .@"ctrl+pageDown" => .@"tui.editor.pageDown",
            .backspace, .@"shift+backspace" => .@"tui.editor.deleteCharBackward",
            .delete, .@"shift+delete" => .@"tui.editor.deleteCharForward",
            .@"ctrl+w", .@"alt+backspace" => .@"tui.editor.deleteWordBackward",
            .@"alt+d", .@"alt+delete" => .@"tui.editor.deleteWordForward",
            .@"ctrl+u" => .@"tui.editor.deleteToLineStart",
            .@"ctrl+k" => .@"tui.editor.deleteToLineEnd",
            .@"ctrl+y" => .@"tui.editor.yank",
            .@"alt+y" => .@"tui.editor.yankPop",
            .@"ctrl+-" => .@"tui.editor.undo",
            .@"alt+enter", .@"shift+enter", .@"ctrl+j" => .@"tui.input.newLine",
            else => null,
        };
    }

    fn canActInEditor(self: Key) bool {
        return self.isAppShortcut() or self.nativeEdit() != null or switch (self) {
            .@"ctrl+g", .@"ctrl+z", .@"alt+z" => true,
            else => false,
        };
    }

    pub fn isPickerMovement(self: Key) bool {
        return switch (self) {
            .up, .down, .pageUp, .pageDown => true,
            else => false,
        };
    }

    pub fn isScopeMovement(self: Key) bool {
        return self == .@"alt+up" or self == .@"alt+down";
    }

    pub fn isTreeBranchChord(self: Key) bool {
        return switch (self) {
            .@"ctrl+left", .@"ctrl+right", .@"alt+left", .@"alt+right" => true,
            else => false,
        };
    }

    pub fn control(b: u8) ?Key {
        return switch (b) {
            0x10 => .@"ctrl+p",
            0x12 => .@"ctrl+r",
            0x0c => .@"ctrl+l",
            0x0f => .@"ctrl+o",
            0x0e => .@"ctrl+n",
            0x14 => .@"ctrl+t",
            0x18 => .@"ctrl+x",
            else => null,
        };
    }

    pub fn sequence(code: []const u8) ?Key {
        for ([_]struct { []const u8, Key }{
            .{ "1;5D", .@"ctrl+left" },
            .{ "1;5C", .@"ctrl+right" },
            .{ "1;3D", .@"alt+left" },
            .{ "1;3C", .@"alt+right" },
            .{ "1;3A", .@"alt+up" },
            .{ "1;3B", .@"alt+down" },
            .{ "A", .up },
            .{ "B", .down },
            .{ "5~", .pageUp },
            .{ "6~", .pageDown },
        }) |pair| {
            if (std.mem.eql(u8, code, pair[0])) return pair[1];
        }
        for ([_]struct { []const u8, Key }{
            .{ "Z", .@"shift+tab" },         .{ "112;6u", .@"ctrl+shift+p" }, .{ "80;6u", .@"ctrl+shift+p" },
            .{ "111;6u", .@"ctrl+shift+o" }, .{ "79;6u", .@"ctrl+shift+o" },  .{ "P", .f1 },
            .{ "108;2u", .@"shift+l" },      .{ "76;2u", .@"shift+l" },       .{ "116;2u", .@"shift+t" },
            .{ "84;2u", .@"shift+t" },       .{ "Q", .f2 },                   .{ "R", .f3 },
            .{ "S", .f4 },                   .{ "11~", .f1 },                 .{ "12~", .f2 },
            .{ "13~", .f3 },                 .{ "14~", .f4 },                 .{ "15~", .f5 },
            .{ "17~", .f6 },                 .{ "18~", .f7 },                 .{ "19~", .f8 },
            .{ "20~", .f9 },                 .{ "21~", .f10 },                .{ "23~", .f11 },
            .{ "24~", .f12 },
        }) |pair| {
            if (std.mem.eql(u8, code, pair[0])) return pair[1];
        }
        return null;
    }

    fn parse(name: []const u8) !Key {
        if (std.mem.eql(u8, name, "ctrl+d")) return error.UnknownEditorKey;
        if (std.mem.eql(u8, name, "shift+ctrl+p")) return .@"ctrl+shift+p";
        if (std.mem.eql(u8, name, "shift+ctrl+o")) return .@"ctrl+shift+o";
        if (std.mem.eql(u8, name, "alt+ctrl+]")) return .@"ctrl+alt+]";
        if (std.mem.eql(u8, name, "shift+ctrl+f")) return .@"ctrl+shift+f";
        if (std.mem.eql(u8, name, "shift+ctrl+g")) return .@"ctrl+shift+g";
        if (std.mem.eql(u8, name, "shift+ctrl+up")) return .@"ctrl+shift+up";
        if (std.mem.eql(u8, name, "shift+ctrl+down")) return .@"ctrl+shift+down";
        return std.meta.stringToEnum(Key, name) orelse error.UnknownEditorKey;
    }
};

const Action = enum {
    @"app.model.cycleForward",
    @"app.model.cycleBackward",
    @"app.model.select",
    @"app.thinking.cycle",
    @"app.tools.expand",
    @"app.message.copy",
    @"app.session.tree",
    @"app.session.new",
    @"app.session.resume",
    @"app.session.fork",
    @"pi.settings",
    @"pi.sessionInfo",
    @"pi.reload",
    @"pi.help",

    fn command(self: Action) []const u8 {
        return switch (self) {
            .@"app.model.cycleForward" => "/cycle-model",
            .@"app.model.cycleBackward" => "/cycle-model previous",
            .@"app.model.select" => "/model",
            .@"app.thinking.cycle" => "/thinking next",
            .@"app.tools.expand" => "/tool-output",
            .@"app.message.copy" => "/copy",
            .@"app.session.tree" => "/tree",
            .@"app.session.new" => "/new",
            .@"app.session.resume" => "/resume",
            .@"app.session.fork" => "/fork",
            .@"pi.settings" => "/settings",
            .@"pi.sessionInfo" => "/session",
            .@"pi.reload" => "/reload",
            .@"pi.help" => "/help",
        };
    }
};

/// Editor actions are not macros. The optional copy gesture cannot replace
/// physical cancel, EOF or submit; it is scoped to a selected visible draft.
pub const Edit = enum {
    @"tui.editor.cursorUp",
    @"tui.editor.cursorDown",
    @"tui.editor.historyPrevious",
    @"tui.editor.historyNext",
    @"tui.editor.cursorLeft",
    @"tui.editor.cursorRight",
    @"tui.editor.cursorWordLeft",
    @"tui.editor.cursorWordRight",
    @"tui.editor.cursorLineStart",
    @"tui.editor.cursorLineEnd",
    @"tui.editor.jumpForward",
    @"tui.editor.jumpBackward",
    @"tui.editor.pageUp",
    @"tui.editor.pageDown",
    @"tui.editor.deleteCharBackward",
    @"tui.editor.deleteCharForward",
    @"tui.editor.deleteWordBackward",
    @"tui.editor.deleteWordForward",
    @"tui.editor.deleteToLineStart",
    @"tui.editor.deleteToLineEnd",
    @"tui.editor.yank",
    @"tui.editor.yankPop",
    @"tui.editor.undo",
    @"tui.input.newLine",
    @"tui.input.tab",
    @"tui.input.submit",
    @"tui.input.copy",
    @"app.clear",
    @"app.exit",
    @"app.message.followUp",
    @"app.message.dequeue",
    @"app.clipboard.pasteImage",
    @"app.suspend",
    @"app.editor.external",
};

const keys = std.meta.tags(Key);
const Map = [keys.len]?Action;
const defaults: Map = blk: {
    var values = [_]?Action{null} ** keys.len;
    values[@intFromEnum(Key.@"ctrl+p")] = .@"app.model.cycleForward";
    values[@intFromEnum(Key.@"alt+p")] = .@"app.model.cycleBackward";
    values[@intFromEnum(Key.@"ctrl+shift+p")] = .@"app.model.cycleBackward";
    values[@intFromEnum(Key.@"ctrl+l")] = .@"app.model.select";
    values[@intFromEnum(Key.@"shift+tab")] = .@"app.thinking.cycle";
    values[@intFromEnum(Key.@"ctrl+o")] = .@"app.tools.expand";
    values[@intFromEnum(Key.@"ctrl+r")] = .@"pi.reload";
    values[@intFromEnum(Key.f1)] = .@"pi.help";
    break :blk values;
};

/// These are scoped to the saved-session picker. Rename alone can open a
/// separate title field when the caller has an admitted native save target.
pub const ResumeAction = enum {
    @"app.session.toggleNamedFilter",
    @"app.session.togglePath",
    @"app.session.toggleSort",
    @"app.session.rename",

    pub fn label(self: ResumeAction) []const u8 {
        return switch (self) {
            .@"app.session.toggleNamedFilter" => "named",
            .@"app.session.togglePath" => "paths",
            .@"app.session.toggleSort" => "sort",
            .@"app.session.rename" => "rename",
        };
    }
};

const ResumeMap = [keys.len]?ResumeAction;
const resume_defaults: ResumeMap = blk: {
    var values = [_]?ResumeAction{null} ** keys.len;
    values[@intFromEnum(Key.@"ctrl+n")] = .@"app.session.toggleNamedFilter";
    values[@intFromEnum(Key.@"ctrl+p")] = .@"app.session.togglePath";
    values[@intFromEnum(Key.@"ctrl+s")] = .@"app.session.toggleSort";
    values[@intFromEnum(Key.@"ctrl+r")] = .@"app.session.rename";
    break :blk values;
};

pub const ResumeBindings = struct {
    values: ResumeMap = resume_defaults,

    pub fn get(self: ResumeBindings, key: Key) ?ResumeAction {
        return self.values[@intFromEnum(key)];
    }

    pub fn isDefault(self: ResumeBindings) bool {
        return std.meta.eql(self.values, resume_defaults);
    }
};

/// Tree-local actions never select a branch or submit a message.
/// Edit Label alone opens a separate literal metadata field.
pub const TreeAction = enum {
    @"app.tree.filter.default",
    @"app.tree.filter.noTools",
    @"app.tree.filter.userOnly",
    @"app.tree.filter.labeledOnly",
    @"app.tree.filter.all",
    @"app.tree.filter.cycleForward",
    @"app.tree.filter.cycleBackward",
    @"app.tree.toggleLabelTimestamp",
    @"app.tree.editLabel",
    @"app.tree.foldOrUp",
    @"app.tree.unfoldOrDown",

    pub fn label(self: TreeAction) []const u8 {
        return switch (self) {
            .@"app.tree.filter.default" => "default",
            .@"app.tree.filter.noTools" => "no-tools",
            .@"app.tree.filter.userOnly" => "users",
            .@"app.tree.filter.labeledOnly" => "labels",
            .@"app.tree.filter.all" => "all",
            .@"app.tree.filter.cycleForward" => "next",
            .@"app.tree.filter.cycleBackward" => "previous",
            .@"app.tree.toggleLabelTimestamp" => "label time",
            .@"app.tree.editLabel" => "edit label",
            .@"app.tree.foldOrUp" => "fold/up",
            .@"app.tree.unfoldOrDown" => "unfold/down",
        };
    }
};

const TreeMap = [keys.len]?TreeAction;
const tree_defaults: TreeMap = blk: {
    var values = [_]?TreeAction{null} ** keys.len;
    values[@intFromEnum(Key.@"ctrl+a")] = .@"app.tree.filter.all";
    values[@intFromEnum(Key.@"ctrl+t")] = .@"app.tree.filter.noTools";
    values[@intFromEnum(Key.@"ctrl+u")] = .@"app.tree.filter.userOnly";
    values[@intFromEnum(Key.@"ctrl+l")] = .@"app.tree.filter.labeledOnly";
    values[@intFromEnum(Key.@"ctrl+o")] = .@"app.tree.filter.cycleForward";
    values[@intFromEnum(Key.@"ctrl+shift+o")] = .@"app.tree.filter.cycleBackward";
    values[@intFromEnum(Key.@"shift+t")] = .@"app.tree.toggleLabelTimestamp";
    values[@intFromEnum(Key.@"shift+l")] = .@"app.tree.editLabel";
    values[@intFromEnum(Key.@"ctrl+left")] = .@"app.tree.foldOrUp";
    values[@intFromEnum(Key.@"alt+left")] = .@"app.tree.foldOrUp";
    values[@intFromEnum(Key.@"ctrl+right")] = .@"app.tree.unfoldOrDown";
    values[@intFromEnum(Key.@"alt+right")] = .@"app.tree.unfoldOrDown";
    values[@intFromEnum(Key.@"ctrl+d")] = .@"app.tree.filter.default";
    break :blk values;
};

pub const TreeBindings = struct {
    values: TreeMap = tree_defaults,

    pub fn get(self: TreeBindings, key: Key) ?TreeAction {
        return self.values[@intFromEnum(key)];
    }

    pub fn isDefault(self: TreeBindings) bool {
        return std.meta.eql(self.values, tree_defaults);
    }
};

/// View-local operations: these do not send a prompt, write settings or
/// broaden the registry. Ctrl+S and Enter retain explicit apply semantics.
pub const ModelScopeAction = enum {
    @"app.models.enableAll",
    @"app.models.clearAll",
    @"app.models.toggleProvider",
    @"app.models.reorderUp",
    @"app.models.reorderDown",

    pub fn label(self: ModelScopeAction) []const u8 {
        return switch (self) {
            .@"app.models.enableAll" => "enable matches",
            .@"app.models.clearAll" => "clear matches",
            .@"app.models.toggleProvider" => "provider",
            .@"app.models.reorderUp" => "reorder up",
            .@"app.models.reorderDown" => "reorder down",
        };
    }
};

const ModelScopeMap = [keys.len]?ModelScopeAction;
const scope_defaults: ModelScopeMap = blk: {
    var values = [_]?ModelScopeAction{null} ** keys.len;
    values[@intFromEnum(Key.@"ctrl+a")] = .@"app.models.enableAll";
    values[@intFromEnum(Key.@"ctrl+x")] = .@"app.models.clearAll";
    values[@intFromEnum(Key.@"ctrl+p")] = .@"app.models.toggleProvider";
    values[@intFromEnum(Key.@"alt+up")] = .@"app.models.reorderUp";
    values[@intFromEnum(Key.@"alt+down")] = .@"app.models.reorderDown";
    break :blk values;
};

pub const ModelScopeBindings = struct {
    values: ModelScopeMap = scope_defaults,

    pub fn get(self: ModelScopeBindings, key: Key) ?ModelScopeAction {
        return self.values[@intFromEnum(key)];
    }

    pub fn isDefault(self: ModelScopeBindings) bool {
        return std.meta.eql(self.values, scope_defaults);
    }

    /// An explicitly removed default is still consumed in the menu.
    pub fn ownsDefault(key: Key) bool {
        return scope_defaults[@intFromEnum(key)] != null;
    }
};

pub const StartupSave = enum {
    @"app.models.save",
    @"app.thinking.save",
};

pub const StartupSaveBindings = struct {
    model: [keys.len]bool = @splat(false),
    thinking: [keys.len]bool = @splat(false),

    pub fn enabled(self: *const StartupSaveBindings, action: StartupSave, key: Key) bool {
        return switch (action) {
            .@"app.models.save" => self.model[@intFromEnum(key)],
            .@"app.thinking.save" => self.thinking[@intFromEnum(key)],
        };
    }

    fn assign(self: *StartupSaveBindings, action: StartupSave, key: Key) !void {
        switch (key) {
            .@"ctrl+s", .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => {},
            else => return error.UnknownStartupSaveKey,
        }
        const entry = switch (action) {
            .@"app.models.save" => &self.model[@intFromEnum(key)],
            .@"app.thinking.save" => &self.thinking[@intFromEnum(key)],
        };
        if (entry.*) return error.DuplicateStartupSaveKey;
        entry.* = true;
    }
};

pub const PickerMove = enum {
    @"tui.select.up",
    @"tui.select.down",
    @"tui.select.pageUp",
    @"tui.select.pageDown",
    @"tui.select.confirm",
    @"tui.select.cancel",
};

const PickerMoveMap = [keys.len]?PickerMove;
const picker_move_defaults: PickerMoveMap = blk: {
    var values = [_]?PickerMove{null} ** keys.len;
    values[@intFromEnum(Key.up)] = .@"tui.select.up";
    values[@intFromEnum(Key.down)] = .@"tui.select.down";
    values[@intFromEnum(Key.pageUp)] = .@"tui.select.pageUp";
    values[@intFromEnum(Key.pageDown)] = .@"tui.select.pageDown";
    break :blk values;
};

pub const PickerMoveBindings = struct {
    values: PickerMoveMap = picker_move_defaults,

    pub fn get(self: PickerMoveBindings, key: Key) ?PickerMove {
        return self.values[@intFromEnum(key)];
    }

    pub fn isDefault(self: PickerMoveBindings) bool {
        return std.meta.eql(self.values, picker_move_defaults);
    }
};

/// Navigation aliases used only by the active transcript excerpt browser.
pub const TranscriptMotion = enum {
    @"tui.altScreen.pageUp",
    @"tui.altScreen.pageDown",
    @"tui.altScreen.halfPageUp",
    @"tui.altScreen.halfPageDown",
    @"tui.altScreen.lineUp",
    @"tui.altScreen.lineDown",
    @"tui.altScreen.top",
    @"tui.altScreen.bottom",
    @"tui.altScreen.previousPrompt",
    @"tui.altScreen.nextPrompt",
    @"tui.altScreen.search",
    @"tui.altScreen.searchNext",
    @"tui.altScreen.searchPrevious",
    @"tui.altScreen.searchClose",
};

const TranscriptMap = [keys.len]?TranscriptMotion;
const transcript_defaults: TranscriptMap = blk: {
    var values: TranscriptMap = @splat(null);
    const search_key: Key = if (@import("builtin").os.tag == .windows) .@"ctrl+f" else .@"ctrl+shift+f";
    values[@intFromEnum(search_key)] = .@"tui.altScreen.search";
    values[@intFromEnum(Key.pageUp)] = .@"tui.altScreen.pageUp";
    values[@intFromEnum(Key.pageDown)] = .@"tui.altScreen.pageDown";
    values[@intFromEnum(Key.@"ctrl+up")] = .@"tui.altScreen.previousPrompt";
    values[@intFromEnum(Key.@"ctrl+down")] = .@"tui.altScreen.nextPrompt";
    if (@import("builtin").os.tag != .windows) {
        values[@intFromEnum(Key.@"ctrl+shift+up")] = .@"tui.altScreen.previousPrompt";
        values[@intFromEnum(Key.@"ctrl+shift+down")] = .@"tui.altScreen.nextPrompt";
    }
    values[@intFromEnum(Key.@"ctrl+home")] = .@"tui.altScreen.top";
    values[@intFromEnum(Key.@"ctrl+end")] = .@"tui.altScreen.bottom";
    values[@intFromEnum(Key.@"ctrl+g")] = .@"tui.altScreen.searchNext";
    values[@intFromEnum(Key.@"ctrl+shift+g")] = .@"tui.altScreen.searchPrevious";
    values[@intFromEnum(Key.@"shift+enter")] = .@"tui.altScreen.searchPrevious";
    break :blk values;
};

pub const TranscriptBindings = struct {
    values: TranscriptMap = transcript_defaults,

    pub fn get(self: TranscriptBindings, key: Key) ?TranscriptMotion {
        return self.values[@intFromEnum(key)];
    }

    pub fn ownsDefault(key: Key) bool {
        return transcript_defaults[@intFromEnum(key)] != null;
    }
};

/// Optional foreground-only cancellation aliases. Raw Ctrl+C is reserved
/// and always remains available; this map is not an editor or picker action.
pub const InterruptBindings = struct {
    const escape_sequences = [_][]const u8{ "\x1b[27u", "\x1b[27;1u", "\x1b[27;1:1u", "\x1b[27;1:2u" };
    pub const max_sequence_bytes = "\x1b[27;1:2u".len;

    functions: [11]bool = @splat(false),
    explicit_escape: bool = false,

    fn assign(self: *InterruptBindings, key: Key) !void {
        if (key == .escape) {
            if (self.explicit_escape) return error.DuplicateInterruptKey;
            self.explicit_escape = true;
            return;
        }
        const raw = @intFromEnum(key);
        if (raw < @intFromEnum(Key.f2) or raw > @intFromEnum(Key.f12)) return error.UnknownInterruptKey;
        const entry = &self.functions[raw - @intFromEnum(Key.f2)];
        if (entry.*) return error.DuplicateInterruptKey;
        entry.* = true;
    }

    pub fn accepts(self: InterruptBindings, number: u8) bool {
        return number >= 2 and number <= 12 and self.functions[number - 2];
    }

    /// Only a complete event at the front of the unread input can interrupt.
    /// Partial sequences, a bracketed-paste start and typed text stay intact.
    pub fn prefix(self: InterruptBindings, bytes: []const u8) ?usize {
        if (bytes.len != 0 and bytes[0] == 3) return 1;
        // Bare ESC is ambiguous with Alt, mouse, paste and function-key
        // prefixes. This opt-in recognizes complete enhanced Escape events.
        if (self.explicit_escape) {
            for (escape_sequences) |event| {
                if (std.mem.startsWith(u8, bytes, event)) return event.len;
            }
        }
        const sequences = [_]struct { u8, []const u8 }{
            .{ 2, "\x1bOQ" },    .{ 3, "\x1bOR" },    .{ 4, "\x1bOS" },
            .{ 2, "\x1b[12~" },  .{ 3, "\x1b[13~" },  .{ 4, "\x1b[14~" },
            .{ 5, "\x1b[15~" },  .{ 6, "\x1b[17~" },  .{ 7, "\x1b[18~" },
            .{ 8, "\x1b[19~" },  .{ 9, "\x1b[20~" },  .{ 10, "\x1b[21~" },
            .{ 11, "\x1b[23~" }, .{ 12, "\x1b[24~" },
        };
        for (sequences) |event| {
            if (self.accepts(event[0]) and std.mem.startsWith(u8, bytes, event[1])) return event[1].len;
        }
        return null;
    }
};

/// The implicit keymap belongs only to the selected user profile.
pub const Source = union(enum) {
    none,
    explicit: []const u8,
    profile: []const u8,

    pub fn choose(a: Allocator, explicit: ?[]const u8, agent_dir: ?[]const u8, fullscreen: bool) !Source {
        if (explicit) |path| return .{ .explicit = path };
        if (!fullscreen) return .none;
        const dir = agent_dir orelse return .none;
        return .{ .profile = try std.fs.path.join(a, &.{ dir, "keybindings.json" }) };
    }

    pub fn load(self: Source, gpa: Allocator, io: Io) !Bindings {
        return switch (self) {
            .none => .{},
            .explicit => |path| Bindings.readFile(gpa, io, path, false),
            .profile => |path| Bindings.readFile(gpa, io, path, true),
        };
    }
};

pub const Bindings = struct {
    bindings: Map = defaults,
    editing: [keys.len]?Edit = @splat(null),
    stable_editor_profile: bool = false,
    explicit_editor_actions: [std.meta.tags(Edit).len]bool = @splat(false),
    resume_keys: ResumeBindings = .{},
    tree_keys: TreeBindings = .{},
    scope_keys: ModelScopeBindings = .{},
    startup_saves: StartupSaveBindings = .{},
    interrupts: InterruptBindings = .{},
    picker_moves: PickerMoveBindings = .{},
    transcript_moves: TranscriptBindings = .{},

    pub fn gesture(self: *const Bindings, key: Key) ?Edit {
        return self.editing[@intFromEnum(key)];
    }

    /// Old native keymaps add aliases; Pi's local schema marker opts into
    /// replacing defaults of explicitly listed, non-reserved editing actions.
    pub fn replaces(self: *const Bindings, action: Edit) bool {
        return self.stable_editor_profile and self.explicit_editor_actions[@intFromEnum(action)];
    }

    pub fn stableDefault(self: *const Bindings, key: Key) ?Edit {
        if (!self.stable_editor_profile) return null;
        return key.nativeEdit() orelse switch (key) {
            .@"ctrl+z" => if (@import("builtin").os.tag == .windows) .@"tui.editor.undo" else null,
            else => null,
        };
    }

    pub fn opensExternalEditor(self: *const Bindings, key: Key) bool {
        if (self.gesture(key)) |bound| return bound == .@"app.editor.external";
        return key == .@"ctrl+g" and self.lookup(key) == null and
            !self.explicit_editor_actions[@intFromEnum(Edit.@"app.editor.external")];
    }

    pub fn suspends(self: *const Bindings, key: Key) bool {
        if (self.gesture(key)) |bound| return bound == .@"app.suspend";
        if (self.lookup(key) != null or self.explicit_editor_actions[@intFromEnum(Edit.@"app.suspend")]) return false;
        return key == .@"ctrl+z" and switch (@import("builtin").os.tag) {
            .linux, .macos, .freebsd, .openbsd, .netbsd => true,
            else => false,
        };
    }

    pub fn copiesMessage(self: *const Bindings, key: Key) bool {
        return self.bindings[@intFromEnum(key)] == .@"app.message.copy";
    }

    pub fn lookup(self: *const Bindings, key: Key) ?[]const u8 {
        const action = self.bindings[@intFromEnum(key)] orelse return null;
        return action.command();
    }

    fn describeView(out: *Io.Writer, heading: []const u8, map: anytype) Io.Writer.Error!void {
        var opened = false;
        for (keys) |key| {
            const action = map.get(key) orelse continue;
            if (!opened) {
                try out.print("\n  {s}:", .{heading});
                opened = true;
            }
            try out.print("\n    {s} -> {s}", .{ @tagName(key), @tagName(action) });
        }
    }

    pub fn describe(self: *const Bindings, a: Allocator) ![]u8 {
        var result: Io.Writer.Allocating = .init(a);
        defer result.deinit();
        try result.writer.writeAll("  Empty input:");
        for (keys) |key| {
            const command = self.lookup(key) orelse continue;
            try result.writer.print("\n    {s} -> {s}", .{ @tagName(key), command });
        }
        var first = true;
        for (keys) |key| {
            const action = self.gesture(key) orelse fallback: {
                if (self.suspends(key)) break :fallback .@"app.suspend";
                const physical = self.stableDefault(key) orelse continue;
                if (self.replaces(physical)) continue;
                break :fallback physical;
            };
            if (first) try result.writer.writeAll("\n  Editor shortcuts:");
            first = false;
            try result.writer.print("\n    {s} -> {s}", .{ @tagName(key), @tagName(action) });
        }
        if (self.stable_editor_profile) {
            try result.writer.writeAll("\n  Transcript shortcuts:");
            for (keys) |key| {
                const action = self.transcript_moves.get(key) orelse continue;
                try result.writer.print("\n    {s} -> {s}", .{ @tagName(key), @tagName(action) });
            }
        }
        try describeView(&result.writer, "List picker movement and extra confirm/cancel keys", self.picker_moves);
        try describeView(&result.writer, "Resume picker view", self.resume_keys);
        try describeView(&result.writer, "Session tree view", self.tree_keys);
        try describeView(&result.writer, "Scoped model picker view", self.scope_keys);
        var save_heading = false;
        for (std.meta.tags(StartupSave)) |action| {
            for (keys) |key| {
                if (!self.startup_saves.enabled(action, key)) continue;
                if (!save_heading) {
                    try result.writer.writeAll("\n  Profile-save shortcuts (confirmation still required):");
                    save_heading = true;
                }
                try result.writer.print("\n    {s} -> {s}", .{ @tagName(key), @tagName(action) });
            }
        }
        var interrupt_heading = self.interrupts.explicit_escape;
        if (interrupt_heading) {
            try result.writer.writeAll("\n  Waiting on a model request (Ctrl+C still works):");
            try result.writer.writeAll("\n    escape -> app.interrupt (complete enhanced key event)");
        }
        for (2..13) |number| {
            if (!self.interrupts.accepts(@intCast(number))) continue;
            if (!interrupt_heading) {
                try result.writer.writeAll("\n  Waiting on a model request (Ctrl+C still works):");
                interrupt_heading = true;
            }
            try result.writer.print("\n    f{d} -> app.interrupt", .{number});
        }
        return result.toOwnedSlice();
    }

    pub fn load(gpa: Allocator, io: Io, path: ?[]const u8) !Bindings {
        return readFile(gpa, io, path orelse return .{}, false);
    }

    fn readFile(gpa: Allocator, io: Io, path: []const u8, profile: bool) !Bindings {
        const max_bytes = 32 * 1024;
        const dir = Io.Dir.cwd();
        const named = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => if (profile) return .{} else return err,
            else => return err,
        };
        if (named.kind != .file or named.size > max_bytes) return error.InvalidKeybindings;
        const handle = try dir.openFile(io, path, .{ .mode = .read_only, .allow_directory = false, .follow_symlinks = false });
        // Match the existing native no-follow file reader on Zig 0.16.
        const target = @import("builtin");
        const zig_ver = target.zig_version;
        const file = if (comptime target.os.tag == .windows and zig_ver.major == 0 and zig_ver.minor == 16 and zig_ver.patch == 0) mode: {
            var adjusted = handle;
            adjusted.flags.nonblocking = true;
            break :mode adjusted;
        } else handle;
        defer file.close(io);
        const opened = try file.stat(io);
        if (opened.kind != .file or opened.inode != named.inode or opened.size != named.size) return error.InvalidKeybindings;
        var store = std.heap.ArenaAllocator.init(gpa);
        defer store.deinit();
        const a = store.allocator();
        var bytes: std.ArrayList(u8) = .empty;
        var buffer: [4096]u8 = undefined;
        var reader: Io.File.Reader = .init(file, io, &buffer);
        while (true) {
            const b = reader.interface.takeByte() catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (bytes.items.len == max_bytes) return error.InvalidKeybindings;
            try bytes.append(a, b);
        }
        const latest = try dir.statFile(io, path, .{ .follow_symlinks = false });
        if (latest.kind != .file or latest.inode != opened.inode or latest.size != opened.size or latest.size != bytes.items.len)
            return error.InvalidKeybindings;
        var result = try parse(a, bytes.items);
        if (profile) result.stable_editor_profile = true;
        return result;
    }

    pub fn parse(a: Allocator, bytes: []const u8) !Bindings {
        if (bytes.len > 32 * 1024) return error.InvalidKeybindings;
        try @import("../ai/wire.zig").checkJson(a, bytes);
        const root = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
        if (root != .object) return error.InvalidKeybindings;
        var selections = [_]?Action{null} ** keys.len;
        var resume_selections = [_]?ResumeAction{null} ** keys.len;
        var tree_selections = [_]?TreeAction{null} ** keys.len;
        var scope_selections = [_]?ModelScopeAction{null} ** keys.len;
        var picker_assignments = [_]?PickerMove{null} ** keys.len;
        var transcript_assignments: TranscriptMap = @splat(null);
        var result: Bindings = .{};
        var it = root.object.iterator();
        while (it.next()) |field| {
            if (std.mem.eql(u8, field.key_ptr.*, "$schema")) {
                const schema = field.value_ptr.*;
                if (schema != .string or !std.mem.eql(u8, schema.string, "https://pi.dev/schemas/keybindings.schema.json"))
                    return error.InvalidKeybindingsSchema;
                // A format marker only. No schema is downloaded or evaluated.
                result.stable_editor_profile = true;
                continue;
            }
            const action = std.meta.stringToEnum(Action, field.key_ptr.*);
            const edit = std.meta.stringToEnum(Edit, field.key_ptr.*);
            const resume_action = std.meta.stringToEnum(ResumeAction, field.key_ptr.*);
            const tree_action = std.meta.stringToEnum(TreeAction, field.key_ptr.*);
            const scope_action = std.meta.stringToEnum(ModelScopeAction, field.key_ptr.*);
            const startup_save = std.meta.stringToEnum(StartupSave, field.key_ptr.*);
            const interrupt_action = std.mem.eql(u8, field.key_ptr.*, "app.interrupt");
            const picker_move = std.meta.stringToEnum(PickerMove, field.key_ptr.*);
            const transcript = std.meta.stringToEnum(TranscriptMotion, field.key_ptr.*);
            if (action == null and edit == null and resume_action == null and tree_action == null and scope_action == null and
                startup_save == null and !interrupt_action and picker_move == null and transcript == null) return error.UnknownEditorAction;
            if (transcript) |motion| {
                for (&result.transcript_moves.values) |*entry| {
                    if (entry.* == motion) entry.* = null;
                }
            }
            if (picker_move) |movement| {
                for (&result.picker_moves.values) |*entry| {
                    if (entry.* == movement) entry.* = null;
                }
            }
            if (scope_action) |scope_mapping| {
                for (&result.scope_keys.values) |*entry| {
                    if (entry.* == scope_mapping) entry.* = null;
                }
            }
            if (tree_action) |filter| {
                for (&result.tree_keys.values) |*entry| {
                    if (entry.* == filter) entry.* = null;
                }
            }
            if (resume_action) |toggle| {
                for (&result.resume_keys.values) |*entry| {
                    if (entry.* == toggle) entry.* = null;
                }
            }
            // Custom assignments override defaults independently of JSON
            // field order. An empty array unbinds the action.
            if (action) |command| {
                for (&result.bindings) |*entry| {
                    if (entry.* == command) entry.* = null;
                }
            }
            if (edit) |edit_action| result.explicit_editor_actions[@intFromEnum(edit_action)] = true;
            const value = field.value_ptr;
            const list: []const std.json.Value = switch (value.*) {
                .string => value[0..1],
                .array => |items| items.items,
                else => return error.InvalidKeybindings,
            };
            // The tree-only Ctrl+D identity does not enlarge a binding list.
            if (list.len > keys.len - 1) return error.InvalidKeybindings;
            for (list) |item| {
                if (item != .string) return error.InvalidKeybindings;
                const key = if (tree_action == .@"app.tree.filter.default" and std.mem.eql(u8, item.string, "ctrl+d"))
                    Key.@"ctrl+d"
                else
                    try Key.parse(item.string);
                const index = @intFromEnum(key);
                if (action == .@"app.message.copy") switch (key) {
                    .@"ctrl+x", .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => {},
                    else => return error.UnknownMessageCopyKey,
                };
                if (startup_save) |binding| {
                    try result.startup_saves.assign(binding, key);
                    continue;
                }
                if (interrupt_action) {
                    try result.interrupts.assign(key);
                    continue;
                }
                if (resume_action) |toggle| {
                    // Retain confirmation, cancel/EOF, navigation and the
                    // native Ctrl+T thread view outside configurable bindings.
                    switch (key) {
                        .@"ctrl+r" => if (toggle != .@"app.session.rename") return error.UnknownResumeKey,
                        .@"ctrl+n", .@"ctrl+p", .@"ctrl+s", .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => {},
                        else => return error.UnknownResumeKey,
                    }
                    if (resume_selections[index] != null) return error.DuplicateResumeKey;
                    resume_selections[index] = toggle;
                    continue;
                }
                if (tree_action) |filter| {
                    if (filter == .@"app.tree.editLabel") {
                        // Plain text and base Ctrl input retain their existing uses.
                        switch (key) {
                            .@"shift+l", .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => {},
                            else => return error.UnknownTreeFilterKey,
                        }
                    } else {
                        switch (key) {
                            .@"ctrl+d" => if (filter != .@"app.tree.filter.default") return error.UnknownTreeFilterKey,
                            .@"ctrl+u" => if (filter != .@"app.tree.filter.userOnly") return error.UnknownTreeFilterKey,
                            .@"shift+t" => if (filter != .@"app.tree.toggleLabelTimestamp") return error.UnknownTreeFilterKey,
                            .@"ctrl+left", .@"ctrl+right", .@"alt+left", .@"alt+right" => {
                                if (filter != .@"app.tree.foldOrUp" and filter != .@"app.tree.unfoldOrDown") return error.UnknownTreeFilterKey;
                            },
                            .@"ctrl+a",
                            .@"ctrl+l",
                            .@"ctrl+o",
                            .@"ctrl+t",
                            .@"ctrl+shift+o",
                            .f1,
                            .f2,
                            .f3,
                            .f4,
                            .f5,
                            .f6,
                            .f7,
                            .f8,
                            .f9,
                            .f10,
                            .f11,
                            .f12,
                            => {},
                            else => return error.UnknownTreeFilterKey,
                        }
                    }
                    if (tree_selections[index] != null) return error.DuplicateTreeFilterKey;
                    tree_selections[index] = filter;
                    continue;
                }
                if (scope_action) |scope_mapping| {
                    switch (key) {
                        .@"ctrl+a", .@"ctrl+x", .@"ctrl+p", .@"alt+up", .@"alt+down", .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => {},
                        else => return error.UnknownModelScopeKey,
                    }
                    if (scope_selections[index] != null) return error.DuplicateModelScopeKey;
                    scope_selections[index] = scope_mapping;
                    continue;
                }
                if (transcript) |movement| {
                    switch (key) {
                        .@"ctrl+f", .@"ctrl+shift+f" => if (movement != .@"tui.altScreen.search") return error.UnknownTranscriptMotionKey,
                        .pageUp,
                        .pageDown,
                        .@"ctrl+up",
                        .@"ctrl+down",
                        .@"ctrl+shift+up",
                        .@"ctrl+shift+down",
                        .@"ctrl+home",
                        .@"ctrl+end",
                        .@"ctrl+g",
                        .@"ctrl+shift+g",
                        .@"shift+enter",
                        => if (movement == .@"tui.altScreen.search") return error.UnknownTranscriptMotionKey,
                        .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => {},
                        else => return error.UnknownTranscriptMotionKey,
                    }
                    if (transcript_assignments[index] != null) return error.DuplicateTranscriptMotionKey;
                    transcript_assignments[index] = movement;
                    continue;
                }
                if (picker_move) |movement| {
                    if (movement == .@"tui.select.confirm" or movement == .@"tui.select.cancel") {
                        // Add only explicit function-key choices. The reserved
                        // raw Enter and Ctrl+C/EOF paths are not rebound.
                        switch (key) {
                            .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => {},
                            else => return error.UnknownPickerMovementKey,
                        }
                    }
                    switch (key) {
                        .up, .down, .pageUp, .pageDown, .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => {},
                        else => return error.UnknownPickerMovementKey,
                    }
                    if (picker_assignments[index] != null) return error.DuplicatePickerMovementKey;
                    picker_assignments[index] = movement;
                    continue;
                }
                if (edit) |edit_action| {
                    if (edit_action == .@"app.editor.external") {
                        switch (key) {
                            .@"ctrl+g", .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => {},
                            else => return error.UnknownEditorKey,
                        }
                    } else if (edit_action == .@"app.suspend") {
                        switch (key) {
                            .@"ctrl+z", .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => {},
                            else => return error.UnknownEditorKey,
                        }
                    } else if (isScopedComposerGesture(edit_action)) {
                        switch (key) {
                            .@"alt+enter", .@"ctrl+q" => if (edit_action != .@"app.message.followUp") return error.UnknownEditorKey,
                            .@"alt+up", .@"alt+q" => if (edit_action != .@"app.message.dequeue") return error.UnknownEditorKey,
                            .@"alt+v" => if (edit_action != .@"app.clipboard.pasteImage") return error.UnknownEditorKey,
                            .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => {},
                            else => return error.UnknownEditorKey,
                        }
                    } else if (!key.canActInEditor()) return error.UnknownEditorKey;
                } else if (!key.isAppShortcut()) return error.UnknownEditorKey;
                if (selections[index] != null or result.editing[index] != null) return error.DuplicateEditorKey;
                selections[index] = action;
                result.editing[index] = edit;
            }
        }
        for (selections, result.editing, &result.bindings) |override, edit, *dest| {
            if (edit != null) dest.* = null;
            if (override) |action| dest.* = action;
        }
        for (resume_selections, &result.resume_keys.values) |toggle, *dest| {
            if (toggle) |item| dest.* = item;
        }
        for (tree_selections, &result.tree_keys.values) |filter, *dest| {
            if (filter) |item| dest.* = item;
        }
        for (scope_selections, &result.scope_keys.values) |action, *dest| {
            if (action) |item| dest.* = item;
        }
        for (keys, picker_assignments, scope_selections) |key, movement, scope| {
            const model_save = result.startup_saves.enabled(.@"app.models.save", key);
            const thinking_save = result.startup_saves.enabled(.@"app.thinking.save", key);
            if ((movement != null and (model_save or thinking_save)) or (scope != null and model_save))
                return error.ConflictingStartupSaveKey;
        }
        for (keys, picker_assignments, tree_selections) |key, movement, tree_action| {
            if (result.copiesMessage(key) and (movement != null or tree_action != null)) return error.ConflictingMessageCopyKey;
        }
        for (picker_assignments, &result.picker_moves.values) |movement, *dest| {
            if (movement) |item| dest.* = item;
        }
        for (transcript_assignments, &result.transcript_moves.values) |movement, *dest| {
            if (movement) |item| dest.* = item;
        }
        return result;
    }
};

test "saved rename binding replaces or disables only the picker gesture" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stock: Bindings = .{};
    try t.expectEqual(ResumeAction.@"app.session.rename", stock.resume_keys.get(.@"ctrl+r").?);
    try t.expectEqualStrings("/reload", stock.lookup(.@"ctrl+r").?);
    const remapped = try Bindings.parse(a, "{\"app.session.rename\":[\"f5\",\"f6\"]}");
    try t.expect(remapped.resume_keys.get(.@"ctrl+r") == null);
    try t.expectEqual(ResumeAction.@"app.session.rename", remapped.resume_keys.get(.f5).?);
    try t.expectEqual(ResumeAction.@"app.session.rename", remapped.resume_keys.get(.f6).?);
    try t.expectEqualStrings("/reload", remapped.lookup(.@"ctrl+r").?);
    const disabled = try Bindings.parse(a, "{\"app.session.rename\":[]}");
    try t.expect(disabled.resume_keys.get(.@"ctrl+r") == null);
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a, "{\"app.session.rename\":\"ctrl+c\"}"));
    try t.expectError(error.UnknownResumeKey, Bindings.parse(a, "{\"app.session.rename\":\"ctrl+t\"}"));
    try t.expectError(error.DuplicateResumeKey, Bindings.parse(a, "{\"app.session.rename\":\"f5\",\"app.session.toggleSort\":\"f5\"}"));
}

test "external editor alias is distinct from cancel, submission and empty-input commands" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const original: Bindings = .{};
    try t.expect(original.opensExternalEditor(.@"ctrl+g"));
    const alias = try Bindings.parse(a, "{\"app.editor.external\":\"f9\"}");
    try t.expect(alias.opensExternalEditor(.f9) and !alias.opensExternalEditor(.@"ctrl+g"));
    try t.expect(alias.lookup(.f9) == null);
    const removed = try Bindings.parse(a, "{\"app.editor.external\":[]}");
    try t.expect(!removed.opensExternalEditor(.@"ctrl+g"));
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a, "{\"app.editor.external\":\"ctrl+c\"}"));
    try t.expectError(error.DuplicateEditorKey, Bindings.parse(a, "{\"app.editor.external\":\"f9\",\"app.suspend\":\"f9\"}"));
}

test "foreground suspend honours exact remap, unbinding and normal editor conflicts" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const native: Bindings = .{};
    try t.expect(!native.suspends(.f8));
    if (@import("builtin").os.tag == .windows) try t.expect(!native.suspends(.@"ctrl+z"));
    const alias = try Bindings.parse(a, "{\"app.suspend\":\"f8\"}");
    try t.expect(alias.suspends(.f8));
    try t.expect(!alias.suspends(.@"ctrl+z"));
    const removed = try Bindings.parse(a, "{\"app.suspend\":[]}");
    try t.expect(!removed.suspends(.@"ctrl+z"));
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a, "{\"app.suspend\":\"ctrl+p\"}"));
    try t.expectError(error.DuplicateEditorKey, Bindings.parse(a, "{\"app.suspend\":\"f8\",\"tui.input.copy\":\"f8\"}"));
}

test "tree label shortcut is isolated to encoded Shift+L or function keys" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const default: TreeBindings = .{};
    try t.expectEqual(TreeAction.@"app.tree.editLabel", default.get(Key.sequence("108;2u").?).?);
    try t.expectEqual(TreeAction.@"app.tree.editLabel", default.get(Key.sequence("76;2u").?).?);
    try t.expect(Key.sequence("108;2:3u") == null);
    const custom = try Bindings.parse(a, "{\"app.tree.editLabel\":\"f2\",\"tui.select.up\":\"f2\",\"pi.help\":\"f2\"}");
    try t.expect(custom.tree_keys.get(.@"shift+l") == null);
    try t.expectEqual(TreeAction.@"app.tree.editLabel", custom.tree_keys.get(.f2).?);
    try t.expectEqual(PickerMove.@"tui.select.up", custom.picker_moves.get(.f2).?);
    try t.expectEqualStrings("/help", custom.lookup(.f2).?);
    const removed = try Bindings.parse(a, "{\"app.tree.editLabel\":[]}");
    try t.expect(removed.tree_keys.get(.@"shift+l") == null);
    try t.expectError(error.UnknownTreeFilterKey, Bindings.parse(a, "{\"app.tree.editLabel\":\"ctrl+a\"}"));
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a, "{\"pi.help\":\"shift+l\"}"));
}

test "message-copy bindings do not reassign raw cancel, selection or tree actions" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults_map: Bindings = .{};
    try t.expect(!defaults_map.copiesMessage(.@"ctrl+x"));
    const map = try Bindings.parse(a, "{\"app.message.copy\":[\"f6\",\"ctrl+x\"]}");
    try t.expect(map.copiesMessage(.f6));
    try t.expect(map.copiesMessage(.@"ctrl+x"));
    try t.expectEqualStrings("/copy", map.lookup(.f6).?);
    const disabled = try Bindings.parse(a, "{\"app.message.copy\":[]}");
    try t.expect(!disabled.copiesMessage(.f6));
    try t.expect(!disabled.copiesMessage(.@"ctrl+x"));
    try t.expect(disabled.lookup(.f6) == null);
    try t.expect(disabled.lookup(.@"ctrl+x") == null);
    try t.expectEqualDeep(defaults_map, disabled);
    try t.expectError(error.UnknownMessageCopyKey, Bindings.parse(a, "{\"app.message.copy\":\"ctrl+p\"}"));
    try t.expectError(error.ConflictingMessageCopyKey, Bindings.parse(a, "{\"app.message.copy\":\"f8\",\"tui.select.confirm\":\"f8\"}"));
    try t.expectError(error.ConflictingMessageCopyKey, Bindings.parse(a, "{\"app.tree.editLabel\":\"f8\",\"app.message.copy\":\"f8\"}"));
}

test "foreground interrupt aliases are explicit and never replace fixed control input" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults_map: Bindings = .{};
    try t.expect(defaults_map.interrupts.prefix("\x1b[18~") == null);
    const custom = try Bindings.parse(a, "{\"app.interrupt\":[\"f2\",\"f7\",\"f12\"],\"pi.help\":\"f7\"}");
    try t.expectEqualStrings("/help", custom.lookup(.f7).?);
    try t.expectEqual(@as(?usize, 1), custom.interrupts.prefix("\x03later"));
    try t.expectEqual(@as(?usize, 3), custom.interrupts.prefix("\x1bOQlater"));
    try t.expectEqual(@as(?usize, 5), custom.interrupts.prefix("\x1b[18~later"));
    try t.expectEqual(@as(?usize, 5), custom.interrupts.prefix("\x1b[24~"));
    for ([_][]const u8{ "", "\x1b", "\x1b[18", "\x1b[18;2~", "\x1b[19~", "draft\x1b[18~", "\x1b[200~\x1b[18~\x1b[201~" }) |bytes|
        try t.expect(custom.interrupts.prefix(bytes) == null);
    try t.expectError(error.DuplicateInterruptKey, Bindings.parse(a, "{\"app.interrupt\":[\"f2\",\"f2\"]}"));
    try t.expectError(error.UnknownInterruptKey, Bindings.parse(a, "{\"app.interrupt\":\"up\"}"));
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a, "{\"app.interrupt\":\"ctrl+c\"}"));
    const disabled = try Bindings.parse(a, "{\"app.interrupt\":[]}");
    try t.expectEqual(@as(?usize, 1), disabled.interrupts.prefix("\x03"));
    try t.expect(disabled.interrupts.prefix("\x1bOQ") == null);
}

test "startup save bindings are explicit, selector-local, distinct from confirm and cancel" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const default: StartupSaveBindings = .{};
    try t.expect(!default.enabled(.@"app.models.save", .@"ctrl+s"));
    const map = try Bindings.parse(a, "{\"app.models.save\":[\"ctrl+s\",\"f8\"],\"app.thinking.save\":\"f8\",\"pi.help\":\"f8\"}");
    try t.expect(map.startup_saves.enabled(.@"app.models.save", .@"ctrl+s"));
    try t.expect(!map.startup_saves.enabled(.@"app.thinking.save", .@"ctrl+s"));
    try t.expect(map.startup_saves.enabled(.@"app.thinking.save", .f8));
    try t.expectEqualStrings("/help", map.lookup(.f8).?);
    try t.expectError(error.ConflictingStartupSaveKey, Bindings.parse(a, "{\"app.models.save\":\"f8\",\"app.models.clearAll\":\"f8\"}"));
    try t.expectError(error.ConflictingStartupSaveKey, Bindings.parse(a, "{\"tui.select.confirm\":\"f7\",\"app.thinking.save\":\"f7\"}"));
    try t.expectError(error.DuplicateStartupSaveKey, Bindings.parse(a, "{\"app.models.save\":[\"f6\",\"f6\"]}"));
    try t.expectError(error.UnknownStartupSaveKey, Bindings.parse(a, "{\"app.models.save\":\"down\"}"));
}

test "picker confirmation and cancellation accept explicit alternate function keys" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const map = try Bindings.parse(a, "{\"tui.select.confirm\":\"f6\",\"tui.select.cancel\":[\"f7\",\"f8\"],\"pi.help\":\"f6\"}");
    try t.expectEqual(PickerMove.@"tui.select.confirm", map.picker_moves.get(.f6).?);
    try t.expectEqual(PickerMove.@"tui.select.cancel", map.picker_moves.get(.f7).?);
    try t.expectEqual(PickerMove.@"tui.select.cancel", map.picker_moves.get(.f8).?);
    try t.expectEqualStrings("/help", map.lookup(.f6).?);
    const unbound = try Bindings.parse(a, "{\"tui.select.confirm\":[],\"tui.select.cancel\":[]}");
    try t.expect(unbound.picker_moves.isDefault());
    try t.expectError(error.UnknownPickerMovementKey, Bindings.parse(a, "{\"tui.select.confirm\":\"up\"}"));
    try t.expectError(error.UnknownPickerMovementKey, Bindings.parse(a, "{\"tui.select.cancel\":\"pageDown\"}"));
    try t.expectError(error.DuplicatePickerMovementKey, Bindings.parse(a, "{\"tui.select.confirm\":\"f6\",\"tui.select.cancel\":\"f6\"}"));
}

test "generic picker movement keys stay local and preserve explicit commit controls" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const map = try Bindings.parse(a,
        \\{"tui.select.up":"f3","tui.select.down":[],"tui.select.pageUp":["f4","pageUp"],
        \\"app.tree.filter.userOnly":"f3","app.models.reorderUp":"f3","pi.help":"f3"}
    );
    try t.expectEqual(PickerMove.@"tui.select.up", map.picker_moves.get(.f3).?);
    try t.expectEqual(PickerMove.@"tui.select.pageUp", map.picker_moves.get(.f4).?);
    try t.expect(map.picker_moves.get(Key.sequence("A").?) == null);
    try t.expect(map.picker_moves.get(Key.sequence("B").?) == null);
    try t.expectEqual(PickerMove.@"tui.select.pageDown", map.picker_moves.get(Key.sequence("6~").?).?);
    try t.expectEqual(TreeAction.@"app.tree.filter.userOnly", map.tree_keys.get(.f3).?);
    try t.expectEqual(ModelScopeAction.@"app.models.reorderUp", map.scope_keys.get(.f3).?);
    try t.expectEqualStrings("/help", map.lookup(.f3).?);
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a,
        \\{"tui.select.pageDown":"ctrl+c"}
    ));
    try t.expectError(error.UnknownPickerMovementKey, Bindings.parse(a,
        \\{"tui.select.down":"ctrl+s"}
    ));
    try t.expectError(error.DuplicatePickerMovementKey, Bindings.parse(a,
        \\{"tui.select.up":"f3","tui.select.pageDown":"f3"}
    ));
}

test "scoped model bindings are local, replace defaults and cannot steal apply or cancel" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const map = try Bindings.parse(a,
        \\{"app.models.enableAll":"f6","app.models.clearAll":[],"app.models.reorderDown":"f8",
        \\"app.session.togglePath":"f6","pi.help":"f6"}
    );
    try t.expect(!map.scope_keys.isDefault());
    try t.expectEqual(ModelScopeAction.@"app.models.enableAll", map.scope_keys.get(.f6).?);
    try t.expectEqual(ModelScopeAction.@"app.models.reorderDown", map.scope_keys.get(.f8).?);
    try t.expect(map.scope_keys.get(.@"ctrl+a") == null and map.scope_keys.get(.@"ctrl+x") == null);
    try t.expect(ModelScopeBindings.ownsDefault(.@"ctrl+a"));
    try t.expectEqual(ModelScopeAction.@"app.models.reorderUp", map.scope_keys.get(Key.sequence("1;3A").?).?);
    try t.expectEqual(ResumeAction.@"app.session.togglePath", map.resume_keys.get(.f6).?);
    try t.expectEqualStrings("/help", map.lookup(.f6).?);
    try t.expectError(error.UnknownModelScopeKey, Bindings.parse(a,
        \\{"app.models.enableAll":"ctrl+s"}
    ));
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a,
        \\{"app.models.clearAll":"ctrl+c"}
    ));
    try t.expectError(error.DuplicateModelScopeKey, Bindings.parse(a,
        \\{"app.models.clearAll":"f6","app.models.enableAll":"f6"}
    ));
}

test "tree branch chords can be replaced without adding editor or filter aliases" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const standard_map: TreeBindings = .{};
    try t.expectEqual(TreeAction.@"app.tree.foldOrUp", standard_map.get(Key.sequence("1;5D").?).?);
    try t.expectEqual(TreeAction.@"app.tree.foldOrUp", standard_map.get(Key.sequence("1;3D").?).?);
    try t.expectEqual(TreeAction.@"app.tree.unfoldOrDown", standard_map.get(Key.sequence("1;5C").?).?);
    try t.expectEqual(TreeAction.@"app.tree.unfoldOrDown", standard_map.get(Key.sequence("1;3C").?).?);
    const changed = try Bindings.parse(a,
        \\{"app.tree.foldOrUp":["f7","alt+right"],"app.tree.unfoldOrDown":[],"pi.help":"f7"}
    );
    try t.expectEqual(TreeAction.@"app.tree.foldOrUp", changed.tree_keys.get(.f7).?);
    try t.expectEqual(TreeAction.@"app.tree.foldOrUp", changed.tree_keys.get(.@"alt+right").?);
    try t.expect(changed.tree_keys.get(.@"alt+left") == null and changed.tree_keys.get(.@"ctrl+left") == null);
    try t.expect(changed.tree_keys.get(.@"ctrl+right") == null);
    try t.expectEqualStrings("/help", changed.lookup(.f7).?);
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a,
        \\{"app.session.tree":"alt+left"}
    ));
    try t.expectError(error.UnknownTreeFilterKey, Bindings.parse(a,
        \\{"app.tree.filter.labeledOnly":"alt+left"}
    ));
    try t.expectError(error.DuplicateTreeFilterKey, Bindings.parse(a,
        \\{"app.tree.foldOrUp":"f7","app.tree.unfoldOrDown":"f7"}
    ));
}

test "tree filter keys replace only the bounded actions of the tree menu" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const map = try Bindings.parse(a,
        \\{"app.tree.filter.default":"f4","app.tree.filter.noTools":[],
        \\"app.tree.filter.cycleBackward":"shift+ctrl+o","app.session.togglePath":"f4","pi.help":"f4"}
    );
    try t.expect(!map.tree_keys.isDefault());
    try t.expectEqual(TreeAction.@"app.tree.filter.default", map.tree_keys.get(.f4).?);
    try t.expectEqual(TreeAction.@"app.tree.filter.cycleBackward", map.tree_keys.get(.@"ctrl+shift+o").?);
    try t.expect(map.tree_keys.get(.@"ctrl+t") == null);
    try t.expectEqual(ResumeAction.@"app.session.togglePath", map.resume_keys.get(.f4).?);
    try t.expectEqualStrings("/help", map.lookup(.f4).?);
    try t.expectEqual(Key.@"ctrl+shift+o", Key.sequence("111;6u").?);
    const explicit_default = try Bindings.parse(a,
        \\{"app.tree.filter.default":"ctrl+d"}
    );
    try t.expectEqual(TreeAction.@"app.tree.filter.default", explicit_default.tree_keys.get(.@"ctrl+d").?);
    try t.expectError(error.UnknownTreeFilterKey, Bindings.parse(a,
        \\{"app.tree.filter.default":"ctrl+u"}
    ));
    try t.expectError(error.DuplicateTreeFilterKey, Bindings.parse(a,
        \\{"app.tree.filter.default":"f4","app.tree.filter.all":"f4"}
    ));
}

test "resume shortcuts override defaults only in their own menu and preserve protected controls" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const map = try Bindings.parse(a,
        \\{"app.session.togglePath":["ctrl+n","f5"],"app.session.toggleNamedFilter":[],
        \\"app.session.toggleSort":"ctrl+p","tui.editor.undo":"f5","app.model.cycleForward":"ctrl+p"}
    );
    try t.expect(!map.resume_keys.isDefault());
    try t.expectEqual(ResumeAction.@"app.session.togglePath", map.resume_keys.get(.@"ctrl+n").?);
    try t.expectEqual(ResumeAction.@"app.session.togglePath", map.resume_keys.get(.f5).?);
    try t.expectEqual(ResumeAction.@"app.session.toggleSort", map.resume_keys.get(.@"ctrl+p").?);
    try t.expect(map.resume_keys.get(.@"ctrl+s") == null);
    try t.expectEqual(Edit.@"tui.editor.undo", map.gesture(.f5).?);
    try t.expectEqualStrings("/cycle-model", map.lookup(.@"ctrl+p").?);
    try t.expect((try Bindings.parse(a, "{}")).resume_keys.isDefault());
    try t.expectError(error.DuplicateResumeKey, Bindings.parse(a,
        \\{"app.session.togglePath":"f4","app.session.toggleSort":["f4"]}
    ));
    try t.expectError(error.UnknownResumeKey, Bindings.parse(a,
        \\{"app.session.toggleSort":"ctrl+t"}
    ));
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a,
        \\{"app.session.togglePath":"enter"}
    ));
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a,
        \\{"app.session.toggleNamedFilter":"ctrl+c"}
    ));
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a,
        \\{"pi.help":"ctrl+s"}
    ));
}

test "Ctrl+D is exclusively configurable as the native Default tree filter" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ctrl_d = Key.@"ctrl+d";
    const action = TreeAction.@"app.tree.filter.default";
    const stock = try Bindings.parse(a, "{}");
    try t.expectEqual(@as(?TreeAction, action), stock.tree_keys.get(ctrl_d));
    try t.expect(stock.lookup(ctrl_d) == null and stock.gesture(ctrl_d) == null);
    try t.expect(stock.resume_keys.get(ctrl_d) == null and stock.scope_keys.get(ctrl_d) == null);
    try t.expect(stock.picker_moves.get(ctrl_d) == null and stock.transcript_moves.get(ctrl_d) == null);
    try t.expect(Key.control(0x04) == null and Key.editorControl(0x04) == null);
    try t.expect(Key.editorSequence("100;5u", true) == null);

    const remapped = try Bindings.parse(a, "{\"app.tree.filter.default\":[\"f5\",\"f6\"]}");
    try t.expect(remapped.tree_keys.get(ctrl_d) == null);
    try t.expectEqual(@as(?TreeAction, action), remapped.tree_keys.get(.f5));
    try t.expectEqual(@as(?TreeAction, action), remapped.tree_keys.get(.f6));
    const disabled = try Bindings.parse(a, "{\"app.tree.filter.default\":[]}");
    try t.expect(disabled.tree_keys.get(ctrl_d) == null and disabled.tree_keys.get(.f5) == null);
    for ([_][]const u8{
        "{\"app.tree.filter.userOnly\":\"ctrl+d\"}",
        "{\"app.session.toggleSort\":\"ctrl+d\"}",
        "{\"app.models.enableAll\":\"ctrl+d\"}",
        "{\"tui.select.cancel\":\"ctrl+d\"}",
        "{\"tui.editor.cursorLeft\":\"ctrl+d\"}",
        "{\"pi.help\":\"ctrl+d\"}",
    }) |unsupported| try t.expectError(error.UnknownEditorKey, Bindings.parse(a, unsupported));
}

test "direct tree filter bindings replace defaults without changing User Only or other views" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ordinary = try Bindings.parse(a, "{}");
    try t.expectEqual(TreeAction.@"app.tree.filter.noTools", ordinary.tree_keys.get(.@"ctrl+t").?);
    try t.expectEqual(TreeAction.@"app.tree.filter.labeledOnly", ordinary.tree_keys.get(.@"ctrl+l").?);
    try t.expectEqual(TreeAction.@"app.tree.filter.userOnly", ordinary.tree_keys.get(.@"ctrl+u").?);

    const single = try Bindings.parse(a,
        \\{"app.tree.filter.noTools":"f2","app.tree.filter.labeledOnly":"f5"}
    );
    try t.expectEqual(TreeAction.@"app.tree.filter.noTools", single.tree_keys.get(.f2).?);
    try t.expectEqual(TreeAction.@"app.tree.filter.labeledOnly", single.tree_keys.get(.f5).?);
    try t.expect(single.tree_keys.get(.@"ctrl+t") == null);
    try t.expect(single.tree_keys.get(.@"ctrl+l") == null);

    const remapped = try Bindings.parse(a,
        \\{"app.tree.filter.noTools":["f2","f3"],"app.tree.filter.labeledOnly":["f5","f6"],"pi.help":"f2"}
    );
    try t.expectEqual(TreeAction.@"app.tree.filter.noTools", remapped.tree_keys.get(.f2).?);
    try t.expectEqual(TreeAction.@"app.tree.filter.noTools", remapped.tree_keys.get(.f3).?);
    try t.expectEqual(TreeAction.@"app.tree.filter.labeledOnly", remapped.tree_keys.get(.f5).?);
    try t.expectEqual(TreeAction.@"app.tree.filter.labeledOnly", remapped.tree_keys.get(.f6).?);
    try t.expect(remapped.tree_keys.get(.@"ctrl+t") == null);
    try t.expect(remapped.tree_keys.get(.@"ctrl+l") == null);
    try t.expectEqual(TreeAction.@"app.tree.filter.userOnly", remapped.tree_keys.get(.@"ctrl+u").?);
    try t.expectEqualStrings("/help", remapped.lookup(.f2).?);
    try t.expect(remapped.resume_keys.get(.f2) == null);

    const disabled = try Bindings.parse(a,
        \\{"app.tree.filter.noTools":[],"app.tree.filter.labeledOnly":[]}
    );
    try t.expect(disabled.tree_keys.get(.@"ctrl+t") == null);
    try t.expect(disabled.tree_keys.get(.@"ctrl+l") == null);
    try t.expectEqual(TreeAction.@"app.tree.filter.userOnly", disabled.tree_keys.get(.@"ctrl+u").?);
    try t.expectError(error.DuplicateTreeFilterKey, Bindings.parse(a,
        \\{"app.tree.filter.noTools":"f2","app.tree.filter.labeledOnly":"f2"}
    ));
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a,
        \\{"app.tree.filter.noTools":"ctrl+c"}
    ));
}

test "keymap editing changes only named non-executable actions and cannot mask cancel" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const corrected = try Bindings.parse(a,
        \\{"app.model.cycleForward":["f5","ctrl+l"],"app.model.select":"ctrl+p","pi.reload":[]}
    );
    try std.testing.expectEqualStrings("/model", corrected.lookup(.@"ctrl+p").?);
    try std.testing.expectEqualStrings("/cycle-model", corrected.lookup(.@"ctrl+l").?);
    try std.testing.expectEqualStrings("/cycle-model", corrected.lookup(.f5).?);
    try std.testing.expect(corrected.lookup(.@"ctrl+r") == null);
    try std.testing.expectError(error.UnknownEditorAction, Bindings.parse(a,
        \\{"/execute":"f4"}
    ));
    try std.testing.expectError(error.UnknownEditorKey, Bindings.parse(a,
        \\{"app.session.tree":"ctrl+c"}
    ));
    try std.testing.expectError(error.DuplicateEditorKey, Bindings.parse(a,
        \\{"pi.reload":"f2","app.model.select":["f2"]}
    ));
}

fn isScopedComposerGesture(action: Edit) bool {
    return switch (action) {
        .@"tui.input.tab",
        .@"tui.input.submit",
        .@"tui.input.copy",
        .@"app.clear",
        .@"app.exit",
        .@"app.message.followUp",
        .@"app.message.dequeue",
        .@"app.clipboard.pasteImage",
        .@"app.suspend",
        .@"app.editor.external",
        => true,
        else => false,
    };
}

test "draft copy is a distinct scoped gesture and cannot replace raw cancellation" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const map = try Bindings.parse(a, "{\"tui.input.copy\":\"f8\"}");
    try t.expectEqual(Edit.@"tui.input.copy", map.gesture(.f8).?);
    try t.expect(map.lookup(.f8) == null);
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a, "{\"tui.input.copy\":\"ctrl+c\"}"));
    try t.expectError(error.DuplicateEditorKey, Bindings.parse(a, "{\"tui.input.copy\":\"f8\",\"app.message.copy\":\"f8\"}"));
}

test "draft clear and empty editor exit aliases keep physical controls reserved" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const map = try Bindings.parse(a, "{\"app.clear\":\"f9\",\"app.exit\":\"f10\"}");
    try t.expectEqual(Edit.@"app.clear", map.gesture(.f9).?);
    try t.expectEqual(Edit.@"app.exit", map.gesture(.f10).?);
    try t.expect(map.lookup(.f9) == null and map.lookup(.f10) == null);
    try t.expectError(error.DuplicateEditorKey, Bindings.parse(a, "{\"app.clear\":\"f9\",\"app.exit\":\"f9\"}"));
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a, "{\"app.exit\":\"ctrl+c\"}"));
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a, "{\"app.clear\":\"ctrl+d\"}"));
}

test "transcript viewport defaults can be disabled or reassigned without becoming editor actions" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults_only = try Bindings.parse(a, "{}");
    try t.expectEqual(TranscriptMotion.@"tui.altScreen.top", defaults_only.transcript_moves.get(Key.editorSequence("1;5H", true).?).?);
    try t.expectEqual(TranscriptMotion.@"tui.altScreen.previousPrompt", defaults_only.transcript_moves.get(Key.editorSequence("1;5A", true).?).?);
    try t.expectEqual(TranscriptMotion.@"tui.altScreen.searchNext", defaults_only.transcript_moves.get(Key.editorControl(7).?).?);
    const changed = try Bindings.parse(a,
        \\{"tui.altScreen.pageUp":[],"tui.altScreen.top":"f2","tui.altScreen.searchNext":"ctrl+shift+g"}
    );
    try t.expect(changed.transcript_moves.get(.pageUp) == null);
    try t.expect(TranscriptBindings.ownsDefault(.pageUp));
    try t.expect(changed.transcript_moves.get(.@"ctrl+home") == null);
    try t.expect(changed.transcript_moves.get(.@"ctrl+g") == null);
    try t.expectEqual(TranscriptMotion.@"tui.altScreen.searchNext", changed.transcript_moves.get(.@"ctrl+shift+g").?);
    try t.expect(changed.lookup(.@"ctrl+shift+g") == null and changed.gesture(.@"ctrl+shift+g") == null);
    try t.expect(Key.editorSequence("103;6:3u", true) == null);
}

test "stable editor bindings distinguish physical defaults from named overrides" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\{"$schema":"https://pi.dev/schemas/keybindings.schema.json",
        \\"tui.editor.cursorLeft":[],"tui.editor.undo":["ctrl+z","alt+z"],
        \\"tui.editor.historyPrevious":"ctrl+pageUp","tui.editor.cursorWordRight":"alt+f",
        \\"tui.input.newLine":"alt+enter","tui.altScreen.search":"f2"}
    ;
    const map = try Bindings.parse(a, source);
    try t.expect(map.stable_editor_profile);
    try t.expect(map.replaces(.@"tui.editor.cursorLeft"));
    try t.expect(map.replaces(.@"tui.editor.undo"));
    try t.expect(!map.replaces(.@"tui.editor.cursorRight"));
    try t.expectEqual(Edit.@"tui.editor.cursorLeft", map.stableDefault(.left).?);
    try t.expectEqual(Edit.@"tui.editor.historyPrevious", map.gesture(.@"ctrl+pageUp").?);
    try t.expectEqual(Edit.@"tui.editor.cursorWordRight", map.gesture(.@"alt+f").?);
    try t.expectEqual(Edit.@"tui.input.newLine", map.gesture(.@"alt+enter").?);
    try t.expectEqual(TranscriptMotion.@"tui.altScreen.search", map.transcript_moves.get(.f2).?);
    try t.expect(map.transcript_moves.get(.@"ctrl+f") == null and map.transcript_moves.get(.@"ctrl+shift+f") == null);
    try t.expect(map.lookup(.@"ctrl+z") == null);
    const description = try map.describe(a);
    try t.expect(std.mem.indexOf(u8, description, "left -> tui.editor.cursorLeft") == null);
    try t.expect(std.mem.indexOf(u8, description, "right -> tui.editor.cursorRight") != null);
    try t.expect(std.mem.indexOf(u8, description, "f2 -> tui.altScreen.search") != null);
    try t.expect(!((try Bindings.parse(a, "{\"tui.editor.cursorLeft\":[]}")).replaces(.@"tui.editor.cursorLeft")));
    try t.expectError(error.InvalidKeybindingsSchema, Bindings.parse(a, "{\"$schema\":\"https://example.invalid/schema\"}"));
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a, "{\"app.session.new\":\"ctrl+w\"}"));
    try t.expectError(error.DuplicateEditorKey, Bindings.parse(a, "{\"tui.editor.undo\":\"ctrl+alt+]\",\"tui.editor.cursorLeft\":\"alt+ctrl+]\"}"));
    try t.expectError(error.DuplicateTranscriptMotionKey, Bindings.parse(a, "{\"tui.altScreen.search\":\"f2\",\"tui.altScreen.top\":\"f2\"}"));
    try t.expect(Key.editorControl(3) == null and Key.editorControl(4) == null);
    try t.expect(Key.editorControl('\n') == null and Key.editorControl('\r') == null and Key.editorControl('\t') == null);
    try t.expectEqual(Key.@"ctrl+j", Key.editorSequence("106;5:2u", true).?);
    try t.expectEqual(Key.@"ctrl+shift+f", Key.editorSequence("102;6:2u", true).?);
    try t.expect(Key.editorSequence("106;5:3u", true) == null and Key.editorSequence("106;5u", false) == null);
    try t.expect(Key.editorSequence("102;6:3u", true) == null and Key.editorSequence("200~", true) == null);
}

test "explicit Escape model interruption accepts only complete unmodified key reports" {
    const t = std.testing;
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const parsed = try Bindings.parse(a, "{\"app.interrupt\":[\"escape\",\"f7\"]}");
    const configured = parsed.interrupts;
    for (InterruptBindings.escape_sequences) |sequence| {
        try t.expectEqual(sequence.len, configured.prefix(sequence).?);
        const followed = try std.mem.concat(a, u8, &.{ sequence, "keep me" });
        try t.expectEqual(sequence.len, configured.prefix(followed).?);
        for (0..sequence.len) |end| try t.expect(configured.prefix(sequence[0..end]) == null);
        const off: InterruptBindings = .{};
        try t.expect(off.prefix(sequence) == null);
    }
    for ([_][]const u8{
        "\x1b",                  "\x1bq",             "\x1b[27;1:3u", "\x1b[27;2u", "\x1b[200~\x1b[27u\x1b[201~",
        "already typed\x1b[27u", "\x1b[27;1:3ulater",
    }) |untouched| try t.expect(configured.prefix(untouched) == null);
    try t.expectEqual(@as(usize, 5), configured.prefix("\x1b[18~").?);
    try t.expectEqual(@as(usize, 1), configured.prefix("\x03").?);
    try t.expectError(error.DuplicateInterruptKey, Bindings.parse(a, "{\"app.interrupt\":[\"escape\",\"escape\"]}"));
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a, "{\"app.exit\":\"escape\"}"));
}

test "explicit follow-up queue chords are distinct from raw Enter and cancellation" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bound = try Bindings.parse(a,
        \\{"app.message.followUp":["alt+enter","ctrl+q"],"app.message.dequeue":["alt+up","alt+q"]}
    );
    for ([_]Key{ .@"alt+enter", .@"ctrl+q" }) |key|
        try t.expectEqual(Edit.@"app.message.followUp", bound.gesture(key).?);
    for ([_]Key{ .@"alt+up", .@"alt+q" }) |key|
        try t.expectEqual(Edit.@"app.message.dequeue", bound.gesture(key).?);
    try t.expectEqual(Key.@"ctrl+q", Key.editorControl(0x11).?);
    try t.expectEqual(Key.@"ctrl+q", Key.editorSequence("113;5:1u", true).?);
    try t.expectEqual(Key.@"alt+q", Key.editorSequence("113;3u", true).?);
    try t.expect(Key.editorSequence("113;5:3u", true) == null);
    try t.expect(Key.editorControl(0x03) == null and Key.editorControl('\r') == null);
    try t.expectError(error.DuplicateEditorKey, Bindings.parse(a,
        \\{"app.message.followUp":"alt+enter","tui.input.newLine":"alt+enter"}
    ));
    for ([_][]const u8{
        "{\"app.message.followUp\":\"alt+up\"}",
        "{\"app.message.dequeue\":\"ctrl+q\"}",
        "{\"app.exit\":\"ctrl+q\"}",
        "{\"app.message.followUp\":\"ctrl+c\"}",
        "{\"app.message.followUp\":\"enter\"}",
    }) |bad| try t.expectError(error.UnknownEditorKey, Bindings.parse(a, bad));
}

test "editor keys are unambiguous and do not inherit empty-input commands" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (std.meta.tags(Edit)) |action| {
        // Tested separately with their narrower key vocabulary.
        if (isScopedComposerGesture(action)) continue;
        const json = try std.fmt.allocPrint(a, "{{\"{s}\":[\"ctrl+p\",\"f2\"]}}", .{@tagName(action)});
        const map = try Bindings.parse(a, json);
        try t.expect(map.lookup(.@"ctrl+p") == null and map.lookup(.f2) == null);
        try t.expectEqual(action, map.gesture(.@"ctrl+p").?);
        try t.expectEqual(action, map.gesture(.f2).?);
        try t.expectEqualStrings("/help", map.lookup(.f1).?);
    }
    for ([_][]const u8{
        \\{"pi.help":"f2","tui.editor.undo":"f2"}
        ,
        \\{"tui.editor.undo":"f2","pi.help":"f2"}
        ,
        \\{"tui.editor.undo":"shift+ctrl+p","tui.editor.cursorLeft":["ctrl+shift+p"]}
        ,
    }) |bad| try t.expectError(error.DuplicateEditorKey, Bindings.parse(a, bad));
    const clip = try Bindings.parse(a, "{\"tui.input.copy\":\"f2\"}");
    try t.expectEqual(Edit.@"tui.input.copy", clip.gesture(.f2).?);
    try t.expect(clip.lookup(.f2) == null);
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a, "{\"tui.input.copy\":\"ctrl+c\"}"));
    try t.expectError(error.UnknownEditorAction, Bindings.parse(a,
        \\{"tui.input.copyCommand":"f2"}
    ));
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a,
        \\{"tui.editor.cursorRight":"ctrl+c"}
    ));
    try t.expectError(error.UnknownEditorKey, Bindings.parse(a,
        \\{"tui.editor.cursorLeft":"ctrl+d"}
    ));
}

test "Tab aliases are optional function keys and never configure submit" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const map = try Bindings.parse(a, "{\"tui.input.tab\":[\"f2\",\"f12\"]}");
    try t.expectEqual(Edit.@"tui.input.tab", map.gesture(.f2).?);
    try t.expectEqual(Edit.@"tui.input.tab", map.gesture(.f12).?);
    try t.expect(map.lookup(.f2) == null);
    try t.expectEqualStrings("/help", map.lookup(.f1).?);
    try t.expect((try Bindings.parse(a, "{\"tui.input.tab\":[]}")).gesture(.f2) == null);
    for ([_][]const u8{
        "{\"tui.input.tab\":\"f1\"}",
        "{\"tui.input.tab\":\"ctrl+p\"}",
        "{\"tui.input.tab\":\"shift+tab\"}",
        "{\"tui.input.tab\":\"ctrl+c\"}",
        "{\"tui.input.tab\":\"enter\"}",
    }) |bad| try t.expectError(error.UnknownEditorKey, Bindings.parse(a, bad));
    try t.expectError(error.DuplicateEditorKey, Bindings.parse(a, "{\"tui.input.tab\":\"f2\",\"pi.reload\":\"f2\"}"));
    try t.expectError(error.DuplicateEditorKey, Bindings.parse(a, "{\"tui.editor.undo\":\"f2\",\"tui.input.tab\":\"f2\"}"));
    try t.expectEqual(Edit.@"tui.input.submit", (try Bindings.parse(a, "{\"tui.input.submit\":\"f2\"}")).gesture(.f2).?);
    for ([_][]const u8{
        "{\"tui.input.submit\":\"f1\"}",
        "{\"tui.input.submit\":\"ctrl+p\"}",
        "{\"tui.input.submit\":\"enter\"}",
        "{\"tui.input.submit\":\"ctrl+c\"}",
    }) |bad| try t.expectError(error.UnknownEditorKey, Bindings.parse(a, bad));
    try t.expectError(error.DuplicateEditorKey, Bindings.parse(a, "{\"tui.input.submit\":\"f2\",\"tui.input.tab\":\"f2\"}"));
}

test "session actions require explicit bindings and resolve only to builtins" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const custom = try Bindings.parse(arena.allocator(),
        \\{"app.session.new":"f2","app.session.resume":"f3","app.session.fork":"f4","pi.sessionInfo":"f6","pi.settings":"f7"}
    );
    const original: Bindings = .{};
    try t.expect(original.lookup(.f2) == null);
    try t.expectEqualStrings("/new", custom.lookup(.f2).?);
    try t.expectEqualStrings("/resume", custom.lookup(.f3).?);
    try t.expectEqualStrings("/fork", custom.lookup(.f4).?);
    try t.expectEqualStrings("/session", custom.lookup(.f6).?);
    try t.expectEqualStrings("/settings", custom.lookup(.f7).?);
}

test "transcript navigation aliases keep old arrows and other scopes intact" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bindings = try Bindings.parse(a,
        \\{"tui.altScreen.pageUp":"f2","tui.altScreen.pageDown":"f3","tui.altScreen.halfPageUp":"f4","tui.altScreen.halfPageDown":"f5","tui.altScreen.lineUp":"f6","tui.altScreen.lineDown":"f7","tui.altScreen.top":"f8","tui.altScreen.bottom":"f9","pi.help":"f8"}
    );
    try t.expectEqual(TranscriptMotion.@"tui.altScreen.pageUp", bindings.transcript_moves.get(.f2).?);
    try t.expectEqual(TranscriptMotion.@"tui.altScreen.bottom", bindings.transcript_moves.get(.f9).?);
    try t.expectEqualStrings("/help", bindings.lookup(.f8).?);
    try t.expectEqual(PickerMove.@"tui.select.up", bindings.picker_moves.get(.up).?);
    try t.expect(bindings.transcript_moves.get(.up) == null);
    try t.expectError(error.DuplicateTranscriptMotionKey, Bindings.parse(a, "{\"tui.altScreen.top\":\"f2\",\"tui.altScreen.bottom\":\"f2\"}"));
    try t.expectError(error.UnknownTranscriptMotionKey, Bindings.parse(a, "{\"tui.altScreen.lineUp\":\"ctrl+p\"}"));
}
