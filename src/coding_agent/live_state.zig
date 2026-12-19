//! Mutable live REPL state so slash commands affect subsequent agent turns.
const std = @import("std");
const Io = std.Io;
const agent_loop = @import("../agent/loop.zig");
const models = @import("models.zig");
const resources = @import("resources.zig");
const preferences = @import("settings.zig");
const model_aliases = @import("model_aliases.zig");

const alias_provider = "openai";
const alias_api = "openai-responses";

const AliasScopeRow = struct { id: []const u8, thinking: ?[]const u8 };
const BoundModelAlias = struct {
    memory: std.heap.ArenaAllocator,
    registry: model_aliases.Registry,
    namespace: []const model_aliases.CatalogRow,
    scope: []const AliasScopeRow,
    scoped: bool,
    catalogue_owner: []const models.Model,
    available_owner: []const models.Model,
    scope_owner: []const models.Choice,
    client_model: *[]const u8,
    generation: u64,
    selected: bool = false,
};

pub const SelectedModelAlias = struct { name: []const u8, physical_model: []const u8 };

/// Live knobs shared by the interactive loop and slash handlers.
pub const LiveState = struct {
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    agent_dir: ?[]const u8,
    trust_project: bool = false,
    snapshot: ?*resources.Snapshot = null,
    thinking: ?[]const u8 = null,
    settings: ?*const preferences.Settings = null,
    requested_context_window: ?usize = null,
    catalog: models.Catalog = .{},
    available: []const models.Model = &.{},
    choices: []const models.Choice = &.{},
    scoped: bool = false,
    initial_scope: ?struct { choices: []const models.Choice, scoped: bool } = null,
    scope_storage: ?std.heap.ArenaAllocator = null,
    custom: bool = false,
    model_alias: ?BoundModelAlias = null,
    model_alias_generation: u64 = 1,

    /// Agent loop config used on every turn (updated in place).
    agent_cfg: *agent_loop.AgentConfig,
    /// Heap-owned system/context strings currently referenced by agent_cfg.
    owned_system: *?[]u8,
    owned_context: *?[]u8,

    /// Display copy of model id (may be env-backed or heap-owned).
    model_display: *?[]const u8,
    /// Points at the live ModelClient storage `.model` field so /model takes effect immediately.
    active_model: ?*[]const u8 = null,

    /// Set true when /model allocated model_display (so we free on replace).
    model_display_owned: *bool,
    active_output_limit: ?*?usize = null,
    requested_output_limit: ?usize = null,
    active_input_limits: ?*@import("../ai/transport.zig").InputLimits = null,
    requested_input_bytes: ?usize = null,

    pub fn installModelAlias(self: *LiveState, name: []const u8, physical_model: []const u8, client_model: *[]const u8) !void {
        if (self.model_alias != null or self.model_alias_generation != 1) return error.ModelAliasCannotRebind;
        if (!self.aliasClientIsCurrent(client_model)) return error.ModelAliasRequiresCanonicalResponses;
        if (!std.mem.eql(u8, client_model.*, physical_model) or aliasChoice(self.choices, physical_model) == null)
            return error.AliasTargetNotAdmitted;
        if (self.available.len > model_aliases.max_catalog_rows or self.choices.len > model_aliases.max_catalog_rows)
            return error.ModelAliasViewTooLarge;
        var current: [model_aliases.max_catalog_rows]model_aliases.CatalogRow = undefined;
        const rows = current[0..self.available.len];
        for (self.available, rows) |model, *row| {
            if (!aliasModelIsCanonical(model)) return error.ModelAliasRequiresCanonicalResponses;
            row.* = .{ .id = model.id, .api = alias_api };
        }
        const owner: model_aliases.Owner = .{ .provider = alias_provider, .api = alias_api, .generation = self.model_alias_generation };
        var registry = try model_aliases.Registry.init(self.gpa, .{
            .owner = owner,
            .namespace = rows,
            .admitted_ids = &.{physical_model},
        }, &.{.{ .alias_id = name, .target_model_id = physical_model }});
        errdefer registry.deinit();

        var memory = std.heap.ArenaAllocator.init(self.gpa);
        errdefer memory.deinit();
        const a = memory.allocator();
        const namespace = try a.alloc(model_aliases.CatalogRow, rows.len);
        for (rows, namespace) |row, *saved| saved.* = .{ .id = try a.dupe(u8, row.id), .api = alias_api };
        const scope = try a.alloc(AliasScopeRow, self.choices.len);
        for (self.choices, scope) |choice, *saved| {
            if (!aliasModelIsCanonical(choice.model) or models.find(self.available, choice.model.id) == null)
                return error.AliasTargetNotAdmitted;
            saved.* = .{
                .id = try a.dupe(u8, choice.model.id),
                .thinking = if (choice.thinking) |level| try resources.thinkingLevel(level) else null,
            };
        }
        self.model_alias = .{
            .memory = memory,
            .registry = registry,
            .namespace = namespace,
            .scope = scope,
            .scoped = self.scoped,
            .catalogue_owner = self.catalog.models,
            .available_owner = self.available,
            .scope_owner = self.choices,
            .client_model = client_model,
            .generation = self.model_alias_generation,
        };
    }

    pub fn deinitModelAlias(self: *LiveState) void {
        self.invalidateModelAlias();
        if (self.model_alias) |*binding| {
            binding.registry.deinit();
            binding.memory.deinit();
        }
        self.model_alias = null;
    }

    fn invalidateModelAlias(self: *LiveState) void {
        if (self.model_alias) |*binding| {
            binding.selected = false;
            if (self.model_alias_generation == binding.generation) self.model_alias_generation += 1;
        }
    }

    fn aliasClientIsCurrent(self: *const LiveState, client_model: *[]const u8) bool {
        return !self.custom and self.catalog.endpointFor(alias_provider) == null and
            self.agent_cfg.tool_filter.no_tools and self.active_model == client_model and
            std.mem.eql(u8, self.agent_cfg.provider orelse "", alias_provider) and
            std.mem.eql(u8, self.agent_cfg.api orelse "", alias_api) and
            std.mem.eql(u8, self.agent_cfg.model orelse "", client_model.*) and
            std.mem.eql(u8, self.model_display.* orelse "", client_model.*);
    }

    fn modelAliasIsCurrent(self: *const LiveState, binding: *const BoundModelAlias) bool {
        if (self.model_alias_generation != binding.generation or !self.aliasClientIsCurrent(binding.client_model) or
            self.scoped != binding.scoped or self.catalog.models.ptr != binding.catalogue_owner.ptr or
            self.catalog.models.len != binding.catalogue_owner.len or self.available.ptr != binding.available_owner.ptr or
            self.choices.ptr != binding.scope_owner.ptr or self.available.len != binding.namespace.len or self.choices.len != binding.scope.len)
            return false;
        for (self.available, binding.namespace) |model, saved| {
            if (!aliasModelIsCanonical(model) or !std.mem.eql(u8, model.id, saved.id)) return false;
        }
        for (self.choices, binding.scope) |choice, saved| {
            if (!aliasModelIsCanonical(choice.model) or !std.mem.eql(u8, choice.model.id, saved.id) or
                !sameAliasThinking(choice.thinking, saved.thinking)) return false;
        }
        return aliasChoice(self.choices, binding.client_model.*) != null;
    }

    pub fn selectedModelAlias(self: *const LiveState) ?SelectedModelAlias {
        const binding = if (self.model_alias) |*value| value else return null;
        if (!binding.selected or !self.modelAliasIsCurrent(binding)) return null;
        const entry = binding.registry.entries[0];
        return .{ .name = entry.alias_id, .physical_model = entry.target_model_id };
    }

    /// Keep all derived metadata tied to the actual model at startup and
    /// after /model, cycling or RPC selection. Never inherit another price.
    pub fn applyMetadata(self: *LiveState, id: []const u8) void {
        const selected = models.find(self.available, id);
        self.agent_cfg.model_blocks_images = models.blocksImages(self.available, id);
        if (self.settings) |settings| {
            self.agent_cfg.compaction = settings.compactionFor(self.agent_cfg.provider orelse "", id, self.requested_context_window);
        }
        self.agent_cfg.compaction.model_window = if (selected) |m| m.contextWindow else null;
        self.agent_cfg.price_book = if (selected) |m| m.priceBook() else null;
        if (self.active_input_limits) |field| {
            const limits = if (selected) |m| m.inputLimits else null;
            field.* = (limits orelse @import("../ai/transport.zig").InputLimits{}).cap(self.requested_input_bytes);
        }
        if (self.active_output_limit) |field| {
            const cap = if (selected) |m| m.maxTokens else null;
            field.* = if (self.requested_output_limit) |n| @min(n, cap orelse n) else null;
        }
    }
};

