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

test "foreground reload bounds combined configured system and append input bytes" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/.pi");
    try tmp.dir.createDirPath(io, "profile");
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const cwd = try std.fs.path.join(gpa, &.{ root, "project" });
    defer gpa.free(cwd);
    const profile = try std.fs.path.join(gpa, &.{ root, "profile" });
    defer gpa.free(profile);

    const limit = 4 * 1024 * 1024;
    const per_file = 1024 * 1024 - 64;
    // Three conventional files are joined with two LF pairs.
    const last_at_limit = limit - (4 * per_file + 4);
    const body = try gpa.alloc(u8, per_file);
    defer gpa.free(body);
    const large_files = [_]struct { path: []const u8, marker: u8 }{
        .{ .path = "project/chosen.md", .marker = 'S' },
        .{ .path = "profile/APPEND_SYSTEM.md", .marker = 'P' },
        .{ .path = "project/APPEND_SYSTEM.md", .marker = 'C' },
        .{ .path = "project/.pi/APPEND_SYSTEM.md", .marker = 'L' },
    };
    for (large_files) |file| {
        @memset(body, file.marker);
        try tmp.dir.writeFile(io, .{ .sub_path = file.path, .data = body });
    }
    const last = [_]u8{'E'} ** (last_at_limit + 1);
    try tmp.dir.writeFile(io, .{ .sub_path = "project/extra.md", .data = last[0..last_at_limit] });

    const opts: resources.Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_skills = true,
        .no_prompt_templates = true,
        .system_prompt = "@chosen.md",
        .append_system = &.{"@extra.md"},
    };
    var snap = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
    defer snap.deinit();
    // The final assembly adds two further LF pairs outside the input subtotal.
    try t.expectEqual(@as(usize, limit + 4), snap.base.len);
    try t.expect(std.mem.startsWith(u8, snap.base, "SS"));
    try t.expect(std.mem.endsWith(u8, snap.base, last[0..last_at_limit]));
    const expected = try gpa.dupe(u8, snap.base);
    defer gpa.free(expected);
    var owned_sys: ?[]u8 = try snap.systemPrompt(gpa, null);
    defer if (owned_sys) |bytes| gpa.free(bytes);
    var owned_ctx: ?[]u8 = null;
    defer if (owned_ctx) |bytes| gpa.free(bytes);
    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_sys.?, .context_prompt = snap.context_prompt };
    const original_system = cfg.system_prompt.ptr;
    var display: ?[]const u8 = null;
    var display_owned = false;
    var live = LiveState{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snap,
        .agent_cfg = &cfg,
        .owned_system = &owned_sys,
        .owned_context = &owned_ctx,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "project/extra.md", .data = &last });
    try t.expectError(error.SystemPromptTooLarge, applyReload(&live));
    try t.expect(cfg.system_prompt.ptr == original_system);
    try t.expect(std.mem.eql(u8, expected, cfg.system_prompt));
    try t.expect(std.mem.eql(u8, expected, snap.base));
    try t.expect(owned_ctx == null);

    var opted_out = opts;
    opted_out.no_default_append_system_prompt = true;
    var smaller = try resources.Snapshot.load(gpa, io, cwd, profile, opted_out);
    defer smaller.deinit();
    try t.expectEqual(@as(usize, per_file + last.len + 2), smaller.base.len);
    try t.expect(std.mem.startsWith(u8, smaller.base, "SS"));
    try t.expect(std.mem.endsWith(u8, smaller.base, &last));
    try t.expect(std.mem.indexOfAny(u8, smaller.base, "PCL") == null);
}