fn aliasModelIsCanonical(model: models.Model) bool {
    return std.mem.eql(u8, model.provider, alias_provider) and std.mem.eql(u8, model.api orelse "", alias_api);
}

fn aliasChoice(choices: []const models.Choice, id: []const u8) ?models.Choice {
    for (choices) |choice| {
        if (aliasModelIsCanonical(choice.model) and std.mem.eql(u8, choice.model.id, id)) return choice;
    }
    return null;
}

fn sameAliasThinking(current: ?[]const u8, saved: ?[]const u8) bool {
    if (current) |level| return std.mem.eql(u8, level, saved orelse return false);
    return saved == null;
}

pub fn resetScope(state: *LiveState) void {
    state.invalidateModelAlias();
    if (state.scope_storage) |*storage| storage.deinit();
    state.scope_storage = null;
    if (state.initial_scope) |initial| {
        state.choices = initial.choices;
        state.scoped = initial.scoped;
        state.initial_scope = null;
    }
}

/// Editing a cycling scope never changes provider credentials, endpoints or
/// the active model. In-flight requests use the previous selection.
pub fn setScope(state: *LiveState, text: []const u8) !void {
    if (std.mem.eql(u8, text, "reset")) {
        resetScope(state);
        return;
    }
    if (text.len == 0 or text.len > 65536) return error.InvalidModelPattern;
    var storage = std.heap.ArenaAllocator.init(state.gpa);
    errdefer storage.deinit();
    const a = storage.allocator();
    const all = std.mem.eql(u8, text, "*");
    var patterns: std.ArrayList([]const u8) = .empty;
    if (!all) {
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |raw| {
            const part = std.mem.trim(u8, raw, " \t");
            if (part.len == 0 or patterns.items.len >= 256) return error.InvalidModelPattern;
            try patterns.append(a, part);
        }
    }
    const choices = try models.scope(a, state.available, patterns.items);
    installScope(state, storage, choices, !all);
}

/// Native control-plane representation. One provider per running client;
/// no URLs, key names, wildcard patterns or provider changes in a row.
pub const ScopeEntry = struct {
    modelId: []const u8,
    thinkingLevel: ?[]const u8 = null,
};

/// Resolve all IDs against the immutable startup catalog before replacing
/// anything. No request strings or previous scope allocations are retained.
pub fn replaceScope(state: *LiveState, requested: []const ScopeEntry) !void {
    if (requested.len == 0) return error.NoModelsMatched;
    if (requested.len > models.max_models) return error.ModelScopeTooLarge;
    var storage = std.heap.ArenaAllocator.init(state.gpa);
    errdefer storage.deinit();
    const a = storage.allocator();
    const choices = try a.alloc(models.Choice, requested.len);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (requested, choices) |entry, *choice| {
        try models.validateId(entry.modelId);
        const model = models.find(state.available, entry.modelId) orelse return error.UnknownModel;
        if ((try seen.getOrPut(a, model.id)).found_existing) return error.DuplicateModel;
        const level = if (entry.thinkingLevel) |v| try resources.thinkingLevel(v) else null;
        choice.* = .{ .model = model, .thinking = level };
    }
    installScope(state, storage, choices, true);
}

pub fn scopeEntries(state: *const LiveState, a: std.mem.Allocator) ![]ScopeEntry {
    const entries = try a.alloc(ScopeEntry, state.choices.len);
    for (state.choices, entries) |choice, *entry| {
        entry.* = .{ .modelId = choice.model.id, .thinkingLevel = choice.thinking };
    }
    return entries;
}