test "owned explicit resource directories keep the first names across reload" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "first-skills", "other-skills", "first-prompts", "other-prompts", "empty", "reserved" }) |dir|
        try tmp.dir.createDirPath(io, dir);
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const skill_path = try std.fs.path.join(gpa, &.{ cwd, "first-skills", "entry.md" });
    defer gpa.free(skill_path);
    const prompt_path = try std.fs.path.join(gpa, &.{ cwd, "first-prompts", "choice.md" });
    defer gpa.free(prompt_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "other-skills/entry.md", .data = "---\nname: inspect\ndescription: other skill\n---\nother skill body" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other-prompts/choice.md", .data = "---\ndescription: other prompt\n---\nother prompt body" });
    try tmp.dir.writeFile(io, .{ .sub_path = "first-skills/entry.md", .data = "---\nname: inspect\ndescription: first skill\n---\nfirst skill body" });
    try tmp.dir.writeFile(io, .{ .sub_path = "first-prompts/choice.md", .data = "---\ndescription: first prompt\n---\nfirst prompt body" });
    try tmp.dir.writeFile(io, .{ .sub_path = "reserved/session.md", .data = "reserved-only fixture" });
    const opts: resources.Options = .{
        .no_context_files = true,
        .no_skills = true,
        .no_prompt_templates = true,
        .skill_args = &.{ "./first-skills", "./other-skills", "./first-skills" },
        .template_args = &.{ "./first-prompts", "./other-prompts", "./first-prompts" },
    };

    var snap = try resources.Snapshot.load(gpa, io, cwd, null, opts);
    defer snap.deinit();
    var cfg = agent_loop.AgentConfig{};
    var owned_system: ?[]u8 = null;
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = null;
    defer if (owned_context) |bytes| gpa.free(bytes);
    var display: ?[]const u8 = null;
    var display_owned = false;
    var live = LiveState{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = null,
        .snapshot = &snap,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };
    for ([_]bool{ false, true }) |after_reload| {
        if (after_reload) {
            try tmp.dir.writeFile(io, .{ .sub_path = "first-skills/entry.md", .data = "---\nname: inspect\ndescription: refreshed skill\n---\nrefreshed skill body" });
            try tmp.dir.writeFile(io, .{ .sub_path = "first-prompts/choice.md", .data = "---\ndescription: refreshed prompt\n---\nrefreshed prompt body" });
            const status = try applyReload(&live);
            defer gpa.free(status);
            try t.expectEqualStrings("Reloaded: 0 context file(s), 1 skill(s), 1 template(s)", status);
        }
        try t.expectEqual(@as(usize, 2), snap.commands.len);
        try t.expectEqual(@as(usize, 1), snap.found.len);
        try t.expectEqual(@as(usize, 1), snap.templates.len);
        try t.expectEqualStrings("skill:inspect", snap.commands[0].name);
        try t.expectEqualStrings("choice", snap.commands[1].name);
        try t.expectEqualStrings(skill_path, snap.commands[0].sourceInfo.path);
        try t.expectEqualStrings(prompt_path, snap.commands[1].sourceInfo.path);
        try t.expectEqualStrings("temporary", snap.commands[0].sourceInfo.scope);
        try t.expectEqualStrings("temporary", snap.commands[1].sourceInfo.scope);
        try t.expectEqualStrings(if (after_reload) "refreshed skill" else "first skill", snap.commands[0].description);
        try t.expectEqualStrings(if (after_reload) "refreshed prompt" else "first prompt", snap.commands[1].description);
        try t.expect(std.mem.endsWith(u8, snap.found[0].content, if (after_reload) "refreshed skill body" else "first skill body"));
        const expanded = (try snap.expand(gpa, "/choice", "fixture-model", "fixture-provider")) orelse return error.TestUnexpectedResult;
        defer gpa.free(expanded);
        try t.expectEqualStrings(if (after_reload) "refreshed prompt body" else "first prompt body", expanded);
    }

    var missing = opts;
    missing.skill_args = &.{"./empty"};
    missing.template_args = &.{};
    try t.expectError(error.NoResourcesAtPath, resources.Snapshot.load(gpa, io, cwd, null, missing));
    missing.skill_args = &.{};
    missing.template_args = &.{"./empty"};
    try t.expectError(error.NoResourcesAtPath, resources.Snapshot.load(gpa, io, cwd, null, missing));
    missing.template_args = &.{"./reserved"};
    try t.expectError(error.NoResourcesAtPath, resources.Snapshot.load(gpa, io, cwd, null, missing));
}