/// Return a permutation over catalog indexes: existing cycle members in
/// their current order, then remaining descriptors in catalog order.
pub fn scopeOrder(state: *const LiveState, a: std.mem.Allocator) ![]usize {
    const order = try a.alloc(usize, state.available.len);
    errdefer a.free(order);
    var indices: std.StringHashMapUnmanaged(usize) = .empty;
    defer indices.deinit(a);
    for (state.available, 0..) |m, i| {
        if (indices.contains(m.id)) return error.InvalidPickerSelection;
        try indices.put(a, m.id, i);
    }
    var n: usize = 0;
    for (state.choices) |choice| {
        const row = indices.fetchRemove(choice.model.id) orelse return error.InvalidPickerSelection;
        order[n] = row.value;
        n += 1;
    }
    for (state.available, 0..) |m, i| {
        if (!indices.contains(m.id)) continue;
        order[n] = i;
        n += 1;
    }
    return order;
}

/// Validate the whole permutation and keep each model's thinking suffix by
/// identity, not by its new position. The active model remains untouched.
pub fn orderedScopeEntries(state: *const LiveState, a: std.mem.Allocator, enabled: []const bool, order: []const usize) ![]ScopeEntry {
    if (enabled.len != state.available.len or order.len != enabled.len) return error.InvalidPickerSelection;
    const count = std.mem.countScalar(bool, enabled, true);
    if (count == 0) return error.NoModelsMatched;
    const selected = try a.alloc(ScopeEntry, count);
    const seen = try a.alloc(bool, order.len);
    @memset(seen, false);
    var levels: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (state.choices) |choice| if (choice.thinking) |v| {
        try levels.put(a, choice.model.id, v);
    };
    var used: usize = 0;
    for (order) |row| {
        if (row >= order.len or seen[row]) return error.InvalidPickerSelection;
        seen[row] = true;
        if (!enabled[row]) continue;
        const id = state.available[row].id;
        selected[used] = .{ .modelId = id, .thinkingLevel = levels.get(id) };
        used += 1;
    }
    return selected;
}

pub fn chooseOrderedScope(state: *LiveState, enabled: []const bool, order: []const usize) !void {
    var scratch = std.heap.ArenaAllocator.init(state.gpa);
    defer scratch.deinit();
    try replaceScope(state, try orderedScopeEntries(state, scratch.allocator(), enabled, order));
}

pub fn chooseScope(state: *LiveState, enabled: []const bool) !void {
    const order = try scopeOrder(state, state.gpa);
    defer state.gpa.free(order);
    try chooseOrderedScope(state, enabled, order);
}

fn installScope(state: *LiveState, storage: std.heap.ArenaAllocator, choices: []const models.Choice, scoped: bool) void {
    state.invalidateModelAlias();
    if (state.initial_scope == null) state.initial_scope = .{ .choices = state.choices, .scoped = state.scoped };
    if (state.scope_storage) |*prev| prev.deinit();
    state.scope_storage = storage;
    state.choices = choices;
    state.scoped = scoped;
}

/// Apply `/model <id>` to display + live client storage.
pub fn applyModel(state: *LiveState, new_id: []const u8) !void {
    const input = if (models.find(state.available, new_id) == null) blk: {
        if (state.catalog.qualified(new_id)) |qualified| {
            if (!std.mem.eql(u8, qualified.provider, state.agent_cfg.provider orelse "")) return error.ProviderSwitchRequiresRestart;
            break :blk qualified.id;
        }
        break :blk new_id;
    } else new_id;
    const ref = if (models.find(state.available, input) != null) models.Reference{ .id = input } else models.reference(input);
    if (state.model_alias) |*binding| {
        if (std.ascii.eqlIgnoreCase(ref.id, binding.registry.entries[0].alias_id))
            return error.ModelAliasRequiresExplicitSelector;
    }
    try applyChoice(state, ref.id, ref.thinking);
}

pub fn applyModelAlias(state: *LiveState, name: []const u8) !SelectedModelAlias {
    const binding = if (state.model_alias) |*value| value else return error.ModelAliasNotRegistered;
    if (!state.modelAliasIsCurrent(binding)) {
        state.invalidateModelAlias();
        return error.StaleModelAliasRegistry;
    }
    const target = (try binding.registry.lookup(.{
        .owner = .{ .provider = alias_provider, .api = alias_api, .generation = state.model_alias_generation },
        .namespace = binding.namespace,
        .admitted_ids = &.{binding.registry.entries[0].target_model_id},
    }, name)) orelse return error.UnknownModelAlias;
    const choice = aliasChoice(state.choices, target.model_id) orelse return error.AliasTargetNotAdmitted;
    try applyChoice(state, target.model_id, choice.thinking);
    binding.selected = true;
    return .{ .name = binding.registry.entries[0].alias_id, .physical_model = target.model_id };
}

pub fn cycleModel(state: *LiveState, previous: bool) !?models.Model {
    if (state.choices.len == 0) return null;
    const n = state.choices.len;
    var next: usize = if (previous) n - 1 else 0;
    for (state.choices, 0..) |choice, index| {
        if (std.mem.eql(u8, state.model_display.* orelse "", choice.model.id)) {
            if (n < 2) return null;
            next = if (previous) (index + n - 1) % n else (index + 1) % n;
            break;
        }
    }
    const selected = state.choices[next];
    try applyChoice(state, selected.model.id, selected.thinking);
    return selected.model;
}

fn applyChoice(state: *LiveState, id: []const u8, thinking: ?[]const u8) !void {
    try models.validateId(id);
    if (state.custom and models.find(state.available, id) == null) return error.UnknownCustomModel;
    const owned = try state.gpa.dupe(u8, id);
    errdefer state.gpa.free(owned);
    const chosen_level = thinking orelse if (state.settings) |settings|
        settings.preference(state.agent_cfg.provider orelse "", id).thinking orelse settings.thinking
    else
        null;
    if (chosen_level) |level| try applyThinking(state, level);

    if (state.model_display_owned.*) {
        if (state.model_display.*) |old| state.gpa.free(old);
    }
    state.model_display.* = owned;
    state.agent_cfg.model = owned;
    state.applyMetadata(owned);
    state.model_display_owned.* = true;

    if (state.active_model) |am| {
        am.* = owned;
    }
    if (state.model_alias) |*binding| binding.selected = false;
}