test "startup and reload include an already selected profile ancestor only once" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var fixed: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = fixed[0..try tmp.dir.realPath(plain, &fixed)];
    const profile_dir = try std.fs.path.join(a, &.{ root, "profile" });
    const profile = try std.mem.concat(a, u8, &.{ profile_dir, std.fs.path.sep_str });
    const cwd = try std.fs.path.join(a, &.{ profile_dir, "project" });

    const Probe = struct {
        const Kind = enum { outside, profile, project, prohibited, other };
        threadlocal var owned_prefix: []const u8 = "";
        threadlocal var profile_prefix: []const u8 = "";
        threadlocal var project_prefix: []const u8 = "";
        threadlocal var trusted = false;
        threadlocal var stats: [2]usize = .{ 0, 0 };
        threadlocal var opens: [2]usize = .{ 0, 0 };
        threadlocal var forbidden: usize = 0;

        fn kind(path: []const u8) Kind {
            if (!std.mem.startsWith(u8, path, owned_prefix)) return .outside;
            const name = std.fs.path.basename(path);
            if (std.mem.startsWith(u8, path, project_prefix)) {
                if (!trusted) return .prohibited;
                if (std.mem.eql(u8, name, "AGENTS.md")) return .project;
                for ([_][]const u8{ "AGENTS.MD", "CLAUDE.md", "CLAUDE.MD" }) |lower|
                    if (std.mem.eql(u8, name, lower)) return .prohibited;
            } else if (std.mem.startsWith(u8, path, profile_prefix)) {
                if (std.mem.eql(u8, name, "AGENTS.override.md")) return .profile;
                for ([_][]const u8{ "AGENTS.md", "AGENTS.MD", "CLAUDE.md", "CLAUDE.MD" }) |lower|
                    if (std.mem.eql(u8, name, lower)) return .prohibited;
            }
            return .other;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            switch (kind(path)) {
                // Trusted walking remains unchanged; use only synthetic absence
                // outside tmp and never forward those probes to the filesystem.
                .outside => return error.FileNotFound,
                .profile => stats[0] += 1,
                .project => stats[1] += 1,
                .prohibited => {
                    forbidden += 1;
                    return error.AccessDenied;
                },
                .other => {},
            }
            if (opts.follow_symlinks) return error.AccessDenied;
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            switch (kind(path)) {
                .profile => opens[0] += 1,
                .project => opens[1] += 1,
                .outside, .prohibited => {
                    forbidden += 1;
                    return error.AccessDenied;
                },
                .other => {},
            }
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }

        fn reset(approved: bool) void {
            trusted = approved;
            stats = .{ 0, 0 };
            opens = .{ 0, 0 };
            forbidden = 0;
        }

        fn expectReads(expected: [2]usize) !void {
            try std.testing.expectEqualSlices(usize, &expected, &stats);
            try std.testing.expectEqualSlices(usize, &expected, &opens);
            try std.testing.expectEqual(@as(usize, 0), forbidden);
        }

        fn expectOrder(prompt: []const u8, profile_text: []const u8) !void {
            const project_text = "fictional project context";
            const personal = std.mem.indexOf(u8, prompt, profile_text) orelse return error.TestUnexpectedResult;
            const project = std.mem.indexOf(u8, prompt, project_text) orelse return error.TestUnexpectedResult;
            try std.testing.expect(personal < project);
            try std.testing.expectEqual(@as(?usize, personal), std.mem.lastIndexOf(u8, prompt, profile_text));
            try std.testing.expectEqual(@as(?usize, project), std.mem.lastIndexOf(u8, prompt, project_text));
        }
    };
    try tmp.dir.createDirPath(plain, "profile/project");
    const profile_file = "profile/AGENTS.override.md";
    try tmp.dir.writeFile(plain, .{ .sub_path = profile_file, .data = "fictional profile generation one" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/AGENTS.md", .data = "shadowed personal instructions" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/CLAUDE.md", .data = "shadowed personal fallback" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/project/AGENTS.md", .data = "fictional project context" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/project/CLAUDE.md", .data = "shadowed project fallback" });

    Probe.owned_prefix = try std.mem.concat(a, u8, &.{ root, std.fs.path.sep_str });
    Probe.profile_prefix = profile;
    Probe.project_prefix = try std.mem.concat(a, u8, &.{ cwd, std.fs.path.sep_str });
    defer {
        Probe.owned_prefix = "";
        Probe.profile_prefix = "";
        Probe.project_prefix = "";
        Probe.reset(false);
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    var options = resources.Options{
        .no_skills = true,
        .no_prompt_templates = true,
        .system_prompt = "fictional fixed system",
        .no_default_append_system_prompt = true,
    };
    Probe.reset(false);
    var untrusted = try resources.Snapshot.load(gpa, io, cwd, profile, options);
    defer untrusted.deinit();
    try t.expectEqual(@as(usize, 1), untrusted.context_count);
    try t.expect(std.mem.indexOf(u8, untrusted.context_prompt, "fictional profile generation one") != null);
    try Probe.expectReads(.{ 1, 0 });

    options.trusted = true;
    Probe.reset(true);
    var snap = try resources.Snapshot.load(gpa, io, cwd, profile, options);
    defer snap.deinit();
    try t.expectEqual(@as(usize, 2), snap.context_count);
    try Probe.expectOrder(snap.context_prompt, "fictional profile generation one");
    try Probe.expectReads(.{ 1, 1 });

    var cfg = agent_loop.AgentConfig{};
    var owned_sys: ?[]u8 = null;
    defer if (owned_sys) |s| gpa.free(s);
    var owned_ctx: ?[]u8 = null;
    defer if (owned_ctx) |c| gpa.free(c);
    var display: ?[]const u8 = null;
    var display_owned = false;
    var live = LiveState{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snap,
        .agent_cfg = &cfg,
        .owned_system = &owned_sys,
        .owned_context = &owned_ctx,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };
    try tmp.dir.writeFile(plain, .{ .sub_path = profile_file, .data = "fictional profile generation two" });
    Probe.reset(true);
    const status = try applyReload(&live);
    defer gpa.free(status);
    try t.expectEqualStrings("Reloaded: 2 context file(s), 0 skill(s), 0 template(s)", status);
    try t.expectEqual(@as(usize, 2), snap.context_count);
    try t.expectEqualStrings(snap.context_prompt, cfg.context_prompt);
    try Probe.expectOrder(cfg.context_prompt, "fictional profile generation two");
    try t.expect(std.mem.indexOf(u8, cfg.context_prompt, "fictional profile generation one") == null);
    try Probe.expectReads(.{ 1, 1 });
}