test "foreground alias changes only the admitted physical model and cannot rebind" {
    const t = std.testing;
    const a = t.allocator;
    for ([_]bool{ false, true }) |edit_scope| {
        var catalogue = [_]models.Model{
            .{ .provider = alias_provider, .api = alias_api, .id = "fixture-a", .name = "A", .contextWindow = 2400 },
            .{ .provider = alias_provider, .api = alias_api, .id = "fixture-b", .name = "B", .contextWindow = 1200 },
        };
        const choices = [_]models.Choice{ .{ .model = catalogue[0] }, .{ .model = catalogue[1] } };
        var displayed: ?[]const u8 = "fixture-a";
        var physical: []const u8 = "fixture-a";
        var model_owned = false;
        defer if (model_owned) a.free(displayed.?);
        var system: ?[]u8 = null;
        var context: ?[]u8 = null;
        var cfg: agent_loop.AgentConfig = .{
            .provider = alias_provider,
            .api = alias_api,
            .model = physical,
            .tool_filter = .{ .no_tools = true },
        };
        var state: LiveState = .{
            .gpa = a,
            .io = t.io,
            .cwd = ".",
            .agent_dir = null,
            .available = &catalogue,
            .choices = &choices,
            .agent_cfg = &cfg,
            .model_display = &displayed,
            .model_display_owned = &model_owned,
            .active_model = &physical,
            .owned_system = &system,
            .owned_context = &context,
        };
        defer state.deinitModelAlias();
        defer resetScope(&state);

        if (!edit_scope) {
            const ai = @import("../ai/root.zig");
            var direct: ai.openai.OpenAIClient = .{
                .gpa = a,
                .io = t.io,
                .api_key = "",
                .base_url = ai.providers.defaultBaseUrl(.openai),
                .model = "fixture-a",
                .api = .responses,
            };
            var wire_display: ?[]const u8 = direct.model;
            var wire_owned = false;
            defer if (wire_owned) a.free(wire_display.?);
            var wire_system: ?[]u8 = null;
            var wire_context: ?[]u8 = null;
            var wire_cfg = cfg;
            wire_cfg.model = direct.model;
            var wire_state = state;
            wire_state.agent_cfg = &wire_cfg;
            wire_state.model_display = &wire_display;
            wire_state.model_display_owned = &wire_owned;
            wire_state.owned_system = &wire_system;
            wire_state.owned_context = &wire_context;
            wire_state.active_model = &direct.model;
            defer wire_state.deinitModelAlias();

            try wire_state.installModelAlias("quick", "fixture-a", &direct.model);
            try applyModel(&wire_state, "fixture-b");
            try t.expectEqualStrings("fixture-b", direct.model);
            const chosen = try applyModelAlias(&wire_state, "quick");
            try t.expectEqualStrings("quick", chosen.name);
            try t.expect(wire_state.active_model.? == &direct.model);

            const body = try ai.responses.requestBodyLimited(a, direct.model, &.{
                .{ .role = "user", .content = "fictional alias witness" },
            }, "[]", false, direct.max_output_tokens);
            defer a.free(body);
            try t.expectEqualStrings(
                "{\"model\":\"fixture-a\",\"store\":false,\"stream\":false,\"input\":[{\"type\":\"message\",\"role\":\"user\",\"content\":\"fictional alias witness\"}]}",
                body,
            );
        }

        state.custom = true;
        try t.expectError(error.ModelAliasRequiresCanonicalResponses, state.installModelAlias("quick", "fixture-a", &physical));
        state.custom = false;
        try t.expectError(error.AliasTargetNotAdmitted, state.installModelAlias("quick", "fixture-b", &physical));
        try state.installModelAlias("quick", "fixture-a", &physical);
        try t.expect(state.selectedModelAlias() == null);
        try applyModel(&state, "fixture-b");
        try t.expectEqualStrings("fixture-b", physical);
        try t.expectError(error.UnknownModelAlias, applyModelAlias(&state, "missing"));
        try t.expectError(error.InvalidModelAlias, applyModelAlias(&state, "Quick"));
        try t.expectError(error.ModelAliasRequiresExplicitSelector, applyModel(&state, "openai/quick:off"));
        try t.expectEqualStrings("fixture-b", physical);

        const selected = try applyModelAlias(&state, "quick");
        try t.expectEqualStrings("quick", selected.name);
        try t.expectEqualStrings("fixture-a", selected.physical_model);
        try t.expectEqualStrings("fixture-a", state.selectedModelAlias().?.physical_model);
        try t.expectEqualStrings("fixture-a", physical);
        try t.expectEqualStrings("fixture-a", displayed.?);
        try t.expectEqualStrings("fixture-a", cfg.model.?);
        try t.expectEqual(@as(?usize, 2400), cfg.compaction.model_window);
        try t.expectEqualStrings("fixture-b", (try cycleModel(&state, false)).?.id);
        try t.expectEqualStrings("fixture-b", physical);
        try t.expect(state.selectedModelAlias() == null);
        try t.expectEqualStrings("fixture-a", (try applyModelAlias(&state, "quick")).physical_model);

        if (edit_scope) {
            try setScope(&state, "fixture-b");
            try t.expectError(error.StaleModelAliasRegistry, applyModelAlias(&state, "quick"));
            resetScope(&state);
        } else {
            catalogue[1].id = "fixture-c";
            try t.expectError(error.StaleModelAliasRegistry, applyModelAlias(&state, "quick"));
            catalogue[1].id = "fixture-b";
        }
        try t.expect(state.selectedModelAlias() == null);
        try t.expectError(error.StaleModelAliasRegistry, applyModelAlias(&state, "quick"));
        try t.expectError(error.ModelAliasCannotRebind, state.installModelAlias("quick", "fixture-a", &physical));
        try t.expectEqualStrings("fixture-a", physical);
    }
}

/// Re-read context/skills from disk and update agent_cfg for subsequent turns.
/// Returns a short status line (caller frees).
pub fn applyReload(state: *LiveState) ![]u8 {
    var snap = try resources.Snapshot.load(state.gpa, state.io, state.cwd, state.agent_dir, if (state.snapshot) |prev| prev.opts else .{ .trusted = state.trust_project });
    var moved = false;
    defer if (!moved) snap.deinit();
    const sys = try snap.systemPrompt(state.gpa, state.thinking);
    errdefer state.gpa.free(sys);
    const ctx = try state.gpa.dupe(u8, snap.context_prompt);
    errdefer state.gpa.free(ctx);
    const status = try std.fmt.allocPrint(state.gpa, "Reloaded: {d} context file(s), {d} skill(s), {d} template(s)", .{ snap.context_count, snap.found.len, snap.templates.len });
    if (state.owned_system.*) |old| state.gpa.free(old);
    if (state.owned_context.*) |old| state.gpa.free(old);
    state.owned_system.* = sys;
    state.agent_cfg.system_prompt = sys;
    state.owned_context.* = ctx;
    state.agent_cfg.context_prompt = ctx;
    if (state.snapshot) |prev| {
        prev.deinit();
        prev.* = snap;
        moved = true;
    }
    return status;
}

pub fn cycleThinking(state: *LiveState) ![]const u8 {
    for (resources.thinking_levels, 0..) |level, i| {
        if (!std.mem.eql(u8, level, state.thinking orelse "off")) continue;
        const next = resources.thinking_levels[(i + 1) % resources.thinking_levels.len];
        try applyThinking(state, next);
        return next;
    }
    return error.InvalidThinkingLevel;
}

pub fn applyThinking(state: *LiveState, level: []const u8) !void {
    const snapshot = state.snapshot orelse return error.NoResources;
    const stable = try resources.thinkingLevel(level);
    const sys = try snapshot.systemPrompt(state.gpa, stable);
    if (state.owned_system.*) |old| state.gpa.free(old);
    state.owned_system.* = sys;
    state.agent_cfg.system_prompt = sys;
    state.thinking = stable;
}

pub fn expand(state: *const LiveState, arena: std.mem.Allocator, raw: []const u8, provider: []const u8) ![]const u8 {
    const input = @import("../tui/input.zig");
    if (input.containsLogin(raw)) return error.LoginCommandInPrompt;
    const snapshot = state.snapshot orelse return raw;
    const expanded = try snapshot.expand(arena, raw, state.model_display.* orelse "", provider) orelse raw;
    if (input.containsLogin(expanded)) return error.LoginCommandInPrompt;
    return expanded;
}

test "applyModel mutates active client model field" {
    const gpa = std.testing.allocator;
    var display: ?[]const u8 = try gpa.dupe(u8, "old-model");
    defer if (display) |d| gpa.free(d);
    var owned_flag = true;
    var client_model: []const u8 = display.?;
    var cfg = agent_loop.AgentConfig{};
    var owned_sys: ?[]u8 = null;
    defer if (owned_sys) |s| gpa.free(s);
    var owned_ctx: ?[]u8 = null;
    defer if (owned_ctx) |c| gpa.free(c);

    var state = LiveState{
        .gpa = gpa,
        .io = std.testing.io,
        .cwd = ".",
        .agent_dir = null,
        .agent_cfg = &cfg,
        .owned_system = &owned_sys,
        .owned_context = &owned_ctx,
        .model_display = &display,
        .active_model = &client_model,
        .model_display_owned = &owned_flag,
    };

    try applyModel(&state, "new-model-id");
    try std.testing.expectEqualStrings("new-model-id", display.?);
    try std.testing.expectEqualStrings("new-model-id", client_model);
    // Same pointer so OpenAI/Anthropic client.model field sees the change
    try std.testing.expect(display.?.ptr == client_model.ptr);
}