test "conventional APPEND reads a colocated profile once and preserves explicit repeats" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var fixed: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = fixed[0..try tmp.dir.realPath(plain, &fixed)];
    const cwd = try std.fs.path.join(a, &.{ root, "project" });
    const pi_dir = try std.fs.path.join(a, &.{ cwd, ".pi" });
    const profiles = [_][]const u8{ cwd, pi_dir };
    const append_leaves = [_][]const u8{ "project/APPEND_SYSTEM.md", "project/.pi/APPEND_SYSTEM.md" };

    const Probe = struct {
        threadlocal var prefix: []const u8 = "";
        threadlocal var paths: [2][]const u8 = .{ "", "" };
        threadlocal var configured_leaf: ?struct { path: []const u8, index: usize } = null;
        threadlocal var stats: [2]usize = .{ 0, 0 };
        threadlocal var opens: [2]usize = .{ 0, 0 };

        fn slot(path: []const u8) ?usize {
            for (paths, 0..) |candidate, i| {
                if (std.mem.eql(u8, path, candidate)) return i;
            }
            if (configured_leaf) |leaf| {
                if (std.mem.eql(u8, path, leaf.path)) return leaf.index;
            }
            return null;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (!std.mem.startsWith(u8, path, prefix)) return error.AccessDenied;
            if (slot(path)) |i| stats[i] += 1;
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (!std.mem.startsWith(u8, path, prefix)) return error.AccessDenied;
            if (slot(path)) |i| opens[i] += 1;
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }

        fn reset() void {
            stats = .{ 0, 0 };
            opens = .{ 0, 0 };
        }

        fn expectCollection(system: []const u8, shared: []const u8, profile_index: usize) !void {
            const distinct = "fictional distinct conventional append";
            const divider = "fictional distinct explicit divider";
            const expected = [_][]const u8{ shared, distinct, shared, divider, shared };
            var rest = system;
            for (expected) |marker| {
                const start = std.mem.indexOf(u8, rest, marker) orelse return error.TestUnexpectedResult;
                rest = rest[start + marker.len ..];
            }
            try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, system, shared));
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, system, distinct));
            try std.testing.expect(std.mem.indexOf(u8, system, "fictional selected system") != null);
            var counts: [2]usize = .{ 1, 1 };
            counts[profile_index] = 3;
            try std.testing.expectEqualSlices(usize, &counts, &stats);
            try std.testing.expectEqualSlices(usize, &counts, &opens);
        }
    };

    try tmp.dir.createDirPath(plain, "project/.pi");
    try tmp.dir.writeFile(plain, .{
        .sub_path = "project/.pi/SYSTEM.md",
        .data = "fictional selected system",
    });
    const prefix = try std.mem.concat(a, u8, &.{ root, std.fs.path.sep_str });
    const paths = [2][]const u8{
        try std.fs.path.join(a, &.{ cwd, "APPEND_SYSTEM.md" }),
        try std.fs.path.join(a, &.{ pi_dir, "APPEND_SYSTEM.md" }),
    };
    Probe.prefix = prefix;
    Probe.paths = paths;
    defer {
        Probe.prefix = "";
        Probe.paths = .{ "", "" };
        Probe.configured_leaf = null;
        Probe.reset();
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };

    const config = @import("../config.zig");
    const spellings = [_]?[]const u8{ null, config.ENV_AGENT_DIR, config.ENV_PI_AGENT_DIR };
    const variant_count = profiles.len * spellings.len;
    for (0..variant_count) |variant| {
        const index = variant % profiles.len;
        const base = profiles[index];
        const profile = if (spellings[variant / profiles.len]) |key| blk: {
            const supplied = try std.mem.concat(a, u8, &.{ base, std.fs.path.sep_str });
            var environ = std.process.Environ.Map.init(a);
            defer environ.deinit();
            try environ.put(key, supplied);
            const selected = try config.agentDir(a, &environ);
            try t.expectEqualStrings(supplied, selected);
            break :blk selected;
        } else base;
        Probe.configured_leaf = .{ .path = try std.fs.path.join(a, &.{ profile, "APPEND_SYSTEM.md" }), .index = index };
        const before = "fictional shared append before";
        const after = "fictional shared append after";
        try tmp.dir.writeFile(plain, .{ .sub_path = append_leaves[index], .data = before });
        try tmp.dir.writeFile(plain, .{
            .sub_path = append_leaves[1 - index],
            .data = "fictional distinct conventional append",
        });
        const explicit = try std.mem.concat(a, u8, &.{ "@", paths[index] });
        const arguments = [_][]const u8{ explicit, "fictional distinct explicit divider", explicit };
        Probe.reset();
        var snap = try resources.Snapshot.load(gpa, io, cwd, profile, .{
            .trusted = true,
            .no_context_files = true,
            .no_skills = true,
            .no_prompt_templates = true,
            .append_system = &arguments,
        });
        defer snap.deinit();
        var owned_sys: ?[]u8 = try snap.systemPrompt(gpa, null);
        defer if (owned_sys) |bytes| gpa.free(bytes);
        var owned_ctx: ?[]u8 = null;
        defer if (owned_ctx) |bytes| gpa.free(bytes);
        try Probe.expectCollection(owned_sys.?, before, index);

        var cfg = agent_loop.AgentConfig{ .system_prompt = owned_sys.?, .context_prompt = snap.context_prompt };
        var display: ?[]const u8 = null;
        var display_owned = false;
        var live = LiveState{
            .gpa = gpa,
            .io = io,
            .cwd = cwd,
            .agent_dir = profile,
            .trust_project = true,
            .snapshot = &snap,
            .agent_cfg = &cfg,
            .owned_system = &owned_sys,
            .owned_context = &owned_ctx,
            .model_display = &display,
            .model_display_owned = &display_owned,
        };
        try tmp.dir.writeFile(plain, .{ .sub_path = append_leaves[index], .data = after });
        Probe.reset();
        const status = try applyReload(&live);
        defer gpa.free(status);
        try Probe.expectCollection(cfg.system_prompt, after, index);
        try t.expect(std.mem.indexOf(u8, cfg.system_prompt, before) == null);
    }
}

test "conventional SYSTEM chooses one admitted winner and reloads only on absence" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var fixed: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = fixed[0..try tmp.dir.realPath(plain, &fixed)];
    const profile = try std.fs.path.join(a, &.{ root, "profile" });
    const cwd = try std.fs.path.join(a, &.{ root, "project" });
    const pi_dir = try std.fs.path.join(a, &.{ cwd, ".pi" });

    const Probe = struct {
        threadlocal var prefix: []const u8 = "";
        threadlocal var paths: [3][]const u8 = .{ "", "", "" };
        threadlocal var allow: [3]bool = .{ false, false, false };
        threadlocal var stats: [3]usize = .{ 0, 0, 0 };
        threadlocal var opens: [3]usize = .{ 0, 0, 0 };

        fn slot(path: []const u8) ?usize {
            for (paths, 0..) |candidate, i| {
                if (std.mem.eql(u8, path, candidate)) return i;
            }
            return null;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (!std.mem.startsWith(u8, path, prefix)) return error.AccessDenied;
            if (slot(path)) |i| {
                stats[i] += 1;
                if (!allow[i] or opts.follow_symlinks) return error.AccessDenied;
            }
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (!std.mem.startsWith(u8, path, prefix)) return error.AccessDenied;
            if (slot(path)) |i| {
                opens[i] += 1;
                if (!allow[i]) return error.AccessDenied;
            }
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }

        fn reset(allowed: [3]bool) void {
            allow = allowed;
            stats = .{ 0, 0, 0 };
            opens = .{ 0, 0, 0 };
        }

        fn expectProbes(expected_stats: [3]usize, expected_opens: [3]usize) !void {
            try std.testing.expectEqualSlices(usize, &expected_stats, &stats);
            try std.testing.expectEqualSlices(usize, &expected_opens, &opens);
        }

        fn expectAppends(system: []const u8) !void {
            const markers = [_][]const u8{
                "fictional profile addition",
                "fictional cwd addition",
                "fictional pi addition",
                "fictional explicit addition one",
                "fictional explicit addition two",
            };
            var end: usize = 0;
            for (markers) |marker| {
                const at = std.mem.indexOf(u8, system, marker) orelse return error.TestUnexpectedResult;
                try std.testing.expect(at >= end);
                try std.testing.expectEqual(@as(?usize, at), std.mem.lastIndexOf(u8, system, marker));
                end = at + marker.len;
            }
        }
    };
    try tmp.dir.createDirPath(plain, "profile");
    try tmp.dir.createDirPath(plain, "project/.pi");
    const high_file = "project/.pi/SYSTEM.md";
    const samples = [_]struct { path: []const u8, body: []const u8 }{
        .{ .path = "profile/SYSTEM.md", .body = "fictional profile system" },
        .{ .path = "project/SYSTEM.md", .body = "fictional cwd system" },
        .{ .path = high_file, .body = "fictional pi system" },
        .{ .path = "profile/APPEND_SYSTEM.md", .body = "fictional profile addition" },
        .{ .path = "project/APPEND_SYSTEM.md", .body = "fictional cwd addition" },
        .{ .path = "project/.pi/APPEND_SYSTEM.md", .body = "fictional pi addition" },
    };
    for (samples) |sample| try tmp.dir.writeFile(plain, .{ .sub_path = sample.path, .data = sample.body });

    const prefix = try std.mem.concat(a, u8, &.{ root, std.fs.path.sep_str });
    const candidates = [3][]const u8{
        try std.fs.path.join(a, &.{ pi_dir, "SYSTEM.md" }),
        try std.fs.path.join(a, &.{ cwd, "SYSTEM.md" }),
        try std.fs.path.join(a, &.{ profile, "SYSTEM.md" }),
    };
    Probe.prefix = prefix;
    Probe.paths = candidates;
    defer {
        Probe.prefix = "";
        Probe.paths = .{ "", "", "" };
        Probe.reset(.{ false, false, false });
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    var opts = resources.Options{
        .no_context_files = true,
        .no_skills = true,
        .no_prompt_templates = true,
        .append_system = &.{ "fictional explicit addition one", "fictional explicit addition two" },
    };

    Probe.reset(.{ false, false, true });
    var untrusted = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
    defer untrusted.deinit();
    const personal = try untrusted.systemPrompt(gpa, null);
    defer gpa.free(personal);
    try t.expect(std.mem.indexOf(u8, personal, "fictional profile system") != null);
    try t.expect(std.mem.indexOf(u8, personal, "fictional cwd addition") == null);
    try t.expect(std.mem.indexOf(u8, personal, "fictional pi addition") == null);
    try Probe.expectProbes(.{ 0, 0, 1 }, .{ 0, 0, 1 });

    opts.trusted = true;
    Probe.reset(.{ true, false, false });
    var snap = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
    defer snap.deinit();
    var owned_sys: ?[]u8 = try snap.systemPrompt(gpa, null);
    defer if (owned_sys) |s| gpa.free(s);
    var owned_ctx: ?[]u8 = null;
    defer if (owned_ctx) |c| gpa.free(c);
    try t.expect(std.mem.indexOf(u8, owned_sys.?, "fictional pi system") != null);
    try t.expect(std.mem.indexOf(u8, owned_sys.?, "fictional profile system") == null);
    try Probe.expectAppends(owned_sys.?);
    try Probe.expectProbes(.{ 1, 0, 0 }, .{ 1, 0, 0 });

    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_sys.?, .context_prompt = snap.context_prompt };
    var display: ?[]const u8 = null;
    var display_owned = false;
    var live = LiveState{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snap,
        .agent_cfg = &cfg,
        .owned_system = &owned_sys,
        .owned_context = &owned_ctx,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };

    try tmp.dir.deleteFile(plain, high_file);
    Probe.reset(.{ true, true, false });
    const status = try applyReload(&live);
    defer gpa.free(status);
    try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "fictional cwd system") != null);
    try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "fictional pi system") == null);
    try Probe.expectAppends(cfg.system_prompt);
    try Probe.expectProbes(.{ 1, 1, 0 }, .{ 0, 1, 0 });
    const last_good = try a.dupe(u8, cfg.system_prompt);

    try tmp.dir.writeFile(plain, .{ .sub_path = high_file, .data = "fictional invalid\x00winner" });
    Probe.reset(.{ true, false, false });
    try t.expectError(error.InvalidContextEncoding, applyReload(&live));
    try Probe.expectProbes(.{ 1, 0, 0 }, .{ 1, 0, 0 });
    try t.expectEqualStrings(last_good, cfg.system_prompt);
    const retained = try snap.systemPrompt(gpa, null);
    defer gpa.free(retained);
    try t.expectEqualStrings(last_good, retained);
}