test "applyReload updates agent_cfg context from AGENTS.md" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..n];

    const agents_path = try std.fs.path.join(gpa, &.{ root, "AGENTS.md" });
    defer gpa.free(agents_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = agents_path, .data = "agents-v1-token" });

    var cfg = agent_loop.AgentConfig{};
    var owned_sys: ?[]u8 = null;
    defer if (owned_sys) |s| gpa.free(s);
    var owned_ctx: ?[]u8 = null;
    defer if (owned_ctx) |c| gpa.free(c);
    var display: ?[]const u8 = null;
    var owned_flag = false;

    var state = LiveState{
        .gpa = gpa,
        .io = io,
        .cwd = root,
        .agent_dir = null,
        .trust_project = true,
        .agent_cfg = &cfg,
        .owned_system = &owned_sys,
        .owned_context = &owned_ctx,
        .model_display = &display,
        .active_model = null,
        .model_display_owned = &owned_flag,
    };

    const msg1 = try applyReload(&state);
    defer gpa.free(msg1);
    try std.testing.expect(std.mem.indexOf(u8, cfg.context_prompt, "agents-v1-token") != null);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = agents_path, .data = "agents-v2-UNIQUE-TOKEN" });
    const msg2 = try applyReload(&state);
    defer gpa.free(msg2);
    try std.testing.expect(std.mem.indexOf(u8, cfg.context_prompt, "agents-v2-UNIQUE-TOKEN") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfg.context_prompt, "agents-v1-token") == null);
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "\xff" });
    try std.testing.expectError(error.InvalidContextEncoding, applyReload(&state));
    try std.testing.expect(std.mem.indexOf(u8, cfg.context_prompt, "agents-v2-UNIQUE-TOKEN") != null);
}

test "scope checklist is exact, transactional and keeps suffixes after replacing the arena" {
    const a = std.testing.allocator;
    var display: ?[]const u8 = "b";
    var owned = false;
    var cfg = agent_loop.AgentConfig{};
    var sys: ?[]u8 = null;
    var ctx: ?[]u8 = null;
    const catalog = [_]models.Model{
        .{ .provider = "mock", .id = "a", .name = "Alpha" },
        .{ .provider = "mock", .id = "b", .name = "Beta" },
        .{ .provider = "mock", .id = "a:low", .name = "Literal low" },
    };
    var live = LiveState{ .gpa = a, .io = std.testing.io, .cwd = ".", .agent_dir = null, .available = &catalog, .choices = &.{.{ .model = catalog[1] }}, .agent_cfg = &cfg, .owned_system = &sys, .owned_context = &ctx, .model_display = &display, .model_display_owned = &owned };
    defer resetScope(&live);
    try setScope(&live, "b:high,a:medium");
    try chooseScope(&live, &.{ true, true, true });
    try std.testing.expectEqualStrings("b", live.choices[0].model.id);
    try std.testing.expectEqualStrings("high", live.choices[0].thinking.?);
    try std.testing.expectEqualStrings("medium", live.choices[1].thinking.?);
    try std.testing.expectEqualStrings("a:low", live.choices[2].model.id);
    try std.testing.expect(live.choices[2].thinking == null);
    const order = try scopeOrder(&live, a);
    defer a.free(order);
    try std.testing.expectEqualSlices(usize, &.{ 1, 0, 2 }, order);
    try std.testing.expectError(error.InvalidPickerSelection, chooseOrderedScope(&live, &.{ true, true, true }, &.{ 0, 0, 2 }));
    try std.testing.expectError(error.InvalidPickerSelection, chooseOrderedScope(&live, &.{ false, true, true }, &.{ 0, 3, 2 }));
    try std.testing.expectEqualStrings("b", live.choices[0].model.id);
    try chooseOrderedScope(&live, &.{ true, true, true }, &.{ 2, 0, 1 });
    try std.testing.expectEqualStrings("a:low", live.choices[0].model.id);
    try std.testing.expect(live.choices[0].thinking == null);
    try std.testing.expectEqualStrings("high", live.choices[2].thinking.?);
    try std.testing.expectEqualStrings("medium", live.choices[1].thinking.?);
    try chooseScope(&live, &.{ false, false, true });
    try std.testing.expectError(error.NoModelsMatched, chooseScope(&live, &.{ false, false, false }));
    try std.testing.expectEqualStrings("a:low", live.choices[0].model.id);
    try std.testing.expectEqualStrings("b", display.?);
    resetScope(&live);
    try std.testing.expectEqualStrings("b", live.choices[0].model.id);
    try std.testing.expect(!live.scoped);
}