test "explicit system override never probes shadowed files across transactional reload" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var fixed: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = fixed[0..try tmp.dir.realPath(plain, &fixed)];
    const cwd = try std.fs.path.join(gpa, &.{ root, "project" });
    defer gpa.free(cwd);
    const profile = try std.fs.path.join(gpa, &.{ root, "profile" });
    defer gpa.free(profile);

    const Probe = struct {
        threadlocal var root_path: []const u8 = "";
        threadlocal var deny_defaults: bool = true;
        threadlocal var default_stats: usize = 0;
        threadlocal var default_opens: usize = 0;
        threadlocal var out_of_fixture: usize = 0;

        fn within(path: []const u8) bool {
            if (path.len > root_path.len and std.mem.startsWith(u8, path, root_path) and std.fs.path.isSep(path[root_path.len])) return true;
            out_of_fixture += 1;
            return false;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (!within(path)) return error.AccessDenied;
            if (std.mem.eql(u8, std.fs.path.basename(path), "SYSTEM.md")) {
                default_stats += 1;
                if (deny_defaults) return error.AccessDenied;
            }
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (!within(path)) return error.AccessDenied;
            if (std.mem.eql(u8, std.fs.path.basename(path), "SYSTEM.md")) {
                default_opens += 1;
                if (deny_defaults) return error.AccessDenied;
            }
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }
    };

    try tmp.dir.createDirPath(plain, "profile");
    try tmp.dir.createDirPath(plain, "project/.pi");
    for ([_][]const u8{ "profile/SYSTEM.md", "project/SYSTEM.md", "project/.pi/SYSTEM.md" }) |path| {
        try tmp.dir.writeFile(plain, .{ .sub_path = path, .data = "shadowed\x00invalid" });
    }
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/APPEND_SYSTEM.md", .data = "profile append" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "project/APPEND_SYSTEM.md", .data = "legacy append" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "project/.pi/APPEND_SYSTEM.md", .data = "project append" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "project/choice.md", .data = "\xef\xbb\xbfchosen-1" });

    Probe.root_path = root;
    Probe.deny_defaults = true;
    Probe.default_stats = 0;
    Probe.default_opens = 0;
    Probe.out_of_fixture = 0;
    defer {
        Probe.root_path = "";
        Probe.deny_defaults = true;
        Probe.default_stats = 0;
        Probe.default_opens = 0;
        Probe.out_of_fixture = 0;
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const guarded: Io = .{ .userdata = plain.userdata, .vtable = &table };

    const opts: resources.Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_skills = true,
        .no_prompt_templates = true,
        .system_prompt = "@choice.md",
        .append_system = &.{"explicit append"},
    };
    const suffix = "\n\nprofile append\n\nlegacy append\n\nproject append\n\nexplicit append";
    var snap = try resources.Snapshot.load(gpa, guarded, cwd, profile, opts);
    defer snap.deinit();
    var owned_system: ?[]u8 = try snap.systemPrompt(gpa, null);
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snap.context_prompt);
    defer if (owned_context) |bytes| gpa.free(bytes);
    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var display: ?[]const u8 = null;
    var display_owned = false;
    var state = LiveState{
        .gpa = gpa,
        .io = guarded,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snap,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };
    try t.expectEqualStrings("chosen-1" ++ suffix, cfg.system_prompt);
    try t.expectEqualStrings("", cfg.context_prompt);

    try tmp.dir.writeFile(plain, .{ .sub_path = "project/choice.md", .data = "chosen-2" });
    const reloaded = try applyReload(&state);
    defer gpa.free(reloaded);
    try t.expectEqualStrings("chosen-2" ++ suffix, cfg.system_prompt);

    try tmp.dir.writeFile(plain, .{ .sub_path = "project/choice.md", .data = "invalid\x00chosen" });
    try t.expectError(error.InvalidContextEncoding, applyReload(&state));
    try t.expectEqualStrings("chosen-2" ++ suffix, cfg.system_prompt);

    try tmp.dir.writeFile(plain, .{ .sub_path = "project/choice.md", .data = "chosen-3" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "project/.pi/APPEND_SYSTEM.md", .data = "invalid\x00append" });
    try t.expectError(error.InvalidContextEncoding, applyReload(&state));
    try t.expectEqualStrings("chosen-2" ++ suffix, cfg.system_prompt);
    try t.expectEqual(@as(usize, 0), Probe.default_stats);
    try t.expectEqual(@as(usize, 0), Probe.default_opens);

    Probe.deny_defaults = false;
    var ordinary_opts = opts;
    ordinary_opts.system_prompt = null;
    if (resources.Snapshot.load(gpa, guarded, cwd, profile, ordinary_opts)) |success| {
        var unexpected = success;
        unexpected.deinit();
        return error.ExpectedMalformedSystemFailure;
    } else |err| {
        try t.expect(err == error.InvalidContextEncoding);
    }
    try t.expectEqual(@as(usize, 1), Probe.default_stats);
    try t.expectEqual(@as(usize, 0), Probe.out_of_fixture);
}

test "append opt-out prevents conventional probes and survives transactional reload" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var fixed: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = fixed[0..try tmp.dir.realPath(plain, &fixed)];
    const cwd = try std.fs.path.join(a, &.{ root, "project" });
    const profile = try std.fs.path.join(a, &.{ root, "profile" });

    const Probe = struct {
        threadlocal var prefix: []const u8 = "";
        threadlocal var project_cwd: []const u8 = "";
        threadlocal var deny_defaults = true;
        threadlocal var default_stats: usize = 0;
        threadlocal var default_opens: usize = 0;
        threadlocal var outside_opens: usize = 0;

        fn within(path: []const u8) bool {
            return prefix.len != 0 and std.mem.startsWith(u8, path, prefix);
        }
        fn isHeldTemplate(dir: Io.Dir, path: []const u8) bool {
            if (!std.mem.eql(u8, path, "picked-template.md") or project_cwd.len == 0 or
                dir.handle == Io.Dir.cwd().handle) return false;
            // Inspect the already-held directory, never resolve a new path.
            var actual: [Io.Dir.max_path_bytes]u8 = undefined;
            const n = dir.realPath(std.testing.io, &actual) catch return false;
            return std.mem.eql(u8, actual[0..n], project_cwd);
        }
        fn conventional(path: []const u8) bool {
            return std.mem.eql(u8, std.fs.path.basename(path), "APPEND_SYSTEM.md");
        }
        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            // Trusted context may ask about ancestors; don't probe outside this fixture.
            if (opts.follow_symlinks or (!within(path) and !isHeldTemplate(dir, path))) return error.FileNotFound;
            if (conventional(path)) {
                default_stats += 1;
                if (deny_defaults) return error.AccessDenied;
            }
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
        }
        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (!within(path) and (opts.follow_symlinks or !isHeldTemplate(dir, path))) {
                outside_opens += 1;
                return error.AccessDenied;
            }
            if (conventional(path)) {
                default_opens += 1;
                if (deny_defaults) return error.AccessDenied;
            }
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }
        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (!within(path)) {
                outside_opens += 1;
                return error.AccessDenied;
            }
            return std.testing.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }
    };

    try tmp.dir.createDirPath(plain, "profile");
    try tmp.dir.createDirPath(plain, "project/.pi");
    const inputs = [_]struct { path: []const u8, body: []const u8 }{
        .{ .path = "profile/SYSTEM.md", .body = "profile-system" },
        .{ .path = "project/SYSTEM.md", .body = "legacy-system" },
        .{ .path = "project/.pi/SYSTEM.md", .body = "project-system" },
        .{ .path = "profile/APPEND_SYSTEM.md", .body = "profile-append" },
        .{ .path = "project/APPEND_SYSTEM.md", .body = "legacy-append" },
        .{ .path = "project/.pi/APPEND_SYSTEM.md", .body = "project-append" },
        .{ .path = "profile/AGENTS.md", .body = "profile-context-fixture" },
        .{ .path = "project/AGENTS.md", .body = "project-context-fixture" },
        .{ .path = "project/extra.md", .body = "\xef\xbb\xbfexplicit-file-1" },
        .{ .path = "project/picked-template.md", .body = "owned template body" },
    };
    for (inputs) |file| try tmp.dir.writeFile(plain, .{ .sub_path = file.path, .data = file.body });

    Probe.prefix = try std.mem.concat(a, u8, &.{ root, std.fs.path.sep_str });
    Probe.project_cwd = cwd;
    Probe.default_stats = 0;
    Probe.default_opens = 0;
    Probe.outside_opens = 0;
    Probe.deny_defaults = true;
    defer {
        Probe.prefix = "";
        Probe.project_cwd = "";
        Probe.deny_defaults = true;
        Probe.default_stats = 0;
        Probe.default_opens = 0;
        Probe.outside_opens = 0;
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    table.dirOpenDir = Probe.openDir;
    const guarded: Io = .{ .userdata = plain.userdata, .vtable = &table };

    const opted: resources.Options = .{
        .trusted = true,
        .no_default_append_system_prompt = true,
        .no_skills = true,
        .no_prompt_templates = true,
        .template_args = &.{"picked-template.md"},
        .append_system = &.{ "literal-first", "@extra.md", "@@literal-last" },
    };
    const initial = "\n\nliteral-first\n\nexplicit-file-1\n\n@literal-last";
    const updated = "\n\nliteral-first\n\nexplicit-file-2\n\n@literal-last";
    var snap = try resources.Snapshot.load(gpa, guarded, cwd, profile, opted);
    defer snap.deinit();
    try t.expectEqualStrings("project-system" ++ initial, snap.base);
    try t.expectEqual(@as(usize, 2), snap.context_count);
    try t.expect(std.mem.indexOf(u8, snap.context_prompt, "profile-context-fixture") != null);
    try t.expect(std.mem.indexOf(u8, snap.context_prompt, "project-context-fixture") != null);
    try t.expectEqual(@as(usize, 1), snap.commands.len);
    try t.expectEqualStrings("picked-template", snap.commands[0].name);

    var owned_system: ?[]u8 = try snap.systemPrompt(gpa, null);
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snap.context_prompt);
    defer if (owned_context) |bytes| gpa.free(bytes);
    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var display: ?[]const u8 = null;
    var display_owned = false;
    var state = LiveState{
        .gpa = gpa,
        .io = guarded,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snap,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };
    try tmp.dir.writeFile(plain, .{ .sub_path = "project/.pi/APPEND_SYSTEM.md", .data = "invalid\x00ignored" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "project/extra.md", .data = "explicit-file-2" });
    const reloaded = try applyReload(&state);
    defer gpa.free(reloaded);
    try t.expectEqualStrings("project-system" ++ updated, cfg.system_prompt);
    try t.expect(std.mem.indexOf(u8, cfg.context_prompt, "project-context-fixture") != null);
    try tmp.dir.writeFile(plain, .{ .sub_path = "project/extra.md", .data = "invalid\x00explicit" });
    try t.expectError(error.InvalidContextEncoding, applyReload(&state));
    try t.expectEqualStrings("project-system" ++ updated, cfg.system_prompt);
    try t.expectEqualStrings("picked-template", snap.commands[0].name);

    var alone = opted;
    alone.no_context_files = true;
    alone.append_system = &.{};
    var without_explicit = try resources.Snapshot.load(gpa, guarded, cwd, profile, alone);
    defer without_explicit.deinit();
    try t.expectEqualStrings("project-system", without_explicit.base);
    try t.expectEqualStrings("", without_explicit.context_prompt);
    alone.trusted = false;
    var untrusted = try resources.Snapshot.load(gpa, guarded, cwd, profile, alone);
    defer untrusted.deinit();
    try t.expectEqualStrings("profile-system", untrusted.base);
    alone.system_prompt = "selected-system";
    var selected_system = try resources.Snapshot.load(gpa, guarded, cwd, profile, alone);
    defer selected_system.deinit();
    try t.expectEqualStrings("selected-system", selected_system.base);
    try t.expectEqual(@as(usize, 0), Probe.default_stats);
    try t.expectEqual(@as(usize, 0), Probe.default_opens);

    // Opting out of discovery does not prohibit deliberately naming a file.
    Probe.deny_defaults = false;
    var deliberately_named = opted;
    deliberately_named.append_system = &.{"@APPEND_SYSTEM.md"};
    var named = try resources.Snapshot.load(gpa, guarded, cwd, profile, deliberately_named);
    defer named.deinit();
    try t.expectEqualStrings("project-system\n\nlegacy-append", named.base);
    try t.expectEqual(@as(usize, 1), Probe.default_stats);
    try t.expect(Probe.default_opens != 0);

    var normal = opted;
    normal.no_default_append_system_prompt = false;
    try tmp.dir.writeFile(plain, .{ .sub_path = "project/extra.md", .data = "explicit-file-2" });
    if (resources.Snapshot.load(gpa, guarded, cwd, profile, normal)) |success| {
        var unexpected = success;
        unexpected.deinit();
        return error.ExpectedMalformedAppendFailure;
    } else |err| try t.expect(err == error.InvalidContextEncoding);
    try tmp.dir.writeFile(plain, .{ .sub_path = "project/.pi/APPEND_SYSTEM.md", .data = "project-append" });
    var additive = try resources.Snapshot.load(gpa, guarded, cwd, profile, normal);
    defer additive.deinit();
    try t.expectEqualStrings("project-system\n\nprofile-append\n\nlegacy-append\n\nproject-append" ++ updated, additive.base);
    try t.expect(Probe.default_stats != 0 and Probe.default_opens != 0);
    try t.expectEqual(@as(usize, 0), Probe.outside_opens);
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
