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

    /// Owner-thread metadata revision used only by optional offline
    /// summary confirmations. Null permanently disables new confirmations
    /// after checked revision exhaustion; ordinary model behavior is intact.
    summary_selection_revision: ?u64 = 0,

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
        // Every actual metadata application invalidates a pending
        // model-bound summary confirmation, even an A→B→A round trip.
        // Never wrap or change the ordinary selected metadata on overflow.
        if (self.summary_selection_revision) |prior| {
            if (std.math.add(u64, prior, 1)) |next| {
                self.summary_selection_revision = next;
            } else |_| {
                self.summary_selection_revision = null;
            }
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

pub const StagedReload = struct {
    snapshot: resources.Snapshot,
    system_prompt: []u8,
    context_prompt: []u8,
    summary: []u8,
    owner_queue_modes: ?@import("queue_profile.zig").Modes,

    pub fn deinit(self: *StagedReload, gpa: std.mem.Allocator) void {
        self.snapshot.deinit();
        gpa.free(self.system_prompt);
        gpa.free(self.context_prompt);
        gpa.free(self.summary);
        self.* = undefined;
    }

    /// Consume all staged data without another read, allocation or failure.
    pub fn commit(self: *StagedReload, state: *LiveState) []u8 {
        if (state.owned_system.*) |old| state.gpa.free(old);
        if (state.owned_context.*) |old| state.gpa.free(old);
        state.owned_system.* = self.system_prompt;
        state.agent_cfg.system_prompt = self.system_prompt;
        state.owned_context.* = self.context_prompt;
        state.agent_cfg.context_prompt = self.context_prompt;
        if (state.snapshot) |prev| {
            prev.deinit();
            prev.* = self.snapshot;
        } else self.snapshot.deinit();
        const summary = self.summary;
        self.* = undefined;
        return summary;
    }
};

fn stageReload(state: *LiveState, capture_queue_modes: bool) !StagedReload {
    const opts = if (state.snapshot) |prev| prev.opts else resources.Options{ .trusted = state.trust_project };
    var modes: ?@import("queue_profile.zig").Modes = null;
    var snap = if (capture_queue_modes)
        try resources.Snapshot.loadCapturingOwnerQueueModes(state.gpa, state.io, state.cwd, state.agent_dir, opts, &modes)
    else
        try resources.Snapshot.load(state.gpa, state.io, state.cwd, state.agent_dir, opts);
    errdefer snap.deinit();
    if (capture_queue_modes and modes == null) return error.QueueModesProfileUnavailable;
    // An already admitted bare directory cannot fall back to a startup name on reload.
    if (state.snapshot) |prev| {
        declared: for (prev.bare_template_paths) |path| {
            for (snap.bare_template_paths) |staged_path| {
                if (std.mem.eql(u8, path, staged_path)) continue :declared;
            }
            return error.NoResourcesAtPath;
        }
    }
    const sys = try snap.systemPrompt(state.gpa, state.thinking);
    errdefer state.gpa.free(sys);
    const ctx = try state.gpa.dupe(u8, snap.context_prompt);
    errdefer state.gpa.free(ctx);
    const status = try std.fmt.allocPrint(state.gpa, "Reloaded: {d} context file(s), {d} skill(s), {d} template(s)", .{ snap.context_count, snap.found.len, snap.templates.len });
    return .{ .snapshot = snap, .system_prompt = sys, .context_prompt = ctx, .summary = status, .owner_queue_modes = modes };
}

/// Re-read context/skills and return the same status line (caller frees).
pub fn applyReload(state: *LiveState) ![]u8 {
    var staged = try stageReload(state, false);
    return staged.commit(state);
}

pub fn stageResourceReload(state: *LiveState) !StagedReload {
    return stageReload(state, false);
}

pub fn stageOwnerQueueReload(state: *LiveState) !StagedReload {
    return stageReload(state, true);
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

test "configured local resource precedence is coherent across startup and transactional reload" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const Fixture = struct {
        const allocator = std.mem.Allocator;

        fn write(dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
            try dir.createDirPath(t.io, std.fs.path.dirname(path) orelse return error.TestUnexpectedResult);
            try dir.writeFile(t.io, .{ .sub_path = path, .data = bytes });
        }

        fn pair(dir: Io.Dir, alloc: allocator, skill: []const u8, prompt: []const u8, marker: []const u8) !void {
            try write(dir, skill, try std.fmt.allocPrint(alloc, "---\nname: rank\ndescription: {s} skill description\n---\n{s} skill body", .{ marker, marker }));
            try write(dir, prompt, try std.fmt.allocPrint(alloc, "---\ndescription: {s} prompt description\n---\n{s} prompt body $1", .{ marker, marker }));
        }

        fn position(snapshot: *const resources.Snapshot, wanted: []const u8) !usize {
            for (snapshot.commands, 0..) |command, index| {
                if (std.mem.eql(u8, command.name, wanted)) return index;
            }
            return error.TestUnexpectedResult;
        }

        fn expectPair(snapshot: *const resources.Snapshot, alloc: allocator, marker: []const u8, scope: []const u8, manual: bool) !void {
            const sc = snapshot.commands[try position(snapshot, "skill:rank")];
            const pc = snapshot.commands[try position(snapshot, "rank")];
            try t.expectEqualStrings(scope, sc.sourceInfo.scope);
            try t.expectEqualStrings(scope, pc.sourceInfo.scope);
            try t.expectEqualStrings("skill", sc.source);
            try t.expectEqualStrings("prompt", pc.source);
            try t.expectEqualStrings(try std.fmt.allocPrint(alloc, "{s} skill description", .{marker}), sc.description);
            try t.expectEqualStrings(try std.fmt.allocPrint(alloc, "{s} prompt description", .{marker}), pc.description);
            for (snapshot.found) |skill_item| {
                if (!std.mem.eql(u8, skill_item.name, "rank")) continue;
                try t.expectEqualStrings(skill_item.path, sc.sourceInfo.path);
                try t.expectEqual(manual, skill_item.explicit_only);
                break;
            } else return error.TestUnexpectedResult;
            for (snapshot.templates) |template| {
                if (!std.mem.eql(u8, template.name, "rank")) continue;
                try t.expectEqualStrings(template.path, pc.sourceInfo.path);
                break;
            } else return error.TestUnexpectedResult;

            const prompt = (try snapshot.expand(alloc, "/rank sample", "offline", "fixture")) orelse return error.TestUnexpectedResult;
            const skill = (try snapshot.expand(alloc, "/skill:rank sample", "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings(try std.fmt.allocPrint(alloc, "{s} prompt body sample", .{marker}), prompt);
            try t.expect(std.mem.indexOf(u8, skill, try std.fmt.allocPrint(alloc, "{s} skill body", .{marker})) != null);
            try t.expectEqual(!manual, std.mem.indexOf(u8, snapshot.base, sc.description) != null);
            try t.expect(std.mem.indexOf(u8, snapshot.base, "skill body") == null);
        }
    };
    try Fixture.pair(tmp.dir, a, "work/.pi/skills/rank.md", "work/.pi/prompts/rank.md", "project-conventional");
    try Fixture.pair(tmp.dir, a, "work/.pi/config/skill-rank.md", "work/.pi/config/rank.md", "project-configured");
    try Fixture.write(tmp.dir, "work/.agents/skills/rank.md", "---\ndescription: secondary project convention\n---\nsecondary project skill");
    try Fixture.write(tmp.dir, "work/.pi/skills/same.md", "---\ndescription: same-path convention\n---\nsame-path skill");
    try Fixture.write(tmp.dir, "work/.pi/prompts/same.md", "Same independent conventional prompt.");
    try Fixture.pair(tmp.dir, a, "profile/skills/rank.md", "profile/prompts/rank.md", "profile-conventional");
    try Fixture.pair(tmp.dir, a, "profile/config/skill-rank.md", "profile/config/rank.md", "profile-configured");
    try Fixture.pair(tmp.dir, a, "project-package/skills/rank.md", "project-package/prompts/rank.md", "project-package");
    try Fixture.write(tmp.dir, "project-package/prompts/ambient.md", "---\ndescription: package ambient choice\n---\npackage ambient body");
    try Fixture.write(tmp.dir, "profile/prompts/ambient.md", "---\ndescription: ordinary profile ambient choice\n---\nprofile ambient body");
    try Fixture.write(tmp.dir, "project-package/prompts/package-pick.md", "project package tie");
    try Fixture.write(tmp.dir, "personal-package/prompts/package-pick.md", "personal package tie");
    try Fixture.pair(tmp.dir, a, "work/explicit/skill-rank.md", "work/explicit/rank.md", "explicit-first");
    try Fixture.write(tmp.dir, "unregistered-fixture/package.json", "Must not reach this unregistered manifest.");

    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const project_pkg = try tmp.dir.realPathFileAlloc(plain, "project-package", a);
    const personal_pkg = try tmp.dir.realPathFileAlloc(plain, "personal-package", a);
    try Fixture.write(
        tmp.dir,
        "project-package/package.json",
        "{\"name\":\"same-display\",\"pi\":{\"skills\":[\"skills/rank.md\"],\"prompts\":[\"prompts/rank.md\",\"prompts/ambient.md\",\"prompts/package-pick.md\",\"prompts/never-stat-precedence.md\"]}}",
    );
    try Fixture.write(tmp.dir, "personal-package/package.json", "{\"name\":\"same-display\",\"pi\":{\"prompts\":[\"prompts/package-pick.md\"]}}");
    const Record = struct { name: []const u8 = "same-display", path: []const u8 };
    const project_registry = try std.json.Stringify.valueAlloc(a, [_]Record{.{ .path = project_pkg }}, .{});
    const personal_registry = try std.json.Stringify.valueAlloc(a, [_]Record{.{ .path = personal_pkg }}, .{});
    const settings_path = "work/.pi/settings.json";
    try Fixture.write(tmp.dir, "work/.pi/packages.json", project_registry);
    try Fixture.write(tmp.dir, "profile/packages.json", personal_registry);
    try Fixture.write(tmp.dir, "profile/settings.json", "{\"skills\":[\"config/skill-rank.md\"],\"prompts\":[\"config/rank.md\"]}");

    const Filters = struct {
        source: []const u8,
        skills: []const []const u8 = &.{"skills/rank.md"},
        prompts: []const []const u8 = &.{ "prompts/rank.md", "prompts/ambient.md", "prompts/package-pick.md" },
    };
    const filter_rows = [_]Filters{
        .{ .source = try std.fmt.allocPrint(a, "path:{s}", .{project_pkg}) },
        .{ .source = try std.fmt.allocPrint(a, "path:{s}", .{try tmp.dir.realPathFileAlloc(plain, "unregistered-fixture", a)}) },
    };
    const initial = try std.json.Stringify.valueAlloc(a, .{
        .skills = [_][]const u8{ "config/skill-rank.md", "skills/same.md" },
        .prompts = [_][]const u8{"config/rank.md"},
        .packages = filter_rows,
    }, .{});
    try Fixture.write(tmp.dir, settings_path, initial);

    const Probe = struct {
        threadlocal var project: []const u8 = "";
        threadlocal var refuse_project = false;
        threadlocal var forbidden: usize = 0;

        fn reject(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            return std.mem.eql(u8, leaf, "never-stat-precedence.md") or
                std.mem.eql(u8, leaf, "unregistered-fixture") or
                (refuse_project and path.len > project.len and std.mem.startsWith(u8, path, project) and std.fs.path.isSep(path[project.len]));
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (reject(path)) {
                forbidden += 1;
                return error.AccessDenied;
            }
            return t.io.vtable.dirStatFile(userdata, dir, path, options);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (reject(path)) {
                forbidden += 1;
                return error.AccessDenied;
            }
            return t.io.vtable.dirOpenDir(userdata, dir, path, options);
        }
    };
    Probe.project = cwd;
    Probe.refuse_project = false;
    Probe.forbidden = 0;
    defer Probe.project = "";
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    var opts: resources.Options = .{
        .trusted = true,
        .project_package_member_filters = true,
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "fixed fictional system prompt",
        .skill_reader = .read,
    };
    var legacy = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
    defer legacy.deinit();
    try Fixture.expectPair(&legacy, a, "project-conventional", "project", false);
    const ambient = try Fixture.position(&legacy, "ambient");
    try t.expectEqualStrings("package ambient choice", legacy.commands[ambient].description);
    const rank = try Fixture.position(&legacy, "rank");
    const skill_rank = try Fixture.position(&legacy, "skill:rank");

    opts.prefer_configured_resources = true;
    var current = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
    defer current.deinit();
    try Fixture.expectPair(&current, a, "project-configured", "project", true);
    try t.expectEqual(rank, try Fixture.position(&current, "rank"));
    try t.expectEqual(skill_rank, try Fixture.position(&current, "skill:rank"));
    try t.expectEqual(ambient, try Fixture.position(&current, "ambient"));
    try t.expectEqualStrings("ordinary profile ambient choice", current.commands[ambient].description);
    try t.expectEqualStrings("top-level", current.commands[ambient].sourceInfo.origin);
    try t.expect(std.mem.indexOf(u8, current.base, "project-conventional skill description") == null);
    try t.expect(std.mem.indexOf(u8, current.base, "same-path convention") != null);
    const pkg_pick = current.commands[try Fixture.position(&current, "package-pick")];
    try t.expectEqualStrings("project", pkg_pick.sourceInfo.scope);
    try t.expectEqualStrings("package", pkg_pick.sourceInfo.origin);
    try t.expectEqualStrings("same-display", pkg_pick.sourceInfo.source);

    var explicit = opts;
    explicit.skill_args = &.{"./explicit/skill-rank.md"};
    explicit.template_args = &.{"./explicit/rank.md"};
    {
        var with_explicit = try resources.Snapshot.load(gpa, io, cwd, profile, explicit);
        defer with_explicit.deinit();
        try Fixture.expectPair(&with_explicit, a, "explicit-first", "temporary", false);
    }

    var untrusted = opts;
    untrusted.trusted = false;
    {
        Probe.refuse_project = true;
        defer Probe.refuse_project = false;
        var personal = try resources.Snapshot.load(gpa, io, cwd, profile, untrusted);
        defer personal.deinit();
        try Fixture.expectPair(&personal, a, "profile-configured", "user", true);
        try t.expectEqualStrings("user", personal.commands[try Fixture.position(&personal, "package-pick")].sourceInfo.scope);
    }

    var owned_system: ?[]u8 = try current.systemPrompt(gpa, null);
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = try gpa.dupe(u8, current.context_prompt);
    defer if (owned_context) |bytes| gpa.free(bytes);
    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var display: ?[]const u8 = null;
    var display_owned = false;
    var live = LiveState{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &current,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };

    // Remove the configured priority without touching the registry. The
    // staged conventional winner, metadata and granted-reader summary agree.
    try Fixture.write(tmp.dir, settings_path, try std.json.Stringify.valueAlloc(a, .{ .packages = filter_rows }, .{}));
    const status = try applyReload(&live);
    defer gpa.free(status);
    try t.expectEqualStrings("Reloaded: 0 context file(s), 2 skill(s), 4 template(s)", status);
    try Fixture.expectPair(&current, a, "project-conventional", "project", false);
    try t.expectEqualStrings(current.base, cfg.system_prompt);
    try t.expect(current.opts.prefer_configured_resources);
    try t.expectEqual(rank, try Fixture.position(&current, "rank"));
    try t.expectEqual(skill_rank, try Fixture.position(&current, "skill:rank"));
    try t.expectEqualStrings("ordinary profile ambient choice", current.commands[ambient].description);
    const saved_commands = current.commands.ptr;
    const saved_system = cfg.system_prompt.ptr;
    const saved_context = cfg.context_prompt.ptr;

    // Selecting the valid configured skill first does not commit it when
    // the same staged generation has a malformed prompt declaration.
    try Fixture.write(tmp.dir, settings_path, "{\"skills\":[\"config/skill-rank.md\"],\"prompts\":[\"../never-stat-precedence.md\"]}");
    try t.expectError(error.InvalidConfiguredPromptPath, applyReload(&live));
    try t.expect(current.commands.ptr == saved_commands);
    try t.expect(cfg.system_prompt.ptr == saved_system and cfg.context_prompt.ptr == saved_context);
    try Fixture.expectPair(&current, a, "project-conventional", "project", false);

    explicit.no_skills = true;
    explicit.no_prompt_templates = true;
    var only_explicit = try resources.Snapshot.load(gpa, io, cwd, profile, explicit);
    defer only_explicit.deinit();
    try t.expectEqual(@as(usize, 2), only_explicit.commands.len);
    try Fixture.expectPair(&only_explicit, a, "explicit-first", "temporary", false);
    try t.expectEqual(@as(usize, 0), Probe.forbidden);
    try t.expectEqualStrings(project_registry, try tmp.dir.readFileAlloc(plain, "work/.pi/packages.json", a, .limited(4096)));
    try t.expectEqualStrings(personal_registry, try tmp.dir.readFileAlloc(plain, "profile/packages.json", a, .limited(4096)));
}

test "trusted project resource reload consumes one settings generation or keeps the last good snapshot" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
            try dir.createDirPath(t.io, std.fs.path.dirname(path) orelse return error.TestUnexpectedResult);
            try dir.writeFile(t.io, .{ .sub_path = path, .data = bytes });
        }

        fn generation(alloc: std.mem.Allocator, key: []const u8, suffix: []const u8) ![]const u8 {
            const Pair = struct { source: []const u8, prompts: []const []const u8 };
            const folder = try std.fmt.allocPrint(alloc, "gen-{s}", .{suffix});
            return std.json.Stringify.valueAlloc(alloc, .{
                .skills = [_][]const u8{try std.fmt.allocPrint(alloc, "{s}/inspect.md", .{folder})},
                .prompts = [_][]const u8{try std.fmt.allocPrint(alloc, "{s}/choice.md", .{folder})},
                .packages = [_]Pair{.{
                    .source = key,
                    .prompts = &.{try std.fmt.allocPrint(alloc, "{s}/package-choice.md", .{folder})},
                }},
            }, .{});
        }

        fn expectGeneration(alloc: std.mem.Allocator, snapshot: *const resources.Snapshot, suffix: []const u8) !void {
            try t.expectEqual(@as(usize, 3), snapshot.commands.len);
            for ([_]struct { command: []const u8, desc: []const u8, origin: []const u8 }{
                .{ .command = "skill:inspect", .desc = "Configured skill ", .origin = "top-level" },
                .{ .command = "choice", .desc = "Configured prompt ", .origin = "top-level" },
                .{ .command = "package-choice", .desc = "Selected package ", .origin = "package" },
            }) |witness| {
                const row = for (snapshot.commands) |command| {
                    if (std.mem.eql(u8, command.name, witness.command)) break command;
                } else return error.TestUnexpectedResult;
                try t.expectEqualStrings("project", row.sourceInfo.scope);
                try t.expectEqualStrings(witness.origin, row.sourceInfo.origin);
                try t.expectEqualStrings(try std.mem.concat(alloc, u8, &.{ witness.desc, suffix }), row.description);
                const invocation = try std.fmt.allocPrint(alloc, "/{s}", .{witness.command});
                const expanded = (try snapshot.expand(alloc, invocation, "offline", "fixture")) orelse return error.TestUnexpectedResult;
                try t.expect(std.mem.indexOf(u8, expanded, try std.mem.concat(alloc, u8, &.{ "body-", suffix })) != null);
            }
        }
    };

    const Swap = struct {
        // Test-only interleaving: if discovery asks for a second settings
        // read, atomically switch only this owned leaf before the named stat.
        threadlocal var exact_dir: []const u8 = "";
        threadlocal var second_generation: ?[]const u8 = null;
        threadlocal var reads: usize = 0;
        threadlocal var replaced: bool = false;
        threadlocal var forbidden: usize = 0;

        fn replaceSettings(dir: Io.Dir, bytes: []const u8) !void {
            var output = try dir.createFileAtomic(t.io, "settings.json", .{ .replace = true });
            defer output.deinit(t.io);
            try output.file.writePositionalAll(t.io, bytes, 0);
            try output.file.sync(t.io);
            try output.replace(t.io);
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (std.mem.eql(u8, std.fs.path.basename(path), "generation-excluded.md")) {
                forbidden += 1;
                return error.AccessDenied;
            }
            if (!options.follow_symlinks and dir.handle != Io.Dir.cwd().handle and std.mem.eql(u8, path, "settings.json")) {
                var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
                const len = dir.realPath(t.io, &buffer) catch return error.AccessDenied;
                if (std.mem.eql(u8, buffer[0..len], exact_dir)) {
                    reads += 1;
                    if (reads == 2) {
                        const bytes = second_generation orelse return error.AccessDenied;
                        replaceSettings(dir, bytes) catch return error.AccessDenied;
                        replaced = true;
                    }
                }
            }
            return t.io.vtable.dirStatFile(userdata, dir, path, options);
        }

        fn begin(other: ?[]const u8) void {
            reads = 0;
            replaced = false;
            second_generation = other;
        }

        fn one() !void {
            try t.expectEqual(@as(usize, 1), reads);
            try t.expect(!replaced);
            try t.expectEqual(@as(usize, 0), forbidden);
        }
    };

    try tmp.dir.createDirPath(plain, "work/.pi");
    try tmp.dir.createDirPath(plain, "bound-package");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const project = try tmp.dir.realPathFileAlloc(plain, "work/.pi", a);
    const pkg = try tmp.dir.realPathFileAlloc(plain, "bound-package", a);
    const selector = try std.fmt.allocPrint(a, "path:{s}", .{pkg});
    const Record = struct { name: []const u8 = "generation-fixture", path: []const u8 };
    const registry = try std.json.Stringify.valueAlloc(a, [_]Record{.{ .path = pkg }}, .{});
    try Fixture.write(tmp.dir, "work/.pi/packages.json", registry);
    try Fixture.write(
        tmp.dir,
        "bound-package/package.json",
        "{\"name\":\"generation-fixture\",\"pi\":{\"prompts\":[\"gen-a/package-choice.md\",\"gen-b/package-choice.md\",\"generation-excluded.md\"]}}",
    );
    for ([_][]const u8{ "a", "b" }) |suffix| {
        try Fixture.write(
            tmp.dir,
            try std.fmt.allocPrint(a, "work/.pi/gen-{s}/inspect.md", .{suffix}),
            try std.fmt.allocPrint(a, "---\ndescription: Configured skill {s}\n---\nbody-{s}", .{ suffix, suffix }),
        );
        try Fixture.write(
            tmp.dir,
            try std.fmt.allocPrint(a, "work/.pi/gen-{s}/choice.md", .{suffix}),
            try std.fmt.allocPrint(a, "---\ndescription: Configured prompt {s}\n---\nbody-{s}", .{ suffix, suffix }),
        );
        try Fixture.write(
            tmp.dir,
            try std.fmt.allocPrint(a, "bound-package/gen-{s}/package-choice.md", .{suffix}),
            try std.fmt.allocPrint(a, "---\ndescription: Selected package {s}\n---\nbody-{s}", .{ suffix, suffix }),
        );
    }
    const first = try Fixture.generation(a, selector, "a");
    const next = try Fixture.generation(a, selector, "b");
    const Bad = struct { source: []const u8, prompts: bool = false };
    const malformed = try std.json.Stringify.valueAlloc(a, .{
        .skills = [_][]const u8{"gen-a/inspect.md"},
        .prompts = [_][]const u8{"gen-a/choice.md"},
        .packages = [_]Bad{.{ .source = selector }},
    }, .{});
    const leaf = "work/.pi/settings.json";
    try Fixture.write(tmp.dir, leaf, first);

    Swap.exact_dir = project;
    Swap.forbidden = 0;
    defer {
        Swap.exact_dir = "";
        Swap.begin(null);
        Swap.forbidden = 0;
    }
    var table = plain.vtable.*;
    table.dirStatFile = Swap.stat;
    const guarded: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const opts: resources.Options = .{
        .trusted = true,
        .project_package_member_filters = true,
        .no_context_files = true,
        .system_prompt = "one synthetic settings generation",
        .no_default_append_system_prompt = true,
    };
    Swap.begin(next);
    var current = try resources.Snapshot.load(gpa, guarded, cwd, null, opts);
    defer current.deinit();
    try Swap.one();
    try Fixture.expectGeneration(a, &current, "a");

    var owned_system: ?[]u8 = try current.systemPrompt(gpa, null);
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = try gpa.dupe(u8, current.context_prompt);
    defer if (owned_context) |bytes| gpa.free(bytes);
    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var display: ?[]const u8 = null;
    var display_owned = false;
    var live = LiveState{
        .gpa = gpa,
        .io = guarded,
        .cwd = cwd,
        .agent_dir = null,
        .trust_project = true,
        .snapshot = &current,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };
    try Fixture.write(tmp.dir, leaf, next);
    Swap.begin(first);
    const message = try applyReload(&live);
    defer gpa.free(message);
    try t.expectEqualStrings("Reloaded: 0 context file(s), 1 skill(s), 2 template(s)", message);
    try Swap.one();
    try Fixture.expectGeneration(a, &current, "b");

    const commands = current.commands.ptr;
    const system_prompt = cfg.system_prompt.ptr;
    const context_prompt = cfg.context_prompt.ptr;
    try Fixture.write(tmp.dir, leaf, malformed);
    Swap.begin(next);
    try t.expectError(error.InvalidPackagePromptFilter, applyReload(&live));
    try Swap.one();
    try t.expect(commands == current.commands.ptr);
    try t.expect(system_prompt == cfg.system_prompt.ptr and context_prompt == cfg.context_prompt.ptr);
    try Fixture.expectGeneration(a, &current, "b");

    var suppressed = opts;
    suppressed.no_skills = true;
    suppressed.no_prompt_templates = true;
    Swap.begin(null);
    var none = try resources.Snapshot.load(gpa, guarded, cwd, null, suppressed);
    defer none.deinit();
    try t.expectEqual(@as(usize, 0), none.commands.len);
    try t.expectEqual(@as(usize, 0), Swap.reads);
    try t.expectEqual(@as(usize, 0), Swap.forbidden);
    try t.expectEqualStrings(registry, try tmp.dir.readFileAlloc(plain, "work/.pi/packages.json", a, .limited(4096)));
}

test "ordinary trusted project Markdown reload uses one settings generation" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const Fixture = struct {
        fn expectPair(alloc: std.mem.Allocator, snapshot: *const resources.Snapshot, generation: []const u8) !void {
            try t.expectEqual(@as(usize, 1), snapshot.found.len);
            try t.expectEqual(@as(usize, 1), snapshot.templates.len);
            try t.expect(snapshot.found[0].explicit_only);
            try t.expectEqual(@as(usize, 2), snapshot.commands.len);
            for ([_]struct { name: []const u8, description: []const u8 }{
                .{ .name = "skill:joint-inspect", .description = "Joint skill " },
                .{ .name = "joint-choice", .description = "Joint prompt " },
            }) |expected| {
                const item = for (snapshot.commands) |command| {
                    if (std.mem.eql(u8, command.name, expected.name)) break command;
                } else return error.TestUnexpectedResult;
                try t.expectEqualStrings("project", item.sourceInfo.scope);
                try t.expectEqualStrings("top-level", item.sourceInfo.origin);
                try t.expectEqualStrings(try std.mem.concat(alloc, u8, &.{ expected.description, generation }), item.description);
            }
            const skill = (try snapshot.expand(alloc, "/skill:joint-inspect", "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expect(std.mem.indexOf(u8, skill, try std.mem.concat(alloc, u8, &.{ "joint-skill-body-", generation })) != null);
            const prompt = (try snapshot.expand(alloc, "/joint-choice", "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings(try std.mem.concat(alloc, u8, &.{ "joint-prompt-body-", generation }), prompt);
        }
    };

    const Probe = struct {
        const Item = enum { settings, skill, prompt, absent };
        threadlocal var project: []const u8 = "";
        threadlocal var trace: [8]Item = undefined;
        threadlocal var used: usize = 0;
        threadlocal var settings_count: usize = 0;

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            const entry: ?Item = if (std.mem.eql(u8, path, "settings.json"))
                .settings
            else if (std.mem.eql(u8, path, "joint-inspect.md"))
                .skill
            else if (std.mem.eql(u8, path, "joint-choice.md"))
                .prompt
            else if (std.mem.eql(u8, path, "joint-absent.md"))
                .absent
            else
                null;
            if (entry) |item| {
                if (options.follow_symlinks or dir.handle == Io.Dir.cwd().handle or used == trace.len) return error.AccessDenied;
                trace[used] = item;
                used += 1;
                if (item == .settings) {
                    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
                    const len = dir.realPath(t.io, &buffer) catch return error.AccessDenied;
                    if (!std.mem.eql(u8, buffer[0..len], project)) return error.AccessDenied;
                    settings_count += 1;
                    // Fail a duplicate request without interleaving any write.
                    if (settings_count != 1) return error.AccessDenied;
                }
            }
            return t.io.vtable.dirStatFile(userdata, dir, path, options);
        }

        fn begin() void {
            used = 0;
            settings_count = 0;
        }

        fn expectTrace(expected: []const Item) !void {
            try t.expectEqualSlices(Item, expected, trace[0..used]);
        }
    };

    for ([_][]const u8{ "a", "b" }) |generation| {
        const dir = try std.fmt.allocPrint(a, "work/.pi/gen-{s}", .{generation});
        try tmp.dir.createDirPath(plain, dir);
        try tmp.dir.writeFile(plain, .{
            .sub_path = try std.fs.path.join(a, &.{ dir, "joint-inspect.md" }),
            .data = try std.fmt.allocPrint(a, "---\ndescription: Joint skill {s}\n---\njoint-skill-body-{s}", .{ generation, generation }),
        });
        try tmp.dir.writeFile(plain, .{
            .sub_path = try std.fs.path.join(a, &.{ dir, "joint-choice.md" }),
            .data = try std.fmt.allocPrint(a, "---\ndescription: Joint prompt {s}\n---\njoint-prompt-body-{s}", .{ generation, generation }),
        });
    }
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    Probe.project = try tmp.dir.realPathFileAlloc(plain, "work/.pi", a);
    defer {
        Probe.project = "";
        Probe.begin();
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const opts: resources.Options = .{
        .trusted = true,
        .no_context_files = true,
        .system_prompt = "one ordinary fictional project generation",
        .no_default_append_system_prompt = true,
    };
    const settings_path = "work/.pi/settings.json";
    const first = "{\"skills\":[\"gen-a/joint-inspect.md\"],\"prompts\":[\"gen-a/joint-choice.md\"]}";
    const second = "{\"skills\":[\"gen-b/joint-inspect.md\"],\"prompts\":[\"gen-b/joint-choice.md\"]}";
    const pair_trace: []const Probe.Item = &.{ .settings, .skill, .skill, .prompt, .prompt };

    Probe.begin();
    var absent = try resources.Snapshot.load(gpa, io, cwd, null, opts);
    defer absent.deinit();
    try Probe.expectTrace(&.{.settings});
    try t.expectEqual(@as(usize, 0), absent.commands.len);

    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = first });
    Probe.begin();
    var current = try resources.Snapshot.load(gpa, io, cwd, null, opts);
    defer current.deinit();
    try Probe.expectTrace(pair_trace);
    try Fixture.expectPair(a, &current, "a");

    var owned_system: ?[]u8 = try current.systemPrompt(gpa, null);
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = try gpa.dupe(u8, current.context_prompt);
    defer if (owned_context) |bytes| gpa.free(bytes);
    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var display: ?[]const u8 = null;
    var display_owned = false;
    var live = LiveState{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = null,
        .trust_project = true,
        .snapshot = &current,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };
    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = second });
    Probe.begin();
    const report = try applyReload(&live);
    defer gpa.free(report);
    try t.expectEqualStrings("Reloaded: 0 context file(s), 1 skill(s), 1 template(s)", report);
    try Probe.expectTrace(pair_trace);
    try Fixture.expectPair(a, &current, "b");

    var typed = opts;
    typed.project_package_member_filters = true;
    Probe.begin();
    var comparison = try resources.Snapshot.load(gpa, io, cwd, null, typed);
    defer comparison.deinit();
    try Probe.expectTrace(pair_trace);
    try Fixture.expectPair(a, &comparison, "b");

    for ([_]bool{ true, false }) |enable_skill| {
        var one = opts;
        one.no_skills = !enable_skill;
        one.no_prompt_templates = enable_skill;
        Probe.begin();
        var single = try resources.Snapshot.load(gpa, io, cwd, null, one);
        defer single.deinit();
        if (enable_skill) {
            try Probe.expectTrace(&.{ .settings, .skill, .skill });
        } else {
            try Probe.expectTrace(&.{ .settings, .prompt, .prompt });
        }
        try t.expectEqual(@as(usize, 1), single.commands.len);
        try t.expectEqualStrings(if (enable_skill) "skill:joint-inspect" else "joint-choice", single.commands[0].name);
    }

    const old_commands = current.commands.ptr;
    const old_system = cfg.system_prompt.ptr;
    const old_context = cfg.context_prompt.ptr;
    const refusals = [_]struct { data: []const u8, err: anyerror, expected: []const Probe.Item }{
        .{
            .data = "{\"skills\":[\"gen-a/joint-inspect.md\"],\"prompts\":[\"joint-absent.md\"]}",
            .err = error.ConfiguredResourceMissing,
            .expected = &.{ .settings, .skill, .skill, .absent },
        },
        .{
            .data = "{\"skills\":[\"gen-a/joint-inspect.md\"],\"prompts\":false}",
            .err = error.InvalidConfiguredPromptList,
            .expected = &.{ .settings, .skill, .skill },
        },
        .{
            .data = "{\"skills\":false,\"prompts\":false}",
            .err = error.InvalidConfiguredSkillList,
            .expected = &.{.settings},
        },
    };
    for (refusals) |item| {
        try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = item.data });
        Probe.begin();
        try t.expectError(item.err, applyReload(&live));
        try Probe.expectTrace(item.expected);
        try t.expect(current.commands.ptr == old_commands);
        try t.expect(cfg.system_prompt.ptr == old_system and cfg.context_prompt.ptr == old_context);
        try Fixture.expectPair(a, &current, "b");
    }

    var disabled = opts;
    disabled.no_skills = true;
    disabled.no_prompt_templates = true;
    Probe.begin();
    var neither = try resources.Snapshot.load(gpa, io, cwd, null, disabled);
    defer neither.deinit();
    try Probe.expectTrace(&.{});
    try t.expectEqual(@as(usize, 0), neither.commands.len);
}

test "foreground reload skips a fully denied typed package before any root or manifest probe" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    const package_mod = @import("packages.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const Probe = struct {
        const Entity = enum { root, manifest, denied_member, viable_member };
        const Operation = enum { stat, open_dir, open_file };
        threadlocal var bound: []const u8 = "";
        threadlocal var permit_root = false;
        threadlocal var permit_member = false;
        threadlocal var hits: [4][3]usize = .{.{ 0, 0, 0 }} ** 4;

        fn classify(dir: Io.Dir, path: []const u8) ?Entity {
            const leaf = std.fs.path.basename(path);
            if (std.mem.eql(u8, leaf, "owned-viability-shared")) return .root;
            if (std.mem.eql(u8, leaf, "deny-viability-skill.md") or std.mem.eql(u8, leaf, "deny-viability-prompt.md")) return .denied_member;
            if (std.mem.eql(u8, leaf, "viable-keep.md")) return .viable_member;
            if (!std.mem.eql(u8, leaf, "package.json")) return null;
            if (std.fs.path.isAbsolute(path)) {
                return if (std.mem.eql(u8, std.fs.path.dirname(path) orelse "", bound)) .manifest else null;
            }
            if (dir.handle == Io.Dir.cwd().handle) return null;
            var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
            const used = dir.realPath(t.io, &buffer) catch return null;
            return if (std.mem.eql(u8, buffer[0..used], bound)) .manifest else null;
        }

        fn note(dir: Io.Dir, path: []const u8, operation: Operation) bool {
            const subject = classify(dir, path) orelse return true;
            hits[@intFromEnum(subject)][@intFromEnum(operation)] += 1;
            return switch (subject) {
                .root, .manifest => permit_root,
                .denied_member => false,
                .viable_member => permit_member,
            };
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (!note(dir, path, .stat)) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, options);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (!note(dir, path, .open_dir)) return error.AccessDenied;
            return t.io.vtable.dirOpenDir(userdata, dir, path, options);
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (!note(dir, path, .open_file)) return error.AccessDenied;
            return t.io.vtable.dirOpenFile(userdata, dir, path, options);
        }

        fn begin(root_allowed: bool, member_allowed: bool) void {
            hits = .{.{ 0, 0, 0 }} ** 4;
            permit_root = root_allowed;
            permit_member = member_allowed;
        }

        fn expect(checked_root: bool, checked_member: bool) !void {
            const root: [3]usize = if (checked_root) .{ 1, 1, 0 } else .{ 0, 0, 0 };
            const manifest: [3]usize = if (checked_root) .{ 1, 0, 1 } else .{ 0, 0, 0 };
            const member: [3]usize = if (checked_member) .{ 2, 0, 1 } else .{ 0, 0, 0 };
            try t.expectEqualSlices(usize, &root, &hits[@intFromEnum(Entity.root)]);
            try t.expectEqualSlices(usize, &manifest, &hits[@intFromEnum(Entity.manifest)]);
            try t.expectEqualSlices(usize, &.{ 0, 0, 0 }, &hits[@intFromEnum(Entity.denied_member)]);
            try t.expectEqualSlices(usize, &member, &hits[@intFromEnum(Entity.viable_member)]);
        }
    };

    const Fixture = struct {
        fn write(dir: Io.Dir, sub_path: []const u8, data: []const u8) !void {
            try dir.createDirPath(t.io, std.fs.path.dirname(sub_path) orelse return error.TestUnexpectedResult);
            try dir.writeFile(t.io, .{ .sub_path = sub_path, .data = data });
        }

        fn policy(alloc: std.mem.Allocator, key: []const u8, skill_list: []const []const u8, prompt_list: ?[]const []const u8) ![]const u8 {
            const Filter = struct {
                source: []const u8,
                skills: []const []const u8,
                prompts: ?[]const []const u8,
            };
            return std.json.Stringify.valueAlloc(alloc, .{
                .packages = [_]Filter{.{ .source = key, .skills = skill_list, .prompts = prompt_list }},
            }, .{ .emit_null_optional_fields = false });
        }

        fn expectControl(alloc: std.mem.Allocator, snapshot: *const resources.Snapshot, expected: []const u8, count: usize) !void {
            try t.expectEqual(count, snapshot.commands.len);
            try t.expectEqual(@as(usize, 0), snapshot.found.len);
            const body = (try snapshot.expand(alloc, "/control", "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings(expected, body);
        }
    };

    try tmp.dir.createDirPath(plain, "work/.pi/prompts");
    try tmp.dir.createDirPath(plain, "profile");
    try tmp.dir.createDirPath(plain, "owned-viability-shared/prompts");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const shared = try tmp.dir.realPathFileAlloc(plain, "owned-viability-shared", a);
    const source = try std.fmt.allocPrint(a, "path:{s}", .{shared});

    const personal: package_mod.Package = .{ .name = "viability-fixture", .path = shared };
    var project = personal;
    project.excluded_skills = &.{"skills/deny-viability-skill.md"};
    project.excluded_prompts = &.{"prompts/deny-viability-prompt.md"};
    const project_registry = try std.json.Stringify.valueAlloc(a, [_]package_mod.Package{project}, .{ .emit_null_optional_fields = false });
    const profile_registry = try std.json.Stringify.valueAlloc(a, [_]package_mod.Package{personal}, .{ .emit_null_optional_fields = false });
    try Fixture.write(tmp.dir, "work/.pi/packages.json", project_registry);
    try Fixture.write(tmp.dir, "profile/packages.json", profile_registry);
    const settings = "work/.pi/settings.json";
    const manifest = "owned-viability-shared/package.json";
    const controlled = "work/.pi/prompts/control.md";
    const corrupt_manifest = "{\"name\":\"viability-fixture\",\"pi\":false}";
    const wrong_name = "{\"name\":\"different-owner\",\"pi\":{\"prompts\":[\"prompts/viable-keep.md\"]}}";
    const good_manifest = "{\"name\":\"viability-fixture\",\"pi\":{\"skills\":[\"./skills/deny-viability-skill.md\"],\"prompts\":[\"prompts/deny-viability-prompt.md\",\"prompts/viable-keep.md\"]}}";
    const denied_skills: []const []const u8 = &.{"./skills/deny-viability-skill.md"};
    const denied_prompts: []const []const u8 = &.{"./prompts/deny-viability-prompt.md"};
    const surviving = try Fixture.policy(a, source, denied_skills, &.{ "prompts/deny-viability-prompt.md", "prompts/viable-keep.md" });
    try Fixture.write(tmp.dir, settings, try Fixture.policy(a, source, denied_skills, denied_prompts));
    try Fixture.write(tmp.dir, manifest, corrupt_manifest);
    try Fixture.write(tmp.dir, controlled, "original independent control");
    try Fixture.write(tmp.dir, "owned-viability-shared/prompts/viable-keep.md", "one admitted fictional package prompt");

    Probe.bound = shared;
    Probe.begin(false, false);
    defer {
        Probe.bound = "";
        Probe.begin(false, false);
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    table.dirOpenFile = Probe.openFile;
    const guarded: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const opts: resources.Options = .{
        .trusted = true,
        .project_package_member_filters = true,
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "one fictional fixed system",
    };
    var snapshot = try resources.Snapshot.load(gpa, guarded, cwd, profile, opts);
    defer snapshot.deinit();
    try Probe.expect(false, false);
    try Fixture.expectControl(a, &snapshot, "original independent control", 1);

    var owned_system: ?[]u8 = try snapshot.systemPrompt(gpa, null);
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snapshot.context_prompt);
    defer if (owned_context) |bytes| gpa.free(bytes);
    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var display: ?[]const u8 = null;
    var display_owned = false;
    var live = LiveState{
        .gpa = gpa,
        .io = guarded,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snapshot,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };

    try Fixture.write(tmp.dir, settings, try Fixture.policy(a, source, &.{}, denied_prompts));
    try Fixture.write(tmp.dir, controlled, "refreshed independent control");
    Probe.begin(false, false);
    const ignored = try applyReload(&live);
    defer gpa.free(ignored);
    try t.expectEqualStrings("Reloaded: 0 context file(s), 0 skill(s), 1 template(s)", ignored);
    try Probe.expect(false, false);
    try Fixture.expectControl(a, &snapshot, "refreshed independent control", 1);
    const commands = snapshot.commands.ptr;
    const system_prompt = cfg.system_prompt.ptr;
    const context_prompt = cfg.context_prompt.ptr;

    const attempts = [_]struct { policy_bytes: []const u8, manifest_bytes: []const u8, reason: anyerror }{
        .{ .policy_bytes = surviving, .manifest_bytes = corrupt_manifest, .reason = error.BadPackageManifest },
        .{ .policy_bytes = try Fixture.policy(a, source, denied_skills, null), .manifest_bytes = corrupt_manifest, .reason = error.BadPackageManifest },
        .{ .policy_bytes = surviving, .manifest_bytes = wrong_name, .reason = error.PackageNameChanged },
    };
    for (attempts) |attempt| {
        try Fixture.write(tmp.dir, settings, attempt.policy_bytes);
        try Fixture.write(tmp.dir, manifest, attempt.manifest_bytes);
        Probe.begin(true, false);
        try t.expectError(attempt.reason, applyReload(&live));
        try Probe.expect(true, false);
        try t.expect(snapshot.commands.ptr == commands);
        try t.expect(cfg.system_prompt.ptr == system_prompt and cfg.context_prompt.ptr == context_prompt);
        try Fixture.expectControl(a, &snapshot, "refreshed independent control", 1);
    }

    try Fixture.write(tmp.dir, settings, surviving);
    try Fixture.write(tmp.dir, manifest, good_manifest);
    Probe.begin(true, true);
    const committed = try applyReload(&live);
    defer gpa.free(committed);
    try t.expectEqualStrings("Reloaded: 0 context file(s), 0 skill(s), 2 template(s)", committed);
    try Probe.expect(true, true);
    try Fixture.expectControl(a, &snapshot, "refreshed independent control", 2);
    const selected = for (snapshot.commands) |command| {
        if (std.mem.eql(u8, command.name, "viable-keep")) break command;
    } else return error.TestUnexpectedResult;
    try t.expectEqualStrings("project", selected.sourceInfo.scope);
    try t.expectEqualStrings("package", selected.sourceInfo.origin);
    const body = (try snapshot.expand(a, "/viable-keep", "offline", "fixture")) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings("one admitted fictional package prompt", body);
    try t.expectEqualStrings(project_registry, try tmp.dir.readFileAlloc(plain, "work/.pi/packages.json", a, .limited(4096)));
    try t.expectEqualStrings(profile_registry, try tmp.dir.readFileAlloc(plain, "profile/packages.json", a, .limited(4096)));
}

test "personal Markdown reload uses one profile settings generation and preserves package absence semantics" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const Fixture = struct {
        fn write(dir: Io.Dir, sub_path: []const u8, data: []const u8) !void {
            try dir.createDirPath(t.io, std.fs.path.dirname(sub_path) orelse return error.TestUnexpectedResult);
            try dir.writeFile(t.io, .{ .sub_path = sub_path, .data = data });
        }

        fn generation(alloc: std.mem.Allocator, suffix: []const u8) ![]const u8 {
            return generationForSource(alloc, suffix, "./registered");
        }

        fn generationForSource(alloc: std.mem.Allocator, suffix: []const u8, source: []const u8) ![]const u8 {
            const Members = struct { source: []const u8, prompts: []const []const u8 };
            return std.json.Stringify.valueAlloc(alloc, .{
                .skills = [_][]const u8{try std.fmt.allocPrint(alloc, "gen-{s}/inspect.md", .{suffix})},
                .prompts = [_][]const u8{try std.fmt.allocPrint(alloc, "gen-{s}/choice.md", .{suffix})},
                .packages = [_]Members{.{
                    .source = source,
                    .prompts = &.{try std.fmt.allocPrint(alloc, "gen-{s}/package-pick.md", .{suffix})},
                }},
            }, .{});
        }

        fn body(alloc: std.mem.Allocator, snapshot: *const resources.Snapshot, raw: []const u8, expected: []const u8) !void {
            const expansion = (try snapshot.expand(alloc, raw, "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings(expected, expansion);
        }

        fn expectGeneration(alloc: std.mem.Allocator, snapshot: *const resources.Snapshot, suffix: []const u8) !void {
            try t.expectEqual(@as(usize, 3), snapshot.commands.len);
            for ([_]struct { name: []const u8, marker: []const u8, origin: []const u8 }{
                .{ .name = "skill:inspect", .marker = "Profile skill ", .origin = "top-level" },
                .{ .name = "choice", .marker = "Profile prompt ", .origin = "top-level" },
                .{ .name = "package-pick", .marker = "Personal package ", .origin = "package" },
            }) |expected| {
                const row = for (snapshot.commands) |command| {
                    if (std.mem.eql(u8, command.name, expected.name)) break command;
                } else return error.TestUnexpectedResult;
                try t.expectEqualStrings("user", row.sourceInfo.scope);
                try t.expectEqualStrings(expected.origin, row.sourceInfo.origin);
                try t.expectEqualStrings(try std.mem.concat(alloc, u8, &.{ expected.marker, suffix }), row.description);
            }
            try body(alloc, snapshot, "/choice", try std.mem.concat(alloc, u8, &.{ "profile-body-", suffix }));
            try body(alloc, snapshot, "/package-pick", try std.mem.concat(alloc, u8, &.{ "package-body-", suffix }));
            const skill = (try snapshot.expand(alloc, "/skill:inspect", "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expect(std.mem.indexOf(u8, skill, try std.mem.concat(alloc, u8, &.{ "skill-body-", suffix })) != null);
        }
    };

    const Probe = struct {
        threadlocal var exact_profile: []const u8 = "";
        threadlocal var package_leaf_abs: []const u8 = "";
        threadlocal var on_second: ?[]const u8 = null;
        threadlocal var settings_stats: usize = 0;
        threadlocal var manifest_stats: usize = 0;
        threadlocal var swapped = false;

        fn replaceSettings(dir: Io.Dir, bytes: []const u8) !void {
            var file = try dir.createFileAtomic(t.io, "settings.json", .{ .replace = true });
            defer file.deinit(t.io);
            try file.file.writePositionalAll(t.io, bytes, 0);
            try file.file.sync(t.io);
            try file.replace(t.io);
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (std.mem.eql(u8, path, package_leaf_abs)) manifest_stats += 1;
            if (!options.follow_symlinks and dir.handle != Io.Dir.cwd().handle and std.mem.eql(u8, path, "settings.json")) {
                var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
                const used = dir.realPath(t.io, &buffer) catch return error.AccessDenied;
                if (std.mem.eql(u8, buffer[0..used], exact_profile)) {
                    settings_stats += 1;
                    if (settings_stats == 2) {
                        const other = on_second orelse return error.AccessDenied;
                        replaceSettings(dir, other) catch return error.AccessDenied;
                        swapped = true;
                    }
                }
            }
            return t.io.vtable.dirStatFile(userdata, dir, path, options);
        }

        fn begin(other: ?[]const u8) void {
            settings_stats = 0;
            manifest_stats = 0;
            swapped = false;
            on_second = other;
        }

        fn expect(manifest_count: usize) !void {
            try t.expectEqual(@as(usize, 1), settings_stats);
            try t.expect(!swapped);
            try t.expectEqual(manifest_count, manifest_stats);
        }
    };

    try tmp.dir.createDirPath(plain, "work");
    try tmp.dir.createDirPath(plain, "profile/registered");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const package_root = try tmp.dir.realPathFileAlloc(plain, "profile/registered", a);
    const Row = struct { name: []const u8 = "personal-generation", path: []const u8 };
    const registry = try std.json.Stringify.valueAlloc(a, [_]Row{.{ .path = package_root }}, .{});
    try Fixture.write(tmp.dir, "profile/packages.json", registry);
    try Fixture.write(
        tmp.dir,
        "profile/registered/package.json",
        "{\"name\":\"personal-generation\",\"pi\":{\"prompts\":[\"gen-a/package-pick.md\",\"gen-b/package-pick.md\",\"default-only.md\"]}}",
    );
    try Fixture.write(tmp.dir, "profile/registered/default-only.md", "legacy registered default");
    for ([_][]const u8{ "a", "b" }) |suffix| {
        try Fixture.write(
            tmp.dir,
            try std.fmt.allocPrint(a, "profile/gen-{s}/inspect.md", .{suffix}),
            try std.fmt.allocPrint(a, "---\ndescription: Profile skill {s}\n---\nskill-body-{s}", .{ suffix, suffix }),
        );
        try Fixture.write(
            tmp.dir,
            try std.fmt.allocPrint(a, "profile/gen-{s}/choice.md", .{suffix}),
            try std.fmt.allocPrint(a, "---\ndescription: Profile prompt {s}\n---\nprofile-body-{s}", .{ suffix, suffix }),
        );
        try Fixture.write(
            tmp.dir,
            try std.fmt.allocPrint(a, "profile/registered/gen-{s}/package-pick.md", .{suffix}),
            try std.fmt.allocPrint(a, "---\ndescription: Personal package {s}\n---\npackage-body-{s}", .{ suffix, suffix }),
        );
    }

    const first = try Fixture.generation(a, "a");
    const replacement = try Fixture.generation(a, "b");
    const settings_leaf = "profile/settings.json";
    try Fixture.write(tmp.dir, settings_leaf, first);
    Probe.exact_profile = profile;
    Probe.package_leaf_abs = try std.fs.path.join(a, &.{ package_root, "package.json" });
    defer {
        Probe.exact_profile = "";
        Probe.package_leaf_abs = "";
        Probe.begin(null);
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    const guarded: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const opts: resources.Options = .{
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "one fictional profile snapshot",
    };

    // Under the old per-consumer reads the probe would atomically replace
    // this fixture's one ordinary settings leaf on the second named read.
    Probe.begin(replacement);
    var snapshot = try resources.Snapshot.load(gpa, guarded, cwd, profile, opts);
    defer snapshot.deinit();
    try Probe.expect(1);
    try Fixture.expectGeneration(a, &snapshot, "a");

    var owned_system: ?[]u8 = try snapshot.systemPrompt(gpa, null);
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snapshot.context_prompt);
    defer if (owned_context) |bytes| gpa.free(bytes);
    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var display: ?[]const u8 = null;
    var display_owned = false;
    var live = LiveState{
        .gpa = gpa,
        .io = guarded,
        .cwd = cwd,
        .agent_dir = profile,
        .snapshot = &snapshot,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };

    try Fixture.write(tmp.dir, settings_leaf, replacement);
    Probe.begin(first);
    gpa.free(try applyReload(&live));
    try Probe.expect(1);
    try Fixture.expectGeneration(a, &snapshot, "b");
    const commands = snapshot.commands.ptr;
    const system_prompt = cfg.system_prompt.ptr;
    const context_prompt = cfg.context_prompt.ptr;

    try Fixture.write(
        tmp.dir,
        settings_leaf,
        "{\"skills\":[\"gen-a/inspect.md\"],\"prompts\":[\"gen-a/choice.md\"],\"packages\":[{\"source\":\"./registered\",\"prompts\":false}]}",
    );
    Probe.begin(null);
    try t.expectError(error.InvalidPackagePromptFilter, applyReload(&live));
    try Probe.expect(0);
    try t.expect(snapshot.commands.ptr == commands);
    try t.expect(cfg.system_prompt.ptr == system_prompt and cfg.context_prompt.ptr == context_prompt);
    try Fixture.expectGeneration(a, &snapshot, "b");

    try Fixture.write(tmp.dir, settings_leaf, "{\"skills\":[\"gen-b/inspect.md\"],\"prompts\":[\"gen-b/choice.md\"],\"packages\":[]}");
    Probe.begin(null);
    gpa.free(try applyReload(&live));
    try Probe.expect(0);
    try t.expectEqual(@as(usize, 2), snapshot.commands.len);
    try Fixture.body(a, &snapshot, "/choice", "profile-body-b");
    try t.expect((try snapshot.expand(a, "/package-pick", "offline", "fixture")) == null);

    try Fixture.write(tmp.dir, settings_leaf, "{\"skills\":[\"gen-a/inspect.md\"],\"prompts\":[\"gen-a/choice.md\"]}");
    Probe.begin(null);
    gpa.free(try applyReload(&live));
    try Probe.expect(1);
    try t.expectEqual(@as(usize, 4), snapshot.commands.len);
    try Fixture.body(a, &snapshot, "/choice", "profile-body-a");
    try Fixture.body(a, &snapshot, "/package-pick", "package-body-a");
    try Fixture.body(a, &snapshot, "/default-only", "legacy registered default");

    // A missing settings leaf, like an absent packages key, keeps the
    // personal registrations but contributes no configured Markdown.
    try tmp.dir.deleteFile(plain, settings_leaf);
    Probe.begin(null);
    gpa.free(try applyReload(&live));
    try Probe.expect(1);
    try t.expectEqual(@as(usize, 2), snapshot.commands.len);
    try t.expect((try snapshot.expand(a, "/choice", "offline", "fixture")) == null);
    try Fixture.body(a, &snapshot, "/package-pick", "package-body-a");
    try Fixture.body(a, &snapshot, "/default-only", "legacy registered default");
    try t.expectEqualStrings(registry, try tmp.dir.readFileAlloc(plain, "profile/packages.json", a, .limited(4096)));

    // A literal exact source selects the same admitted package generation.
    const exact = try std.fmt.allocPrint(a, "path:{s}", .{package_root});
    try Fixture.write(tmp.dir, settings_leaf, try Fixture.generationForSource(a, "b", exact));
    Probe.begin(null);
    gpa.free(try applyReload(&live));
    try Probe.expect(1);
    try Fixture.expectGeneration(a, &snapshot, "b");
    const exact_commands = snapshot.commands.ptr;
    const exact_system = cfg.system_prompt.ptr;
    const exact_context = cfg.context_prompt.ptr;

    // The relative branch still uses the native guarded grammar and a
    // refused staging pass cannot replace any part of the exact snapshot.
    try Fixture.write(tmp.dir, settings_leaf, try Fixture.generationForSource(a, "a", "./registered/../registered"));
    Probe.begin(null);
    try t.expectError(error.UnsupportedPackageSelectionSource, applyReload(&live));
    try Probe.expect(0);
    try t.expect(snapshot.commands.ptr == exact_commands);
    try t.expect(cfg.system_prompt.ptr == exact_system and cfg.context_prompt.ptr == exact_context);
    try Fixture.expectGeneration(a, &snapshot, "b");

    try Fixture.write(tmp.dir, settings_leaf, first);
    Probe.begin(null);
    gpa.free(try applyReload(&live));
    try Probe.expect(1);
    try Fixture.expectGeneration(a, &snapshot, "a");
    try t.expectEqualStrings(registry, try tmp.dir.readFileAlloc(plain, "profile/packages.json", a, .limited(4096)));
}

test "foreground typed registration ambiguity refuses before package I/O and keeps last-good" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
            try dir.createDirPath(t.io, std.fs.path.dirname(path) orelse return error.TestUnexpectedResult);
            try dir.writeFile(t.io, .{ .sub_path = path, .data = bytes });
        }

        fn expectTwo(alloc: std.mem.Allocator, snap: *const resources.Snapshot) !void {
            try t.expectEqual(@as(usize, 2), snap.commands.len);
            const expected = [_]struct { name: []const u8, scope: []const u8, body: []const u8 }{
                .{ .name = "project-choice", .scope = "project", .body = "fictional project package" },
                .{ .name = "personal-choice", .scope = "user", .body = "fictional personal package" },
            };
            for (expected) |item| {
                const row = for (snap.commands) |command| {
                    if (std.mem.eql(u8, item.name, command.name)) break command;
                } else return error.TestUnexpectedResult;
                try t.expectEqualStrings(item.scope, row.sourceInfo.scope);
                try t.expectEqualStrings("same-display", row.sourceInfo.source);
                try t.expectEqualStrings("package", row.sourceInfo.origin);
                const invocation = try std.fmt.allocPrint(alloc, "/{s}", .{item.name});
                const body = (try snap.expand(alloc, invocation, "offline", "fixture")) orelse return error.TestUnexpectedResult;
                try t.expectEqualStrings(item.body, body);
            }
        }
    };
    const Probe = struct {
        threadlocal var block_packages = false;
        threadlocal var attempts: usize = 0;

        fn refuse(path: []const u8) bool {
            if (!block_packages) return false;
            const leaf = std.fs.path.basename(path);
            const denied = std.mem.eql(u8, leaf, "owned-personal-identity") or
                std.mem.eql(u8, leaf, "owned-project-identity") or
                std.mem.eql(u8, leaf, "package.json");
            if (denied) attempts += 1;
            return denied;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (refuse(path)) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (refuse(path)) return error.AccessDenied;
            return t.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (refuse(path)) return error.AccessDenied;
            return t.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }
    };
    const project_root = "work/owned-project-identity";
    const personal_root = "profile/owned-personal-identity";
    try Fixture.write(tmp.dir, project_root ++ "/package.json", "{\"name\":\"same-display\",\"pi\":{\"prompts\":[\"prompts/project-choice.md\"]}}");
    try Fixture.write(tmp.dir, personal_root ++ "/package.json", "{\"name\":\"same-display\",\"pi\":{\"prompts\":[\"prompts/personal-choice.md\"]}}");
    try Fixture.write(tmp.dir, project_root ++ "/prompts/project-choice.md", "fictional project package");
    try Fixture.write(tmp.dir, personal_root ++ "/prompts/personal-choice.md", "fictional personal package");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const canonical_project = try tmp.dir.realPathFileAlloc(plain, project_root, a);
    const canonical_personal = try tmp.dir.realPathFileAlloc(plain, personal_root, a);
    const Row = struct { name: []const u8, path: []const u8 };
    const project: Row = .{ .name = "same-display", .path = canonical_project };
    const personal: Row = .{ .name = "same-display", .path = canonical_personal };
    const registry_path = "profile/packages.json";
    const policy_path = "profile/settings.json";
    const ordinary_registry = try std.json.Stringify.valueAlloc(a, [_]Row{personal}, .{});
    try Fixture.write(tmp.dir, "work/.pi/packages.json", try std.json.Stringify.valueAlloc(a, [_]Row{project}, .{}));
    try Fixture.write(tmp.dir, registry_path, ordinary_registry);
    const Exact = struct { source: []const u8, prompts: []const []const u8 = &.{"prompts/personal-choice.md"} };
    const exact = try std.json.Stringify.valueAlloc(a, .{
        .packages = [_]Exact{.{ .source = try std.fmt.allocPrint(a, "path:{s}", .{canonical_personal}) }},
    }, .{});
    const relative = "{\"packages\":[{\"source\":\"./owned-personal-identity\",\"prompts\":[\"prompts/personal-choice.md\"]}]}";
    try Fixture.write(tmp.dir, policy_path, exact);

    Probe.block_packages = false;
    Probe.attempts = 0;
    defer {
        Probe.block_packages = false;
        Probe.attempts = 0;
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const opts: resources.Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "fixed fictional system",
    };
    var snapshot = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
    defer snapshot.deinit();
    try Fixture.expectTwo(a, &snapshot);

    var owned_system: ?[]u8 = try snapshot.systemPrompt(gpa, null);
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snapshot.context_prompt);
    defer if (owned_context) |bytes| gpa.free(bytes);
    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var display: ?[]const u8 = null;
    var display_owned = false;
    var live = LiveState{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snapshot,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };

    if (comptime @import("builtin").os.tag == .windows) {
        // Only the synthetic registry spelling changes. The test never
        // creates a link, opens the alternate path or infers its identity.
        const alternate = try a.dupe(u8, canonical_personal);
        const split = std.mem.lastIndexOfScalar(u8, alternate, std.fs.path.sep_str[0]) orelse return error.TestUnexpectedResult;
        alternate[split] = '/';
        try t.expect(!std.mem.eql(u8, alternate, canonical_personal));
        const edited_registry = try std.json.Stringify.valueAlloc(a, [_]Row{
            personal, .{ .name = "different-registry-name", .path = alternate },
        }, .{});
        try Fixture.write(tmp.dir, registry_path, edited_registry);

        // The exact spelling remains positively usable, even while a second
        // spelling exists. The independent same-display project row survives.
        gpa.free(try applyReload(&live));
        try Fixture.expectTwo(a, &snapshot);
        const commands = snapshot.commands.ptr;
        const system_prompt = cfg.system_prompt.ptr;
        const context_prompt = cfg.context_prompt.ptr;
        try Fixture.write(tmp.dir, policy_path, relative);
        Probe.block_packages = true;
        try t.expectError(error.AmbiguousTypedPackageSelection, applyReload(&live));
        try t.expectError(error.AmbiguousTypedPackageSelection, resources.Snapshot.load(gpa, io, cwd, profile, opts));
        try t.expectEqual(@as(usize, 0), Probe.attempts);
        try t.expect(snapshot.commands.ptr == commands);
        try t.expect(cfg.system_prompt.ptr == system_prompt and cfg.context_prompt.ptr == context_prompt);
        try Fixture.expectTwo(a, &snapshot);

        Probe.block_packages = false;
        try Fixture.write(tmp.dir, policy_path, exact);
        gpa.free(try applyReload(&live));
        try Fixture.expectTwo(a, &snapshot);
        try t.expectEqualStrings(edited_registry, try tmp.dir.readFileAlloc(plain, registry_path, a, .limited(4096)));
    } else {
        // The existing native relative selector still applies when there is
        // just one distinct matching registration.
        try Fixture.write(tmp.dir, policy_path, relative);
        gpa.free(try applyReload(&live));
        try Fixture.expectTwo(a, &snapshot);
        try t.expectEqualStrings(ordinary_registry, try tmp.dir.readFileAlloc(plain, registry_path, a, .limited(4096)));
    }
}

test "trusted project relative package policy selects only the exact registered project root across reload" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const Fixture = struct {
        const Pick = struct { source: []const u8, prompts: []const []const u8 };

        fn write(dir: Io.Dir, sub_path: []const u8, bytes: []const u8) !void {
            try dir.createDirPath(t.io, std.fs.path.dirname(sub_path) orelse return error.TestUnexpectedResult);
            try dir.writeFile(t.io, .{ .sub_path = sub_path, .data = bytes });
        }

        fn settings(alloc: std.mem.Allocator, picks: []const Pick) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{ .packages = picks }, .{});
        }

        fn choice(snapshot: *const resources.Snapshot, name: []const u8) !resources.Command {
            for (snapshot.commands) |command| {
                if (std.mem.eql(u8, command.name, name)) return command;
            }
            return error.TestUnexpectedResult;
        }

        fn expectReview(alloc: std.mem.Allocator, snapshot: *const resources.Snapshot, description: []const u8, expected: []const u8) !void {
            try t.expectEqual(@as(usize, 2), snapshot.commands.len);
            const reviewer = try choice(snapshot, "review");
            try t.expectEqualStrings("project", reviewer.sourceInfo.scope);
            try t.expectEqualStrings("relative-fixture", reviewer.sourceInfo.source);
            try t.expectEqualStrings(description, reviewer.description);
            const review = (try snapshot.expand(alloc, "/review", "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings(expected, review);
            const personal = try choice(snapshot, "personal-prompt");
            try t.expectEqualStrings("user", personal.sourceInfo.scope);
        }
    };
    const Probe = struct {
        threadlocal var reject_package_io = false;
        threadlocal var attempts: usize = 0;

        fn refuses(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            const denies = std.mem.eql(u8, leaf, "unregistered-fixture") or
                (reject_package_io and (std.mem.eql(u8, leaf, "local-package") or
                    std.mem.eql(u8, leaf, "personal-only") or std.mem.eql(u8, leaf, "package.json")));
            if (denies) attempts += 1;
            return denies;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }
    };

    const local_package = "work/vendor/local-package";
    const personal_package = "work/vendor/personal-only";
    const unregistered_package = "work/vendor/unregistered-fixture";
    try Fixture.write(
        tmp.dir,
        local_package ++ "/package.json",
        "{\"name\":\"relative-fixture\",\"pi\":{\"prompts\":[\"first/review.md\",\"later/review.md\",\"ordinary.md\"]}}",
    );
    try Fixture.write(tmp.dir, local_package ++ "/first/review.md", "---\ndescription: First project review\n---\nfirst fictional body");
    try Fixture.write(tmp.dir, local_package ++ "/later/review.md", "---\ndescription: Later project review\n---\nlater fictional body");
    try Fixture.write(tmp.dir, local_package ++ "/ordinary.md", "Legacy package selection also admits this.");
    try Fixture.write(tmp.dir, personal_package ++ "/package.json", "{\"name\":\"personal-only\",\"pi\":{\"prompts\":[\"personal-prompt.md\"]}}");
    try Fixture.write(tmp.dir, personal_package ++ "/personal-prompt.md", "Only the personal registry admits this.");
    try Fixture.write(tmp.dir, unregistered_package ++ "/package.json", "Unregistered and must stay unread.");
    try tmp.dir.createDirPath(plain, "profile");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const local = try tmp.dir.realPathFileAlloc(plain, local_package, a);
    const personal = try tmp.dir.realPathFileAlloc(plain, personal_package, a);
    const unregistered = try tmp.dir.realPathFileAlloc(plain, unregistered_package, a);

    const Row = struct { name: []const u8, path: []const u8 };
    const project_bytes = try std.json.Stringify.valueAlloc(a, [_]Row{.{ .name = "relative-fixture", .path = local }}, .{});
    const personal_bytes = try std.json.Stringify.valueAlloc(a, [_]Row{.{ .name = "personal-only", .path = personal }}, .{});
    try Fixture.write(tmp.dir, "work/.pi/packages.json", project_bytes);
    try Fixture.write(tmp.dir, "profile/packages.json", personal_bytes);
    const settings_path = "work/.pi/settings.json";
    const exact = try std.fmt.allocPrint(a, "path:{s}", .{local});
    const unknown_absolute = try std.fmt.allocPrint(a, "path:{s}", .{unregistered});
    const relative = "./vendor/local-package";
    const absolute_first = try Fixture.settings(a, &.{
        .{ .source = exact, .prompts = &.{"first/review.md"} },
        .{ .source = unknown_absolute, .prompts = &.{"unopened.md"} },
    });
    try Fixture.write(tmp.dir, settings_path, absolute_first);

    Probe.reject_package_io = false;
    Probe.attempts = 0;
    defer {
        Probe.reject_package_io = false;
        Probe.attempts = 0;
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const opts: resources.Options = .{
        .trusted = true,
        .project_package_member_filters = true,
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "fixture-only system prompt",
    };
    var snap = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
    defer snap.deinit();
    try Fixture.expectReview(a, &snap, "First project review", "first fictional body");
    const first_path = try a.dupe(u8, (try Fixture.choice(&snap, "review")).sourceInfo.path);
    try t.expectEqual(@as(usize, 0), Probe.attempts);

    var owned_system: ?[]u8 = try snap.systemPrompt(gpa, null);
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snap.context_prompt);
    defer if (owned_context) |bytes| gpa.free(bytes);
    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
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
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };
    try Fixture.write(tmp.dir, settings_path, try Fixture.settings(a, &.{.{ .source = relative, .prompts = &.{"first/review.md"} }}));
    gpa.free(try applyReload(&live));
    try Fixture.expectReview(a, &snap, "First project review", "first fictional body");
    try t.expectEqualStrings(first_path, (try Fixture.choice(&snap, "review")).sourceInfo.path);
    const later = try Fixture.settings(a, &.{.{ .source = relative, .prompts = &.{"later/review.md"} }});
    try Fixture.write(tmp.dir, settings_path, later);
    gpa.free(try applyReload(&live));
    try Fixture.expectReview(a, &snap, "Later project review", "later fictional body");
    const retained_commands = snap.commands.ptr;
    const retained_system = cfg.system_prompt.ptr;
    const retained_context = cfg.context_prompt.ptr;

    const negatives = [_]struct { picks: []const Fixture.Pick, failure: anyerror }{
        .{ .picks = &.{.{ .source = "./vendor/../local-package", .prompts = &.{} }}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .picks = &.{.{ .source = "./vendor/unregistered-fixture", .prompts = &.{} }}, .failure = error.UnregisteredProjectPackageMemberSource },
        .{ .picks = &.{.{ .source = "./vendor/personal-only", .prompts = &.{} }}, .failure = error.UnregisteredProjectPackageMemberSource },
        .{
            .picks = &.{ .{ .source = exact, .prompts = &.{} }, .{ .source = relative, .prompts = &.{} } },
            .failure = error.DuplicateProjectPackageMemberSource,
        },
    };
    Probe.reject_package_io = true;
    for (negatives) |negative| {
        try Fixture.write(tmp.dir, settings_path, try Fixture.settings(a, negative.picks));
        try t.expectError(negative.failure, applyReload(&live));
        try t.expectEqual(@as(usize, 0), Probe.attempts);
        try t.expect(snap.commands.ptr == retained_commands);
        try t.expect(cfg.system_prompt.ptr == retained_system and cfg.context_prompt.ptr == retained_context);
        try Fixture.expectReview(a, &snap, "Later project review", "later fictional body");
    }

    // The option remains explicit and cannot act without project trust.
    Probe.reject_package_io = false;
    try Fixture.write(tmp.dir, settings_path, later);
    var legacy = opts;
    legacy.project_package_member_filters = false;
    var untouched = try resources.Snapshot.load(gpa, io, cwd, profile, legacy);
    defer untouched.deinit();
    try t.expectEqual(@as(usize, 3), untouched.commands.len);
    try t.expectEqualStrings("project", (try Fixture.choice(&untouched, "ordinary")).sourceInfo.scope);
    var no_trust = opts;
    no_trust.trusted = false;
    var personal_only = try resources.Snapshot.load(gpa, io, cwd, profile, no_trust);
    defer personal_only.deinit();
    try t.expectEqual(@as(usize, 1), personal_only.commands.len);
    try t.expectEqualStrings("user", (try Fixture.choice(&personal_only, "personal-prompt")).sourceInfo.scope);

    try t.expectEqual(@as(usize, 0), Probe.attempts);
    try t.expectEqualStrings(project_bytes, try tmp.dir.readFileAlloc(plain, "work/.pi/packages.json", a, .limited(4096)));
    try t.expectEqualStrings(personal_bytes, try tmp.dir.readFileAlloc(plain, "profile/packages.json", a, .limited(4096)));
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

test "reload refuses a lost bare explicit prompt directory and keeps the last good command" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var text_arena = std.heap.ArenaAllocator.init(gpa);
    defer text_arena.deinit();
    const a = text_arena.allocator();

    const dir = "held-templates";
    const leaf = dir ++ "/choice.md";
    try tmp.dir.createDirPath(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = leaf, .data = "fictional original $1" });
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const admitted_path = try std.fs.path.join(a, &.{ cwd, dir, "choice.md" });
    const opts: resources.Options = .{
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .no_skills = true,
        .no_prompt_templates = true,
        .template_args = &.{dir},
        .system_prompt = "Fictional system input.",
    };

    var snap = try resources.Snapshot.load(gpa, io, cwd, null, opts);
    defer snap.deinit();
    var owned_system: ?[]u8 = try snap.systemPrompt(gpa, null);
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snap.context_prompt);
    defer if (owned_context) |bytes| gpa.free(bytes);
    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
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
    try t.expectEqual(@as(usize, 1), snap.bare_template_paths.len);
    try t.expectEqualStrings(dir, snap.bare_template_paths[0]);
    try t.expect((try snap.initialTemplate(a, dir, "", "")) == null);
    try t.expectEqual(@as(usize, 1), snap.commands.len);
    try t.expectEqualStrings(admitted_path, snap.commands[0].sourceInfo.path);
    try t.expectEqualStrings("fictional original kept", try expand(&live, a, "/choice kept", "fixture-provider"));

    const last_commands = snap.commands.ptr;
    const last_system = cfg.system_prompt.ptr;
    const last_context = cfg.context_prompt.ptr;
    try tmp.dir.deleteTree(io, dir);
    for ([_]bool{ false, true }) |as_file| {
        if (as_file) try tmp.dir.writeFile(io, .{ .sub_path = dir, .data = "not a directory" });
        try t.expectError(error.NoResourcesAtPath, applyReload(&live));
        try t.expect(snap.commands.ptr == last_commands);
        try t.expect(cfg.system_prompt.ptr == last_system and cfg.context_prompt.ptr == last_context);
        try t.expectEqualStrings(admitted_path, snap.commands[0].sourceInfo.path);
        try t.expectEqualStrings("fictional original kept", try expand(&live, a, "/choice kept", "fixture-provider"));
    }

    try tmp.dir.deleteFile(io, dir);
    try tmp.dir.createDirPath(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = leaf, .data = "fictional replacement $1" });
    const status = try applyReload(&live);
    defer gpa.free(status);
    try t.expectEqualStrings("Reloaded: 0 context file(s), 0 skill(s), 1 template(s)", status);
    try t.expectEqual(@as(usize, 1), snap.bare_template_paths.len);
    try t.expectEqualStrings(dir, snap.bare_template_paths[0]);
    try t.expectEqual(@as(usize, 1), snap.commands.len);
    try t.expectEqualStrings(admitted_path, snap.commands[0].sourceInfo.path);
    try t.expectEqualStrings("fictional replacement refreshed", try expand(&live, a, "/choice refreshed", "fixture-provider"));
}

test "legacy explicit sibling resource directories keep the first admitted names across reload" {
    const t = std.testing;
    const plain = t.io;
    const gpa = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(plain, &root_buf)];
    const cwd = try std.fs.path.join(a, &.{ root, "child" });
    const profile = try std.fs.path.join(a, &.{ root, "profile" });
    const names = [_][]const u8{
        "first-skills",
        "other-skills",
        "first-prompts",
        "other-prompts",
        "empty",
        "reserved",
    };
    var siblings: [names.len][]const u8 = undefined;
    for (names, &siblings) |name, *path| {
        try tmp.dir.createDirPath(plain, name);
        path.* = try std.fs.path.join(a, &.{ root, name });
    }
    try tmp.dir.createDirPath(plain, "child/.pi/rules");
    try tmp.dir.createDirPath(plain, "profile/prompts");

    const skill_file = "first-skills/entry.md";
    const prompt_file = "first-prompts/choice.md";
    const other_prompt_file = "other-prompts/choice.md";
    try tmp.dir.writeFile(plain, .{ .sub_path = skill_file, .data = "---\nname: inspect\ndescription: first sibling skill\n---\nfirst sibling skill body" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "other-skills/entry.md", .data = "---\nname: inspect\ndescription: later sibling skill\n---\nlater sibling skill body" });
    try tmp.dir.writeFile(plain, .{ .sub_path = prompt_file, .data = "---\ndescription: first sibling prompt\n---\nfirst sibling prompt body" });
    try tmp.dir.writeFile(plain, .{ .sub_path = other_prompt_file, .data = "---\ndescription: later sibling prompt\n---\nlater sibling prompt body" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "reserved/session.md", .data = "fictional reserved-only sibling" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "child/.pi/settings.json", .data = "{\"skills\":[\"rules/ambient.md\"]}" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "child/.pi/rules/ambient.md", .data = "---\nname: configured-project\ndescription: fictional configured project skill\n---\nconfigured" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/prompts/conventional-profile.md", .data = "fictional conventional profile prompt" });

    const Probe = struct {
        threadlocal var roots: [6][]const u8 = [_][]const u8{""} ** 6;
        threadlocal var opens: [6]usize = [_]usize{0} ** 6;
        threadlocal var refuse: ?usize = null;
        threadlocal var forbidden: usize = 0;

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (!opts.follow_symlinks and opts.iterate) {
                for (roots, 0..) |candidate, index| {
                    if (!std.mem.eql(u8, candidate, path)) continue;
                    opens[index] += 1;
                    if (refuse) |blocked| {
                        if (blocked == index) return error.AccessDenied;
                    }
                    return std.testing.io.vtable.dirOpenDir(userdata, dir, path, opts);
                }
            }
            forbidden += 1;
            return error.AccessDenied;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (!opts.follow_symlinks) {
                for ([_][]const u8{ "entry.md", "choice.md", "session.md", ".gitignore", ".ignore", ".fdignore" }) |leaf| {
                    if (std.mem.eql(u8, path, leaf)) return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
                }
            }
            forbidden += 1;
            return error.AccessDenied;
        }

        fn reset(blocked: ?usize) void {
            opens = [_]usize{0} ** 6;
            refuse = blocked;
            forbidden = 0;
        }

        fn expectScans(expected: [6]usize) !void {
            try t.expectEqualSlices(usize, &expected, &opens);
            try t.expectEqual(@as(usize, 0), forbidden);
        }

        fn expectSelection(alloc: std.mem.Allocator, snapshot: *const resources.Snapshot, expected_paths: [2][]const u8, refreshed: bool) !void {
            try t.expectEqual(@as(usize, 2), snapshot.commands.len);
            try t.expectEqual(@as(usize, 1), snapshot.found.len);
            try t.expectEqual(@as(usize, 1), snapshot.templates.len);
            try t.expectEqualStrings("skill:inspect", snapshot.commands[0].name);
            try t.expectEqualStrings("choice", snapshot.commands[1].name);
            for (snapshot.commands, expected_paths) |command, expected_path| {
                try t.expectEqualStrings(expected_path, command.sourceInfo.path);
                try t.expectEqualStrings("temporary", command.sourceInfo.scope);
            }
            try t.expectEqualStrings(if (refreshed) "refreshed sibling skill" else "first sibling skill", snapshot.commands[0].description);
            try t.expectEqualStrings(if (refreshed) "refreshed sibling prompt" else "first sibling prompt", snapshot.commands[1].description);
            try t.expect(std.mem.endsWith(u8, snapshot.found[0].content, if (refreshed) "refreshed sibling skill body" else "first sibling skill body"));
            const expanded = (try snapshot.expand(alloc, "/choice", "fixture-model", "fixture-provider")) orelse return error.TestUnexpectedResult;
            defer alloc.free(expanded);
            try t.expectEqualStrings(if (refreshed) "refreshed sibling prompt body" else "first sibling prompt body", expanded);
        }
    };
    Probe.roots = siblings;
    defer {
        Probe.roots = [_][]const u8{""} ** 6;
        Probe.reset(null);
    }
    var table = plain.vtable.*;
    table.dirOpenDir = Probe.openDir;
    table.dirStatFile = Probe.stat;
    const guarded: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const opts: resources.Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_skills = true,
        .no_prompt_templates = true,
        .system_prompt = "fictional fixed system",
        .no_default_append_system_prompt = true,
        .skill_args = &.{ "../first-skills", siblings[1], "../first-skills" },
        .template_args = &.{ siblings[2], "../other-prompts", siblings[2] },
    };
    const expected_paths = [2][]const u8{
        try std.fs.path.join(a, &.{ siblings[0], "entry.md" }),
        try std.fs.path.join(a, &.{ siblings[2], "choice.md" }),
    };
    Probe.reset(null);
    var snapshot = try resources.Snapshot.load(gpa, guarded, cwd, profile, opts);
    defer snapshot.deinit();
    try Probe.expectSelection(gpa, &snapshot, expected_paths, false);
    // Identical marked prompt arguments share one successful admission per snapshot.
    try Probe.expectScans(.{ 2, 1, 1, 1, 0, 0 });

    // Both ambient controls are genuinely selected without the two flags.
    // This comparison uses the same owned profile and approved project.
    var unfiltered = opts;
    unfiltered.no_skills = false;
    unfiltered.no_prompt_templates = false;
    var ambient = try resources.Snapshot.load(gpa, plain, cwd, profile, unfiltered);
    defer ambient.deinit();
    try t.expectEqual(@as(usize, 4), ambient.commands.len);
    for ([_][]const u8{ "skill:configured-project", "conventional-profile" }) |name| {
        for (ambient.commands) |command| {
            if (std.mem.eql(u8, command.name, name)) break;
        } else return error.TestUnexpectedResult;
    }

    var cfg = agent_loop.AgentConfig{};
    var owned_system: ?[]u8 = null;
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = null;
    defer if (owned_context) |bytes| gpa.free(bytes);
    var display: ?[]const u8 = null;
    var display_owned = false;
    var live = LiveState{
        .gpa = gpa,
        .io = guarded,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snapshot,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };
    try tmp.dir.writeFile(plain, .{ .sub_path = skill_file, .data = "---\nname: inspect\ndescription: refreshed sibling skill\n---\nrefreshed sibling skill body" });
    try tmp.dir.writeFile(plain, .{ .sub_path = prompt_file, .data = "---\ndescription: refreshed sibling prompt\n---\nrefreshed sibling prompt body" });
    Probe.reset(null);
    const status = try applyReload(&live);
    defer gpa.free(status);
    try t.expectEqualStrings("Reloaded: 0 context file(s), 1 skill(s), 1 template(s)", status);
    try Probe.expectSelection(gpa, &snapshot, expected_paths, true);
    try Probe.expectScans(.{ 2, 1, 1, 1, 0, 0 });

    var unavailable = opts;
    unavailable.skill_args = &.{ "../first-skills", "../empty" };
    unavailable.template_args = &.{};
    Probe.reset(null);
    try t.expectError(error.NoResourcesAtPath, resources.Snapshot.load(gpa, guarded, cwd, profile, unavailable));
    try Probe.expectScans(.{ 1, 0, 0, 0, 1, 0 });
    unavailable.skill_args = &.{};
    unavailable.template_args = &.{ "../first-prompts", "../reserved" };
    Probe.reset(null);
    try t.expectError(error.NoResourcesAtPath, resources.Snapshot.load(gpa, guarded, cwd, profile, unavailable));
    try Probe.expectScans(.{ 0, 0, 1, 0, 0, 1 });

    const last_catalog = snapshot.commands.ptr;
    const last_system = cfg.system_prompt.ptr;
    const last_context = cfg.context_prompt.ptr;
    Probe.reset(3);
    try t.expectError(error.AccessDenied, applyReload(&live));
    try Probe.expectScans(.{ 2, 1, 1, 1, 0, 0 });
    try t.expect(snapshot.commands.ptr == last_catalog);
    try t.expect(cfg.system_prompt.ptr == last_system and cfg.context_prompt.ptr == last_context);
    try Probe.expectSelection(gpa, &snapshot, expected_paths, true);

    try tmp.dir.deleteFile(plain, other_prompt_file);
    Probe.reset(null);
    try t.expectError(error.NoResourcesAtPath, applyReload(&live));
    try Probe.expectScans(.{ 2, 1, 1, 1, 0, 0 });
    try t.expect(snapshot.commands.ptr == last_catalog);
    try t.expect(cfg.system_prompt.ptr == last_system and cfg.context_prompt.ptr == last_context);
    try Probe.expectSelection(gpa, &snapshot, expected_paths, true);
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

        const context_names = [_][]const u8{
            "AGENTS.override.md",
            "AGENTS.md",
            "AGENTS.MD",
            "CLAUDE.md",
            "CLAUDE.MD",
        };
        const Leaf = struct { scope: usize, index: usize };
        const Ordered = struct {
            wanted_stats: [2]usize,
            wanted_open: [2]?usize,
            allow_profile: bool = true,
            deny_project_open: bool = false,
            seen_stats: [2]usize = .{ 0, 0 },
            seen_open: [2]?usize = .{ null, null },
        };
        threadlocal var ordered: ?Ordered = null;

        fn leafIn(path: []const u8, prefix: []const u8, scope: usize) ?Leaf {
            if (!std.mem.startsWith(u8, path, prefix)) return null;
            const leaf = path[prefix.len..];
            for (context_names, 0..) |name, index| {
                if (std.mem.eql(u8, leaf, name)) return .{ .scope = scope, .index = index };
            }
            return null;
        }

        fn orderedLeaf(path: []const u8) ?Leaf {
            if (leafIn(path, project_prefix, 1)) |leaf| return leaf;
            return leafIn(path, owned_prefix, 0);
        }

        fn permitProfile(path: []const u8, phase: *const Ordered) bool {
            if (!phase.allow_profile) return false;
            const leaf = leafIn(path, profile_prefix, 0) orelse return false;
            return leaf.index == 0;
        }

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
            if (ordered) |*phase| {
                if (orderedLeaf(path)) |leaf| {
                    const index = phase.seen_stats[leaf.scope];
                    if (opts.follow_symlinks or index != leaf.index or index >= phase.wanted_stats[leaf.scope]) {
                        forbidden += 1;
                        return error.AccessDenied;
                    }
                    phase.seen_stats[leaf.scope] += 1;
                    return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
                }
                if (std.mem.startsWith(u8, path, owned_prefix) and !permitProfile(path, phase)) {
                    forbidden += 1;
                    return error.AccessDenied;
                }
            }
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
            if (ordered) |*phase| {
                if (orderedLeaf(path)) |leaf| {
                    if (phase.seen_open[leaf.scope] != null or phase.wanted_open[leaf.scope] == null or
                        phase.wanted_open[leaf.scope].? != leaf.index or phase.seen_stats[leaf.scope] <= leaf.index)
                    {
                        forbidden += 1;
                        return error.AccessDenied;
                    }
                    phase.seen_open[leaf.scope] = leaf.index;
                    if (leaf.scope == 1 and phase.deny_project_open) return error.AccessDenied;
                    return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
                }
                if (std.mem.startsWith(u8, path, owned_prefix) and !permitProfile(path, phase)) {
                    forbidden += 1;
                    return error.AccessDenied;
                }
            }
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
            ordered = null;
        }

        fn expectReads(expected: [2]usize) !void {
            try std.testing.expectEqualSlices(usize, &expected, &stats);
            try std.testing.expectEqualSlices(usize, &expected, &opens);
            try std.testing.expectEqual(@as(usize, 0), forbidden);
        }

        fn trace(approved: bool, plan: Ordered) void {
            reset(approved);
            ordered = plan;
        }

        fn expectTrace() !void {
            const phase = ordered orelse return error.TestUnexpectedResult;
            for (0..2) |scope| {
                try t.expectEqual(phase.wanted_stats[scope], phase.seen_stats[scope]);
                try t.expectEqual(phase.wanted_open[scope], phase.seen_open[scope]);
            }
            try expectReads(.{ if (phase.allow_profile) 1 else 0, 0 });
        }

        fn expectMatrix(prompt: []const u8, project_text: []const u8) !void {
            const profile_text = "fictional profile generation two";
            const outer_text = "fictional outer context fallback";
            const personal = std.mem.indexOf(u8, prompt, profile_text) orelse return error.TestUnexpectedResult;
            const outer = std.mem.indexOf(u8, prompt, outer_text) orelse return error.TestUnexpectedResult;
            const project = std.mem.indexOf(u8, prompt, project_text) orelse return error.TestUnexpectedResult;
            try t.expect(personal < outer and outer < project);
            try t.expectEqual(@as(?usize, personal), std.mem.lastIndexOf(u8, prompt, profile_text));
            try t.expectEqual(@as(?usize, outer), std.mem.lastIndexOf(u8, prompt, outer_text));
            try t.expectEqual(@as(?usize, project), std.mem.lastIndexOf(u8, prompt, project_text));
            for ([_][]const u8{
                "fictional CWD context override",
                "fictional project context",
                "fictional CWD context fallback",
            }) |other| {
                if (!std.mem.eql(u8, project_text, other)) try t.expect(std.mem.indexOf(u8, prompt, other) == null);
            }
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

    // Reuse the same profile, outer scratch directory and CWD. The trace
    // delegates only the permitted exact context leaves in those directories.
    const project_override = "profile/project/AGENTS.override.md";
    const project_agents = "profile/project/AGENTS.md";
    const project_claude = "profile/project/CLAUDE.md";
    try tmp.dir.writeFile(plain, .{ .sub_path = "CLAUDE.md", .data = "fictional outer context fallback" });
    try tmp.dir.writeFile(plain, .{ .sub_path = project_override, .data = "fictional CWD context override" });
    try tmp.dir.writeFile(plain, .{ .sub_path = project_claude, .data = "fictional CWD context fallback" });

    Probe.trace(true, .{ .wanted_stats = .{ 4, 1 }, .wanted_open = .{ 3, 0 } });
    var precedence = try resources.Snapshot.load(gpa, io, cwd, profile, options);
    defer precedence.deinit();
    try t.expectEqual(@as(usize, 3), precedence.context_count);
    try Probe.expectMatrix(precedence.context_prompt, "fictional CWD context override");
    try Probe.expectTrace();

    try tmp.dir.deleteFile(plain, project_override);
    Probe.trace(true, .{ .wanted_stats = .{ 4, 2 }, .wanted_open = .{ 3, 1 } });
    gpa.free(try applyReload(&live));
    try t.expectEqual(@as(usize, 3), snap.context_count);
    try t.expectEqualStrings(snap.context_prompt, cfg.context_prompt);
    try Probe.expectMatrix(cfg.context_prompt, "fictional project context");
    try Probe.expectTrace();

    // An existing non-file override is skipped under the current type policy.
    // The next two exact filename probes are missing even on a case-folded host.
    try tmp.dir.createDirPath(plain, project_override);
    try tmp.dir.deleteFile(plain, project_agents);
    Probe.trace(true, .{ .wanted_stats = .{ 4, 4 }, .wanted_open = .{ 3, 3 } });
    gpa.free(try applyReload(&live));
    try t.expectEqual(@as(usize, 3), snap.context_count);
    try t.expectEqualStrings(snap.context_prompt, cfg.context_prompt);
    try Probe.expectMatrix(cfg.context_prompt, "fictional CWD context fallback");
    try Probe.expectTrace();

    const last_snapshot_context = snap.context_prompt.ptr;
    const last_agent_context = cfg.context_prompt.ptr;
    const last_system = cfg.system_prompt.ptr;
    try tmp.dir.writeFile(plain, .{ .sub_path = project_agents, .data = "\xff" });
    Probe.trace(true, .{ .wanted_stats = .{ 4, 2 }, .wanted_open = .{ 3, 1 } });
    try t.expectError(error.InvalidContextEncoding, applyReload(&live));
    try Probe.expectTrace();
    try t.expect(snap.context_prompt.ptr == last_snapshot_context and cfg.context_prompt.ptr == last_agent_context);
    try t.expect(cfg.system_prompt.ptr == last_system);
    try Probe.expectMatrix(cfg.context_prompt, "fictional CWD context fallback");

    try tmp.dir.writeFile(plain, .{ .sub_path = project_agents, .data = "fictional selected but unreadable" });
    Probe.trace(true, .{ .wanted_stats = .{ 4, 2 }, .wanted_open = .{ 3, 1 }, .deny_project_open = true });
    if (applyReload(&live)) |unexpected_status| {
        gpa.free(unexpected_status);
        return error.TestUnexpectedResult;
    } else |_| {}
    try Probe.expectTrace();
    try t.expect(snap.context_prompt.ptr == last_snapshot_context and cfg.context_prompt.ptr == last_agent_context);
    try t.expect(cfg.system_prompt.ptr == last_system);
    try Probe.expectMatrix(cfg.context_prompt, "fictional CWD context fallback");

    var private_options = options;
    private_options.trusted = false;
    Probe.trace(false, .{ .wanted_stats = .{ 0, 0 }, .wanted_open = .{ null, null } });
    var only_profile = try resources.Snapshot.load(gpa, io, cwd, profile, private_options);
    defer only_profile.deinit();
    try t.expectEqual(@as(usize, 1), only_profile.context_count);
    try t.expect(std.mem.indexOf(u8, only_profile.context_prompt, "fictional profile generation two") != null);
    try t.expect(std.mem.indexOf(u8, only_profile.context_prompt, "fictional outer context fallback") == null);
    try t.expect(std.mem.indexOf(u8, only_profile.context_prompt, "fictional selected but unreadable") == null);
    try Probe.expectTrace();

    var disabled_options = options;
    disabled_options.no_context_files = true;
    Probe.trace(true, .{ .wanted_stats = .{ 0, 0 }, .wanted_open = .{ null, null }, .allow_profile = false });
    var disabled = try resources.Snapshot.load(gpa, io, cwd, profile, disabled_options);
    defer disabled.deinit();
    try t.expectEqual(@as(usize, 0), disabled.context_count);
    try t.expectEqualStrings("", disabled.context_prompt);
    try Probe.expectTrace();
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

test "trusted conventional SYSTEM fallback never reprobes a colocated profile" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(plain, "work/.pi");
    try tmp.dir.createDirPath(plain, "profile");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const local = try std.fs.path.join(a, &.{ cwd, ".pi" });
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const cwd_sep = try std.mem.concat(a, u8, &.{ cwd, std.fs.path.sep_str });
    const local_sep = try std.mem.concat(a, u8, &.{ local, std.fs.path.sep_str });

    const Fixture = struct {
        const Paths = [3][2][]const u8;
        const additions = [3][]const u8{ "fixture local append", "fixture cwd append", "fixture distinct append" };
        const explicit_append = "fixture repeated explicit append";

        fn paths(alloc: std.mem.Allocator, dirs: [3][]const u8, leaf: []const u8) !Paths {
            var result: Paths = undefined;
            for (dirs, 0..) |dir, i| {
                const with_sep = try std.mem.concat(alloc, u8, &.{ dir, std.fs.path.sep_str });
                result[i] = .{
                    try std.fs.path.join(alloc, &.{ dir, leaf }),
                    try std.fs.path.join(alloc, &.{ with_sep, leaf }),
                };
            }
            return result;
        }

        fn expectPrompt(system: []const u8, title: []const u8, order: []const usize) !void {
            try t.expect(std.mem.startsWith(u8, system, title));
            for (additions, 0..) |marker, i| {
                try t.expectEqual(@as(usize, if (std.mem.indexOfScalar(usize, order, i) != null) 1 else 0), std.mem.count(u8, system, marker));
            }
            var end = title.len;
            for (order) |index| {
                const start = std.mem.indexOf(u8, system, additions[index]) orelse return error.TestUnexpectedResult;
                try t.expect(start >= end);
                end = start + additions[index].len;
            }
            const first_explicit = std.mem.indexOf(u8, system, explicit_append) orelse return error.TestUnexpectedResult;
            try t.expect(first_explicit >= end);
            try t.expectEqual(@as(usize, 2), std.mem.count(u8, system, explicit_append));
        }
    };

    const Probe = struct {
        const empty_paths: Fixture.Paths = .{ .{ "", "" }, .{ "", "" }, .{ "", "" } };
        threadlocal var systems: Fixture.Paths = empty_paths;
        threadlocal var appends: Fixture.Paths = empty_paths;
        threadlocal var allowed: [3]bool = .{ false, false, false };
        threadlocal var unreadable: ?usize = null;
        threadlocal var stats: [3]usize = .{ 0, 0, 0 };
        threadlocal var opens: [3]usize = .{ 0, 0, 0 };
        threadlocal var append_stats: [3]usize = .{ 0, 0, 0 };
        threadlocal var append_opens: [3]usize = .{ 0, 0, 0 };

        fn slot(path: []const u8, paths: Fixture.Paths) ?usize {
            for (paths, 0..) |spellings, i| {
                for (spellings) |spelling| {
                    if (std.mem.eql(u8, path, spelling)) return i;
                }
            }
            return null;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (opts.follow_symlinks) return error.AccessDenied;
            if (slot(path, systems)) |i| {
                stats[i] += 1;
                if (!allowed[i]) return error.AccessDenied;
            } else if (slot(path, appends)) |i| {
                append_stats[i] += 1;
            } else return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (slot(path, systems)) |i| {
                opens[i] += 1;
                if (!allowed[i] or (unreadable != null and unreadable.? == i)) return error.AccessDenied;
            } else if (slot(path, appends)) |i| {
                append_opens[i] += 1;
            } else return error.AccessDenied;
            return t.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }

        fn reset(permit: [3]bool, denied_open: ?usize) void {
            allowed = permit;
            unreadable = denied_open;
            stats = .{ 0, 0, 0 };
            opens = .{ 0, 0, 0 };
            append_stats = .{ 0, 0, 0 };
            append_opens = .{ 0, 0, 0 };
        }

        fn expectSystem(want_stats: [3]usize, want_opens: [3]usize) !void {
            try t.expectEqualSlices(usize, &want_stats, &stats);
            try t.expectEqualSlices(usize, &want_opens, &opens);
        }

        fn expectAppends(want: [3]usize) !void {
            try t.expectEqualSlices(usize, &want, &append_stats);
            try t.expectEqualSlices(usize, &want, &append_opens);
        }
    };

    for ([_][]const u8{ "work/.pi/APPEND_SYSTEM.md", "work/APPEND_SYSTEM.md", "profile/APPEND_SYSTEM.md" }, Fixture.additions) |path, bytes| {
        try tmp.dir.writeFile(plain, .{ .sub_path = path, .data = bytes });
    }
    const standalone_system = "profile/SYSTEM.md";
    try tmp.dir.writeFile(plain, .{ .sub_path = standalone_system, .data = "fictional distinct system before reload" });
    const directories = [3][]const u8{ local, cwd, profile };
    Probe.systems = try Fixture.paths(a, directories, "SYSTEM.md");
    Probe.appends = try Fixture.paths(a, directories, "APPEND_SYSTEM.md");
    defer {
        Probe.systems = Probe.empty_paths;
        Probe.appends = Probe.empty_paths;
        Probe.reset(.{ false, false, false }, null);
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };

    const Kind = enum { cwd_alias, local_alias, distinct, personal, explicit };
    const routes = [_]struct { dir: []const u8, kind: Kind }{
        .{ .dir = cwd, .kind = .cwd_alias },
        .{ .dir = cwd_sep, .kind = .cwd_alias },
        .{ .dir = local, .kind = .local_alias },
        .{ .dir = local_sep, .kind = .local_alias },
        .{ .dir = profile, .kind = .distinct },
        .{ .dir = local_sep, .kind = .personal },
        .{ .dir = profile, .kind = .explicit },
    };
    for (routes) |route| {
        if (route.kind == .personal) {
            try tmp.dir.writeFile(plain, .{ .sub_path = "work/.pi/SYSTEM.md", .data = "fictional colocated personal system" });
        } else if (route.kind == .explicit) {
            try tmp.dir.writeFile(plain, .{ .sub_path = "work/.pi/SYSTEM.md", .data = "fictional invalid\x00shadowed system" });
        }
        const opts: resources.Options = .{
            .trusted = route.kind != .personal,
            .no_context_files = true,
            .no_skills = true,
            .no_prompt_templates = true,
            .system_prompt = if (route.kind == .explicit) "fictional explicit system" else null,
            .append_system = &.{ Fixture.explicit_append, Fixture.explicit_append },
        };
        const allowed: [3]bool = switch (route.kind) {
            .cwd_alias, .local_alias => .{ true, true, false },
            .distinct => .{ true, true, true },
            .personal => .{ true, false, false },
            .explicit => .{ false, false, false },
        };
        const want_stats: [3]usize = switch (route.kind) {
            .cwd_alias, .local_alias => .{ 1, 1, 0 },
            .distinct => .{ 1, 1, 1 },
            .personal => .{ 1, 0, 0 },
            .explicit => .{ 0, 0, 0 },
        };
        const want_opens: [3]usize = switch (route.kind) {
            .distinct => .{ 0, 0, 1 },
            .personal => .{ 1, 0, 0 },
            else => .{ 0, 0, 0 },
        };
        const want_appends: [3]usize = switch (route.kind) {
            .cwd_alias, .local_alias => .{ 1, 1, 0 },
            .personal => .{ 1, 0, 0 },
            .distinct, .explicit => .{ 1, 1, 1 },
        };
        const order: []const usize = switch (route.kind) {
            .cwd_alias => &.{ 1, 0 },
            .local_alias => &.{ 0, 1 },
            .personal => &.{0},
            .distinct, .explicit => &.{ 2, 1, 0 },
        };
        const title: []const u8 = switch (route.kind) {
            .cwd_alias, .local_alias => agent_loop.default_system_prompt,
            .distinct => "fictional distinct system before reload",
            .personal => "fictional colocated personal system",
            .explicit => "fictional explicit system",
        };

        Probe.reset(allowed, null);
        var snapshot = try resources.Snapshot.load(gpa, io, cwd, route.dir, opts);
        defer snapshot.deinit();
        try Probe.expectSystem(want_stats, want_opens);
        try Probe.expectAppends(want_appends);
        try Fixture.expectPrompt(snapshot.base, title, order);

        var owned_system: ?[]u8 = try snapshot.systemPrompt(gpa, null);
        defer if (owned_system) |bytes| gpa.free(bytes);
        var owned_context: ?[]u8 = try gpa.dupe(u8, snapshot.context_prompt);
        defer if (owned_context) |bytes| gpa.free(bytes);
        var cfg = agent_loop.AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
        var display: ?[]const u8 = null;
        var display_owned = false;
        var live = LiveState{
            .gpa = gpa,
            .io = io,
            .cwd = cwd,
            .agent_dir = route.dir,
            .trust_project = opts.trusted,
            .snapshot = &snapshot,
            .agent_cfg = &cfg,
            .owned_system = &owned_system,
            .owned_context = &owned_context,
            .model_display = &display,
            .model_display_owned = &display_owned,
        };
        const refreshed = "fictional distinct system after reload";
        if (route.kind == .distinct) try tmp.dir.writeFile(plain, .{ .sub_path = standalone_system, .data = refreshed });
        Probe.reset(allowed, null);
        const status = try applyReload(&live);
        defer gpa.free(status);
        try t.expectEqualStrings("Reloaded: 0 context file(s), 0 skill(s), 0 template(s)", status);
        try Probe.expectSystem(want_stats, want_opens);
        try Probe.expectAppends(want_appends);
        try Fixture.expectPrompt(cfg.system_prompt, if (route.kind == .distinct) refreshed else title, order);

        if (route.kind == .distinct) {
            const retained = cfg.system_prompt.ptr;
            try tmp.dir.writeFile(plain, .{ .sub_path = standalone_system, .data = "fictional malformed\x00profile system" });
            Probe.reset(allowed, null);
            try t.expectError(error.InvalidContextEncoding, applyReload(&live));
            try Probe.expectSystem(want_stats, want_opens);
            try t.expect(cfg.system_prompt.ptr == retained);
            try tmp.dir.writeFile(plain, .{ .sub_path = standalone_system, .data = refreshed });
            Probe.reset(allowed, 2);
            try t.expectError(error.AccessDenied, applyReload(&live));
            try Probe.expectSystem(want_stats, want_opens);
            try t.expect(cfg.system_prompt.ptr == retained);
            try Fixture.expectPrompt(cfg.system_prompt, refreshed, order);
        }
    }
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

test "foreground reload skips only wholly denied configured Markdown directory enumeration" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const Probe = struct {
        threadlocal var owned_prefix: []const u8 = "";
        threadlocal var project_dir: []const u8 = "";
        threadlocal var allow_iteration = false;
        threadlocal var stats: [2]usize = .{ 0, 0 };
        threadlocal var opens: [2]usize = .{ 0, 0 };
        threadlocal var foreign: usize = 0;

        fn slot(path: []const u8) ?usize {
            for ([_][]const u8{ "blocked-skills", "blocked.md" }, 0..) |name, index| {
                if (std.mem.eql(u8, name, path)) return index;
            }
            return null;
        }

        fn isOwned(dir: Io.Dir, path: []const u8) bool {
            if (std.fs.path.isAbsolute(path)) return std.mem.startsWith(u8, path, owned_prefix);
            if (dir.handle == Io.Dir.cwd().handle) return false;
            var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
            const used = dir.realPath(t.io, &buffer) catch return false;
            const held = buffer[0..used];
            return std.mem.eql(u8, held, project_dir) or std.mem.startsWith(u8, held, owned_prefix);
        }

        fn isProject(dir: Io.Dir) bool {
            var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
            const used = dir.realPath(t.io, &buffer) catch return false;
            return std.mem.eql(u8, buffer[0..used], project_dir);
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (!isOwned(dir, path)) {
                foreign += 1;
                return error.AccessDenied;
            }
            if (slot(path)) |index| {
                stats[index] += 1;
                if (!isProject(dir) or options.follow_symlinks) return error.AccessDenied;
            }
            return t.io.vtable.dirStatFile(userdata, dir, path, options);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (!isOwned(dir, path)) {
                foreign += 1;
                return error.AccessDenied;
            }
            if (slot(path)) |index| {
                opens[index] += 1;
                if (!isProject(dir) or !options.iterate or options.follow_symlinks or !allow_iteration)
                    return error.AccessDenied;
            }
            return t.io.vtable.dirOpenDir(userdata, dir, path, options);
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (!isOwned(dir, path)) {
                foreign += 1;
                return error.AccessDenied;
            }
            return t.io.vtable.dirOpenFile(userdata, dir, path, options);
        }

        fn begin(allow: bool) void {
            allow_iteration = allow;
            stats = .{ 0, 0 };
            opens = .{ 0, 0 };
            foreign = 0;
        }

        fn expect(named_stats: [2]usize, enumeration_opens: [2]usize) !void {
            try t.expectEqualSlices(usize, &named_stats, &stats);
            try t.expectEqualSlices(usize, &enumeration_opens, &opens);
            try t.expectEqual(@as(usize, 0), foreign);
        }
    };

    const files = [_]struct { path: []const u8, bytes: []const u8 }{
        .{ .path = "work/.pi/base-note.md", .bytes = "fictional ordinary prompt" },
        .{ .path = "work/.pi/base-skill.md", .bytes = "---\nname: base-skill\ndescription: Ordinary fictional skill\n---\nbase skill body" },
        .{ .path = "work/.pi/blocked-skills/kept/SKILL.md", .bytes = "---\nname: kept-skill\ndescription: Re-admitted fictional skill\n---\nkept skill body" },
        .{ .path = "work/.pi/blocked-skills/withheld/SKILL.md", .bytes = "---\nname: withheld\ndescription: Not selected\n---\nwithheld skill body" },
        .{ .path = "work/.pi/blocked.md/kept.md", .bytes = "fictional re-admitted prompt" },
        .{ .path = "work/.pi/blocked.md/withheld.md", .bytes = "withheld fictional prompt" },
        .{ .path = "work/.pi/ordinary.txt", .bytes = "not a configured Markdown file" },
    };
    for (files) |file| {
        try tmp.dir.createDirPath(plain, std.fs.path.dirname(file.path) orelse return error.TestUnexpectedResult);
        try tmp.dir.writeFile(plain, .{ .sub_path = file.path, .data = file.bytes });
    }
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    Probe.project_dir = try tmp.dir.realPathFileAlloc(plain, "work/.pi", a);
    Probe.owned_prefix = try std.mem.concat(a, u8, &.{ cwd, std.fs.path.sep_str });
    defer {
        Probe.owned_prefix = "";
        Probe.project_dir = "";
        Probe.begin(false);
    }

    const settings_path = "work/.pi/settings.json";
    const deny =
        "{\"skills\":[\"base-skill.md\",\"blocked-skills\",\"!blocked-skills/**\"]," ++
        "\"prompts\":[\"base-note.md\",\"blocked.md\",\"!blocked.md/**\"]}";
    const re_admit =
        "{\"skills\":[\"base-skill.md\",\"blocked-skills\",\"!blocked-skills/**\",\"+blocked-skills/kept/SKILL.md\"]," ++
        "\"prompts\":[\"base-note.md\",\"blocked.md\",\"!blocked.md/**\",\"+blocked.md/kept.md\"]}";
    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = deny });
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    table.dirOpenFile = Probe.openFile;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    var opts: resources.Options = .{
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "fixed fictional system",
    };
    Probe.begin(false);
    var untrusted = try resources.Snapshot.load(gpa, io, cwd, null, opts);
    defer untrusted.deinit();
    try t.expectEqual(@as(usize, 0), untrusted.commands.len);
    try Probe.expect(.{ 0, 0 }, .{ 0, 0 });

    opts.trusted = true;
    opts.project_package_member_filters = true;
    var snapshot = try resources.Snapshot.load(gpa, io, cwd, null, opts);
    defer snapshot.deinit();
    try Probe.expect(.{ 1, 1 }, .{ 0, 0 });
    try t.expectEqual(@as(usize, 2), snapshot.commands.len);
    const baseline = (try snapshot.expand(a, "/base-note", "offline", "fixture")) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings("fictional ordinary prompt", baseline);
    try t.expect((try snapshot.expand(a, "/kept", "offline", "fixture")) == null);

    var owned_system: ?[]u8 = try snapshot.systemPrompt(gpa, null);
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snapshot.context_prompt);
    defer if (owned_context) |bytes| gpa.free(bytes);
    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var display: ?[]const u8 = null;
    var display_owned = false;
    var live = LiveState{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = null,
        .trust_project = true,
        .snapshot = &snapshot,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };

    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = re_admit });
    Probe.begin(true);
    const status = try applyReload(&live);
    defer gpa.free(status);
    try t.expectEqualStrings("Reloaded: 0 context file(s), 2 skill(s), 2 template(s)", status);
    try Probe.expect(.{ 1, 1 }, .{ 1, 1 });
    const expected = (try snapshot.expand(a, "/kept", "offline", "fixture")) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings("fictional re-admitted prompt", expected);
    const skill = (try snapshot.expand(a, "/skill:kept-skill", "offline", "fixture")) orelse return error.TestUnexpectedResult;
    try t.expect(std.mem.indexOf(u8, skill, "kept skill body") != null);
    try t.expect((try snapshot.expand(a, "/withheld", "offline", "fixture")) == null);

    const last_commands = snapshot.commands.ptr;
    const last_system = cfg.system_prompt.ptr;
    const last_context = cfg.context_prompt.ptr;
    const cases = [_]struct { json: []const u8, failure: anyerror, probes: [2]usize, handles: [2]usize }{
        .{
            .json = "{\"prompts\":[\"blocked.md\",\"!blocked.md/**/*.md\"]}",
            .failure = error.AccessDenied,
            .probes = .{ 0, 1 },
            .handles = .{ 0, 1 },
        },
        .{
            .json = "{\"prompts\":[\"missing-box\",\"!missing-box/**\"]}",
            .failure = error.ConfiguredResourceMissing,
            .probes = .{ 0, 0 },
            .handles = .{ 0, 0 },
        },
        .{
            .json = "{\"prompts\":[\"ordinary.txt\",\"!ordinary.txt/**\"]}",
            .failure = error.InvalidConfiguredPromptPath,
            .probes = .{ 0, 0 },
            .handles = .{ 0, 0 },
        },
        .{
            .json = "{\"prompts\":[\"blocked.md\",\"!blocked.md/**\",\"+broken/../leaf.md\"]}",
            .failure = error.InvalidConfiguredPromptPath,
            .probes = .{ 0, 0 },
            .handles = .{ 0, 0 },
        },
    };
    for (cases) |item| {
        try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = item.json });
        Probe.begin(false);
        try t.expectError(item.failure, applyReload(&live));
        try Probe.expect(item.probes, item.handles);
        try t.expect(snapshot.commands.ptr == last_commands);
        try t.expect(cfg.system_prompt.ptr == last_system and cfg.context_prompt.ptr == last_context);
        const retained = (try snapshot.expand(a, "/kept", "offline", "fixture")) orelse return error.TestUnexpectedResult;
        try t.expectEqualStrings(expected, retained);
    }

    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = deny });
    Probe.begin(false);
    gpa.free(try applyReload(&live));
    try Probe.expect(.{ 1, 1 }, .{ 0, 0 });
    try t.expectEqual(@as(usize, 2), snapshot.commands.len);
    try t.expect((try snapshot.expand(a, "/kept", "offline", "fixture")) == null);
}

test "held registered package identity aliases keep startup and reload within the selected rows" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = @import("packages.zig");

    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
            try dir.createDirPath(t.io, std.fs.path.dirname(path) orelse return error.TestUnexpectedResult);
            try dir.writeFile(t.io, .{ .sub_path = path, .data = bytes });
        }

        fn record(alloc: std.mem.Allocator, source: []const u8, member: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{
                .source = source,
                .prompts = [_][]const u8{member},
                .skills = [_][]const u8{},
            }, .{});
        }

        fn plainSource(alloc: std.mem.Allocator, source: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, source, .{});
        }

        fn writePolicy(alloc: std.mem.Allocator, dir: Io.Dir, entries: []const []const u8) !void {
            const contents = try std.mem.join(alloc, ",", entries);
            const raw = try std.fmt.allocPrint(alloc, "{{\"packages\":[{s}]}}", .{contents});
            try write(dir, "work/.pi/settings.json", raw);
        }

        fn expectBody(alloc: std.mem.Allocator, snapshot: *const resources.Snapshot, command: []const u8, name: []const u8, body: []const u8) !void {
            try t.expectEqual(@as(usize, 1), snapshot.commands.len);
            try t.expectEqualStrings(command, snapshot.commands[0].name);
            try t.expectEqualStrings("project", snapshot.commands[0].sourceInfo.scope);
            try t.expectEqualStrings(name, snapshot.commands[0].sourceInfo.source);
            const slash = try std.fmt.allocPrint(alloc, "/{s}", .{command});
            const expanded = (try snapshot.expand(alloc, slash, "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings(body, expanded);
        }
    };

    const Probe = struct {
        threadlocal var refuse_all = false;
        threadlocal var denied: usize = 0;

        fn refuses(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            const refuse = std.mem.eql(u8, leaf, "unregistered-alias") or (refuse_all and
                (std.mem.eql(u8, leaf, "alias-bundle") or std.mem.eql(u8, leaf, "package.json") or
                    std.mem.eql(u8, leaf, "alias-first.md") or std.mem.eql(u8, leaf, "alias-second.md")));
            if (refuse) denied += 1;
            return refuse;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (refuses(path)) return error.AccessDenied;
            var file = try t.io.vtable.dirOpenFile(userdata, dir, path, opts);
            // Preserve the pinned native no-follow mode after the probe
            // decorator, without granting any additional member access.
            const target = @import("builtin");
            if (comptime target.os.tag == .windows and std.mem.eql(u8, target.zig_version_string, "0.16.0")) {
                const native = Io.Threaded.global_single_threaded.io().vtable;
                const leaf = std.fs.path.basename(path);
                if ((std.mem.eql(u8, leaf, "package.json") or std.mem.eql(u8, leaf, "alias-first.md") or
                    std.mem.eql(u8, leaf, "alias-second.md")) and
                    opts.mode == .read_only and !opts.allow_directory and !opts.follow_symlinks and
                    t.io.vtable.dirOpenFile == native.dirOpenFile and t.io.vtable.fileReadPositional == native.fileReadPositional)
                    file.flags.nonblocking = true;
            }
            return file;
        }
    };

    const held_root = "work/.pi/vendor/alias-bundle";
    const legacy_root = "work/vendor/alias-bundle";
    const unknown_root = "work/.pi/vendor/unregistered-alias";
    const first = "prompts/alias-first.md";
    const second = "prompts/alias-second.md";
    try Fixture.write(tmp.dir, held_root ++ "/package.json", "{\"name\":\"held-alias-fixture\",\"pi\":{\"prompts\":[\"" ++ first ++ "\",\"" ++ second ++ "\"]}}");
    try Fixture.write(tmp.dir, held_root ++ "/" ++ first, "Held fictional first.");
    try Fixture.write(tmp.dir, held_root ++ "/" ++ second, "Held fictional second.");
    try Fixture.write(tmp.dir, legacy_root ++ "/package.json", "{\"name\":\"legacy-alias-fixture\",\"pi\":{\"prompts\":[\"" ++ first ++ "\",\"" ++ second ++ "\"]}}");
    try Fixture.write(tmp.dir, legacy_root ++ "/" ++ first, "Legacy fictional first.");
    try Fixture.write(tmp.dir, legacy_root ++ "/" ++ second, "Legacy fictional second.");
    try Fixture.write(tmp.dir, unknown_root ++ "/package.json", "Must never be opened.");
    try tmp.dir.createDirPath(plain, "profile");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const held = try tmp.dir.realPathFileAlloc(plain, held_root, a);
    const legacy = try tmp.dir.realPathFileAlloc(plain, legacy_root, a);
    const unknown = try tmp.dir.realPathFileAlloc(plain, unknown_root, a);
    const held_row: packages.Package = .{ .name = "held-alias-fixture", .path = held };
    const legacy_row: packages.Package = .{ .name = "legacy-alias-fixture", .path = legacy };
    var disabled = legacy_row;
    disabled.skills_enabled = false;
    disabled.prompts_enabled = false;
    const registry = "work/.pi/packages.json";
    const held_bytes = try std.json.Stringify.valueAlloc(a, [_]packages.Package{held_row}, .{});
    const legacy_bytes = try std.json.Stringify.valueAlloc(a, [_]packages.Package{legacy_row}, .{});
    const both_bytes = try std.json.Stringify.valueAlloc(a, [_]packages.Package{ held_row, legacy_row }, .{});
    const disabled_bytes = try std.json.Stringify.valueAlloc(a, [_]packages.Package{disabled}, .{});

    try Fixture.write(tmp.dir, registry, held_bytes);
    try Fixture.writePolicy(a, tmp.dir, &.{try Fixture.record(a, held, first)});
    Probe.refuse_all = false;
    Probe.denied = 0;
    defer {
        Probe.refuse_all = false;
        Probe.denied = 0;
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const opts: resources.Options = .{
        .trusted = true,
        .project_package_member_filters = true,
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "fictional registry alias fixture",
    };
    var snap = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
    defer snap.deinit();
    try Fixture.expectBody(a, &snap, "alias-first", held_row.name, "Held fictional first.");
    const source_path = try a.dupe(u8, snap.commands[0].sourceInfo.path);

    var owned_system: ?[]u8 = try snap.systemPrompt(gpa, null);
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snap.context_prompt);
    defer if (owned_context) |bytes| gpa.free(bytes);
    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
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
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };
    const nested = "vendor/alias-bundle";
    const marked = "./" ++ nested;
    const exact = try std.fmt.allocPrint(a, "path:{s}", .{held});
    for ([_][]const u8{ nested, marked, exact, held }) |source| {
        try Fixture.writePolicy(a, tmp.dir, &.{try Fixture.record(a, source, first)});
        gpa.free(try applyReload(&live));
        try Fixture.expectBody(a, &snap, "alias-first", held_row.name, "Held fictional first.");
        try t.expectEqualStrings(source_path, snap.commands[0].sourceInfo.path);
    }
    for ([_][]const u8{ nested, held }) |source| {
        try Fixture.writePolicy(a, tmp.dir, &.{try Fixture.plainSource(a, source)});
        gpa.free(try applyReload(&live));
        try t.expectEqual(@as(usize, 2), snap.commands.len);
    }

    // The relative key keeps its original legacy CWD fallback and never
    // retargets or rewrites a registration.
    try Fixture.write(tmp.dir, registry, legacy_bytes);
    try Fixture.writePolicy(a, tmp.dir, &.{try Fixture.record(a, nested, second)});
    gpa.free(try applyReload(&live));
    try Fixture.expectBody(a, &snap, "alias-second", legacy_row.name, "Legacy fictional second.");
    const last = .{ .commands = snap.commands.ptr, .system = cfg.system_prompt.ptr, .context = cfg.context_prompt.ptr };
    try Fixture.write(tmp.dir, registry, both_bytes);
    Probe.refuse_all = true;
    try t.expectError(error.AmbiguousProjectPackageMemberSource, applyReload(&live));
    try t.expectEqual(@as(usize, 0), Probe.denied);
    try t.expect(snap.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context);

    try Fixture.write(tmp.dir, registry, legacy_bytes);
    const negatives = [_]struct { entries: []const []const u8, failure: anyerror }{
        .{ .entries = &.{try Fixture.record(a, unknown, first)}, .failure = error.UnregisteredProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.plainSource(a, unknown)}, .failure = error.UnregisteredProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.record(a, "vendor/unregistered-alias", first)}, .failure = error.UnregisteredProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.record(a, "vendor/../alias-bundle", first)}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{ try Fixture.record(a, legacy, first), try Fixture.record(a, nested, first) }, .failure = error.DuplicateProjectPackageMemberSource },
        .{ .entries = &.{ try Fixture.record(a, nested, first), try Fixture.plainSource(a, legacy) }, .failure = error.DuplicateProjectPackageMemberSource },
    };
    for (negatives) |negative| {
        try Fixture.writePolicy(a, tmp.dir, negative.entries);
        try t.expectError(negative.failure, applyReload(&live));
        try t.expectEqual(@as(usize, 0), Probe.denied);
        try t.expect(snap.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context);
        try Fixture.expectBody(a, &snap, "alias-second", legacy_row.name, "Legacy fictional second.");
    }
    try t.expectEqualStrings(legacy_bytes, try tmp.dir.readFileAlloc(plain, registry, a, .limited(4096)));
    Probe.refuse_all = false;
    try Fixture.writePolicy(a, tmp.dir, &.{try Fixture.record(a, legacy, first)});
    gpa.free(try applyReload(&live));
    try Fixture.expectBody(a, &snap, "alias-first", legacy_row.name, "Legacy fictional first.");

    // A disabled stored row still asserts its identity but does not cause
    // a package/manifest/member access. An untrusted project is never a
    // source of policy or resources even when its alias is valid.
    try Fixture.write(tmp.dir, registry, disabled_bytes);
    try Fixture.writePolicy(a, tmp.dir, &.{try Fixture.plainSource(a, nested)});
    Probe.refuse_all = true;
    gpa.free(try applyReload(&live));
    try t.expectEqual(@as(usize, 0), snap.commands.len);
    try t.expectEqual(@as(usize, 0), Probe.denied);
    try t.expectEqualStrings(disabled_bytes, try tmp.dir.readFileAlloc(plain, registry, a, .limited(4096)));

    try Fixture.write(tmp.dir, registry, legacy_bytes);
    try Fixture.writePolicy(a, tmp.dir, &.{try Fixture.record(a, legacy, first)});
    var untrusted_opts = opts;
    untrusted_opts.trusted = false;
    var untrusted = try resources.Snapshot.load(gpa, io, cwd, profile, untrusted_opts);
    defer untrusted.deinit();
    try t.expectEqual(@as(usize, 0), untrusted.commands.len);
    try t.expectEqual(@as(usize, 0), Probe.denied);
    Probe.refuse_all = false;
    var control = opts;
    control.project_package_member_filters = false;
    var unfiltered = try resources.Snapshot.load(gpa, io, cwd, profile, control);
    defer unfiltered.deinit();
    try t.expectEqual(@as(usize, 2), unfiltered.commands.len);
    try t.expectEqualStrings(legacy_bytes, try tmp.dir.readFileAlloc(plain, registry, a, .limited(4096)));
}

test "held project parent migration keeps exact CWD registration across startup and transactional reload" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = @import("packages.zig");

    const cwd_root = "work/vendor/migration-bundle";
    const held_root = "work/.pi/vendor/migration-bundle";
    const unknown_root = "work/vendor/unregistered-migration";
    const first = "prompts/migration-first.md";
    const second = "prompts/migration-second.md";
    const settings_path = "work/.pi/settings.json";
    const registry_path = "work/.pi/packages.json";
    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
            try dir.createDirPath(t.io, std.fs.path.dirname(path) orelse return error.TestUnexpectedResult);
            try dir.writeFile(t.io, .{ .sub_path = path, .data = bytes });
        }

        fn typed(alloc: std.mem.Allocator, source: []const u8, member: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{
                .source = source,
                .skills = [_][]const u8{},
                .prompts = [_][]const u8{member},
            }, .{});
        }

        fn plainSource(alloc: std.mem.Allocator, source: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, source, .{});
        }

        fn policy(alloc: std.mem.Allocator, dir: Io.Dir, entries: []const []const u8) ![]const u8 {
            const contents = try std.mem.join(alloc, ",", entries);
            const raw = try std.fmt.allocPrint(alloc, "{{\"packages\":[{s}]}}", .{contents});
            try write(dir, settings_path, raw);
            return raw;
        }

        fn check(alloc: std.mem.Allocator, snap: *const resources.Snapshot, command: []const u8, expected: []const u8, parent: []const u8) !void {
            try t.expectEqual(@as(usize, 1), snap.commands.len);
            try t.expectEqualStrings(command, snap.commands[0].name);
            try t.expectEqualStrings("cwd-migration-fixture", snap.commands[0].sourceInfo.source);
            try t.expectEqualStrings("project", snap.commands[0].sourceInfo.scope);
            try t.expectEqualStrings(parent, std.fs.path.dirname(snap.commands[0].sourceInfo.path) orelse return error.TestUnexpectedResult);
            const slash = try std.fmt.allocPrint(alloc, "/{s}", .{command});
            const body = (try snap.expand(alloc, slash, "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings(expected, body);
        }
    };
    const Probe = struct {
        threadlocal var blocked = false;
        threadlocal var denied: usize = 0;

        fn reset(block_all: bool) void {
            blocked = block_all;
            denied = 0;
        }

        fn refuses(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            const reject = std.mem.eql(u8, leaf, "unregistered-migration") or (blocked and
                (std.mem.eql(u8, leaf, "migration-bundle") or std.mem.eql(u8, leaf, "package.json") or
                    std.mem.eql(u8, leaf, "migration-first.md") or std.mem.eql(u8, leaf, "migration-second.md")));
            if (reject) denied += 1;
            return reject;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (refuses(path)) return error.AccessDenied;
            var file = try t.io.vtable.dirOpenFile(userdata, dir, path, opts);
            // This counting decorator must preserve the verified native
            // Windows 0.16 Threaded mode on held no-follow fixture reads.
            const target = @import("builtin");
            if (comptime target.os.tag == .windows and std.mem.eql(u8, target.zig_version_string, "0.16.0")) {
                const native = Io.Threaded.global_single_threaded.io().vtable;
                const leaf = std.fs.path.basename(path);
                if ((std.mem.eql(u8, leaf, "package.json") or std.mem.eql(u8, leaf, "migration-first.md") or
                    std.mem.eql(u8, leaf, "migration-second.md")) and
                    opts.mode == .read_only and !opts.allow_directory and !opts.follow_symlinks and
                    t.io.vtable.dirOpenFile == native.dirOpenFile and t.io.vtable.fileReadPositional == native.fileReadPositional)
                    file.flags.nonblocking = true;
            }
            return file;
        }
    };

    try Fixture.write(tmp.dir, cwd_root ++ "/package.json", "{\"name\":\"cwd-migration-fixture\",\"pi\":{\"prompts\":[\"" ++ first ++ "\",\"" ++ second ++ "\"]}}");
    try Fixture.write(tmp.dir, cwd_root ++ "/" ++ first, "CWD fictional first.");
    try Fixture.write(tmp.dir, cwd_root ++ "/" ++ second, "CWD fictional second.");
    try Fixture.write(tmp.dir, held_root ++ "/package.json", "Wrong registration must not be probed.");
    try Fixture.write(tmp.dir, unknown_root ++ "/package.json", "Unregistered and must not be probed.");
    try tmp.dir.createDirPath(plain, "profile");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const cwd_path = try tmp.dir.realPathFileAlloc(plain, cwd_root, a);
    const held_path = try tmp.dir.realPathFileAlloc(plain, held_root, a);
    const prompt_parent = try tmp.dir.realPathFileAlloc(plain, cwd_root ++ "/prompts", a);
    const cwd_row: packages.Package = .{ .name = "cwd-migration-fixture", .path = cwd_path };
    const held_row: packages.Package = .{ .name = "held-migration-fixture", .path = held_path };
    const cwd_registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{cwd_row}, .{ .emit_null_optional_fields = false });
    const wrong_registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{held_row}, .{ .emit_null_optional_fields = false });
    const both_registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{ cwd_row, held_row }, .{ .emit_null_optional_fields = false });
    try Fixture.write(tmp.dir, registry_path, cwd_registry);

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const opts: resources.Options = .{
        .trusted = true,
        .project_package_member_filters = true,
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "fictional held migration scope",
    };
    Probe.reset(false);
    defer Probe.reset(false);
    const parent = "../vendor/migration-bundle";
    const plain_entry = try Fixture.plainSource(a, parent);
    const plain_bytes = try Fixture.policy(a, tmp.dir, &.{plain_entry});
    {
        var plain_snap = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
        defer plain_snap.deinit();
        try t.expectEqual(@as(usize, 2), plain_snap.commands.len);
        for (plain_snap.commands) |command| try t.expectEqualStrings(cwd_row.name, command.sourceInfo.source);
        try t.expectEqualStrings(plain_bytes, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    }
    const typed_entry = try Fixture.typed(a, parent, first);
    const typed_bytes = try Fixture.policy(a, tmp.dir, &.{typed_entry});
    var snap = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
    defer snap.deinit();
    try Fixture.check(a, &snap, "migration-first", "CWD fictional first.", prompt_parent);
    try t.expectEqualStrings(typed_bytes, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));

    var owned_system: ?[]u8 = try snap.systemPrompt(gpa, null);
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snap.context_prompt);
    defer if (owned_context) |bytes| gpa.free(bytes);
    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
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
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };
    _ = try Fixture.policy(a, tmp.dir, &.{plain_entry});
    gpa.free(try applyReload(&live));
    try t.expectEqual(@as(usize, 2), snap.commands.len);
    const selected = try Fixture.policy(a, tmp.dir, &.{try Fixture.typed(a, parent, second)});
    gpa.free(try applyReload(&live));
    try Fixture.check(a, &snap, "migration-second", "CWD fictional second.", prompt_parent);
    try t.expectEqualStrings(selected, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    const last = .{ .commands = snap.commands.ptr, .system = cfg.system_prompt.ptr, .context = cfg.context_prompt.ptr };
    Probe.reset(true);

    // Neither a matching name beneath .pi nor a second registration may
    // turn the explicit parent alias into a fallback to another root.
    try Fixture.write(tmp.dir, registry_path, wrong_registry);
    try t.expectError(error.UnregisteredProjectPackageMemberSource, applyReload(&live));
    try t.expectEqual(@as(usize, 0), Probe.denied);
    try t.expect(snap.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context);
    try Fixture.write(tmp.dir, registry_path, both_registry);
    _ = try Fixture.policy(a, tmp.dir, &.{try Fixture.typed(a, "./vendor/migration-bundle", first)});
    try t.expectError(error.AmbiguousProjectPackageMemberSource, applyReload(&live));
    try t.expectEqual(@as(usize, 0), Probe.denied);
    try t.expect(snap.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context);
    try Fixture.write(tmp.dir, registry_path, cwd_registry);
    const exact = try std.fmt.allocPrint(a, "path:{s}", .{cwd_path});
    const negatives = [_]struct { entries: []const []const u8, failure: anyerror }{
        .{ .entries = &.{try Fixture.typed(a, "../vendor/unregistered-migration", first)}, .failure = error.UnregisteredProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.plainSource(a, "../vendor/unregistered-migration")}, .failure = error.UnregisteredProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.typed(a, "../../vendor/migration-bundle", first)}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.plainSource(a, "../vendor/../migration-bundle")}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{ typed_entry, try Fixture.typed(a, "./vendor/migration-bundle", first) }, .failure = error.DuplicateProjectPackageMemberSource },
        .{ .entries = &.{ plain_entry, try Fixture.typed(a, exact, first) }, .failure = error.DuplicateProjectPackageMemberSource },
        .{ .entries = &.{ typed_entry, try Fixture.plainSource(a, cwd_path) }, .failure = error.DuplicateProjectPackageMemberSource },
    };
    for (negatives) |negative| {
        const bytes = try Fixture.policy(a, tmp.dir, negative.entries);
        try t.expectError(negative.failure, applyReload(&live));
        try t.expectEqual(@as(usize, 0), Probe.denied);
        try t.expect(snap.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context);
        try Fixture.check(a, &snap, "migration-second", "CWD fictional second.", prompt_parent);
        try t.expectEqualStrings(bytes, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
        try t.expectEqualStrings(cwd_registry, try tmp.dir.readFileAlloc(plain, registry_path, a, .limited(4096)));
    }

    Probe.reset(false);
    try Fixture.write(tmp.dir, cwd_root ++ "/" ++ first, "Recovered CWD fictional first.");
    const recovered = try Fixture.policy(a, tmp.dir, &.{typed_entry});
    gpa.free(try applyReload(&live));
    try Fixture.check(a, &snap, "migration-first", "Recovered CWD fictional first.", prompt_parent);
    try t.expectEqualStrings(recovered, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    try t.expectEqualStrings(cwd_registry, try tmp.dir.readFileAlloc(plain, registry_path, a, .limited(4096)));

    var untrusted_opts = opts;
    untrusted_opts.trusted = false;
    Probe.reset(true);
    var untrusted = try resources.Snapshot.load(gpa, io, cwd, profile, untrusted_opts);
    defer untrusted.deinit();
    try t.expectEqual(@as(usize, 0), untrusted.commands.len);
    try t.expectEqual(@as(usize, 0), Probe.denied);
    var control_opts = opts;
    control_opts.project_package_member_filters = false;
    Probe.reset(false);
    var control = try resources.Snapshot.load(gpa, io, cwd, profile, control_opts);
    defer control.deinit();
    try t.expectEqual(@as(usize, 2), control.commands.len);
    try t.expectEqualStrings(recovered, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
}

test "bare held package component refuses CWD fallback and preserves exact startup and reload" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = @import("packages.zig");
    const source = "single-bundle";
    const held_root = "work/.pi/" ++ source;
    const cwd_root = "work/" ++ source;
    const display_root = "work/.pi/display-other";
    const unknown_root = "work/.pi/unregistered-single";
    const first = "prompts/single-first.md";
    const second = "prompts/single-second.md";
    const registry_path = "work/.pi/packages.json";
    const settings_path = "work/.pi/settings.json";

    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
            try dir.createDirPath(t.io, std.fs.path.dirname(path) orelse return error.TestUnexpectedResult);
            try dir.writeFile(t.io, .{ .sub_path = path, .data = bytes });
        }

        fn typed(alloc: std.mem.Allocator, selected: []const u8, member: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{
                .source = selected,
                .skills = [_][]const u8{},
                .prompts = [_][]const u8{member},
            }, .{});
        }

        fn plainSource(alloc: std.mem.Allocator, selected: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, selected, .{});
        }

        fn policy(alloc: std.mem.Allocator, dir: Io.Dir, entries: []const []const u8) ![]const u8 {
            const contents = try std.mem.join(alloc, ",", entries);
            const raw = try std.fmt.allocPrint(alloc, "{{\"packages\":[{s}]}}", .{contents});
            try write(dir, settings_path, raw);
            return raw;
        }

        fn check(alloc: std.mem.Allocator, snap: *const resources.Snapshot, command: []const u8, body: []const u8, parent: []const u8) !void {
            try t.expectEqual(@as(usize, 1), snap.commands.len);
            try t.expectEqualStrings(command, snap.commands[0].name);
            try t.expectEqualStrings("held-single-fixture", snap.commands[0].sourceInfo.source);
            try t.expectEqualStrings("project", snap.commands[0].sourceInfo.scope);
            try t.expectEqualStrings(parent, std.fs.path.dirname(snap.commands[0].sourceInfo.path) orelse return error.TestUnexpectedResult);
            const slash = try std.fmt.allocPrint(alloc, "/{s}", .{command});
            const actual = (try snap.expand(alloc, slash, "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings(body, actual);
        }
    };

    const Probe = struct {
        threadlocal var block_packages = false;
        threadlocal var denied: usize = 0;

        fn reset(block_all: bool) void {
            block_packages = block_all;
            denied = 0;
        }

        fn refuses(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            const reject = std.mem.eql(u8, leaf, "unregistered-single") or std.mem.eql(u8, leaf, "display-other") or
                (block_packages and (std.mem.eql(u8, leaf, source) or std.mem.eql(u8, leaf, "vendor") or std.mem.eql(u8, leaf, "package.json") or
                    std.mem.eql(u8, leaf, "single-first.md") or std.mem.eql(u8, leaf, "single-second.md")));
            if (reject) denied += 1;
            return reject;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (refuses(path)) return error.AccessDenied;
            var file = try t.io.vtable.dirOpenFile(userdata, dir, path, opts);
            const target = @import("builtin");
            if (comptime target.os.tag == .windows and std.mem.eql(u8, target.zig_version_string, "0.16.0")) {
                const native = Io.Threaded.global_single_threaded.io().vtable;
                const leaf = std.fs.path.basename(path);
                if ((std.mem.eql(u8, leaf, "package.json") or std.mem.eql(u8, leaf, "single-first.md") or
                    std.mem.eql(u8, leaf, "single-second.md")) and
                    opts.mode == .read_only and !opts.allow_directory and !opts.follow_symlinks and
                    t.io.vtable.dirOpenFile == native.dirOpenFile and t.io.vtable.fileReadPositional == native.fileReadPositional)
                    file.flags.nonblocking = true;
            }
            return file;
        }
    };

    try Fixture.write(tmp.dir, held_root ++ "/package.json", "{\"name\":\"held-single-fixture\",\"pi\":{\"prompts\":[\"" ++ first ++ "\",\"" ++ second ++ "\"]}}");
    try Fixture.write(tmp.dir, held_root ++ "/" ++ first, "Held fictional first.");
    try Fixture.write(tmp.dir, held_root ++ "/" ++ second, "Held fictional second.");
    try Fixture.write(tmp.dir, cwd_root ++ "/package.json", "CWD fallback must not be probed.");
    try Fixture.write(tmp.dir, display_root ++ "/package.json", "Display-name match must not be probed.");
    try Fixture.write(tmp.dir, unknown_root ++ "/package.json", "Unregistered and must not be probed.");
    try tmp.dir.createDirPath(plain, "profile");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const held_path = try tmp.dir.realPathFileAlloc(plain, held_root, a);
    const cwd_path = try tmp.dir.realPathFileAlloc(plain, cwd_root, a);
    const display_path = try tmp.dir.realPathFileAlloc(plain, display_root, a);
    const prompt_parent = try tmp.dir.realPathFileAlloc(plain, held_root ++ "/prompts", a);
    const row: packages.Package = .{ .name = "held-single-fixture", .path = held_path };
    const cwd_row: packages.Package = .{ .name = "cwd-single-fixture", .path = cwd_path };
    const display_row: packages.Package = .{ .name = source, .path = display_path };
    const registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{row}, .{ .emit_null_optional_fields = false });
    const cwd_registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{cwd_row}, .{ .emit_null_optional_fields = false });
    const display_registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{display_row}, .{ .emit_null_optional_fields = false });
    const both_registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{ row, cwd_row }, .{ .emit_null_optional_fields = false });
    try Fixture.write(tmp.dir, registry_path, registry);

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const opts: resources.Options = .{
        .trusted = true,
        .project_package_member_filters = true,
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "fictional held single component",
    };
    Probe.reset(false);
    defer Probe.reset(false);
    const plain_entry = try Fixture.plainSource(a, source);
    const plain_bytes = try Fixture.policy(a, tmp.dir, &.{plain_entry});
    {
        var plain_snap = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
        defer plain_snap.deinit();
        try t.expectEqual(@as(usize, 2), plain_snap.commands.len);
        for (plain_snap.commands) |command| try t.expectEqualStrings(row.name, command.sourceInfo.source);
        try t.expectEqualStrings(plain_bytes, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    }
    const typed_entry = try Fixture.typed(a, source, first);
    const typed_bytes = try Fixture.policy(a, tmp.dir, &.{typed_entry});
    var snap = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
    defer snap.deinit();
    try Fixture.check(a, &snap, "single-first", "Held fictional first.", prompt_parent);
    try t.expectEqualStrings(typed_bytes, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));

    var owned_system: ?[]u8 = try snap.systemPrompt(gpa, null);
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snap.context_prompt);
    defer if (owned_context) |bytes| gpa.free(bytes);
    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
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
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };
    _ = try Fixture.policy(a, tmp.dir, &.{plain_entry});
    gpa.free(try applyReload(&live));
    try t.expectEqual(@as(usize, 2), snap.commands.len);
    const selected = try Fixture.policy(a, tmp.dir, &.{try Fixture.typed(a, source, second)});
    gpa.free(try applyReload(&live));
    try Fixture.check(a, &snap, "single-second", "Held fictional second.", prompt_parent);
    try t.expectEqualStrings(selected, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    const last = .{ .commands = snap.commands.ptr, .system = cfg.system_prompt.ptr, .context = cfg.context_prompt.ptr };
    Probe.reset(true);

    // Neither a legacy CWD registration nor a matching display name can
    // replace the exact .pi row. If both roots are admitted, preserve the
    // original marked relative alias ambiguity refusal.
    for ([_][]const u8{ cwd_registry, display_registry }) |wrong| {
        try Fixture.write(tmp.dir, registry_path, wrong);
        try t.expectError(error.UnregisteredProjectPackageMemberSource, applyReload(&live));
        try t.expectEqual(@as(usize, 0), Probe.denied);
        try t.expect(snap.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context);
    }
    try Fixture.write(tmp.dir, registry_path, both_registry);
    _ = try Fixture.policy(a, tmp.dir, &.{try Fixture.typed(a, "./" ++ source, first)});
    try t.expectError(error.AmbiguousProjectPackageMemberSource, applyReload(&live));
    try t.expectEqual(@as(usize, 0), Probe.denied);
    try t.expect(snap.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context);
    try Fixture.write(tmp.dir, registry_path, registry);
    const exact = try std.fmt.allocPrint(a, "path:{s}", .{held_path});
    const negatives = [_]struct { entries: []const []const u8, failure: anyerror }{
        .{ .entries = &.{try Fixture.typed(a, "unregistered-single", first)}, .failure = error.UnregisteredProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.plainSource(a, "unregistered-single")}, .failure = error.UnregisteredProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.typed(a, ".hidden", first)}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.typed(a, "NUL.md", first)}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{ typed_entry, try Fixture.typed(a, "./" ++ source, first) }, .failure = error.DuplicateProjectPackageMemberSource },
        .{ .entries = &.{ plain_entry, try Fixture.typed(a, exact, first) }, .failure = error.DuplicateProjectPackageMemberSource },
        .{ .entries = &.{ typed_entry, try Fixture.plainSource(a, held_path) }, .failure = error.DuplicateProjectPackageMemberSource },
    };
    for (negatives) |negative| {
        const bytes = try Fixture.policy(a, tmp.dir, negative.entries);
        try t.expectError(negative.failure, applyReload(&live));
        try t.expectEqual(@as(usize, 0), Probe.denied);
        try t.expect(snap.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context);
        try Fixture.check(a, &snap, "single-second", "Held fictional second.", prompt_parent);
        try t.expectEqualStrings(bytes, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
        try t.expectEqualStrings(registry, try tmp.dir.readFileAlloc(plain, registry_path, a, .limited(4096)));
    }
    Probe.reset(false);
    try Fixture.write(tmp.dir, held_root ++ "/" ++ first, "Recovered held fictional first.");
    const recovered = try Fixture.policy(a, tmp.dir, &.{typed_entry});
    gpa.free(try applyReload(&live));
    try Fixture.check(a, &snap, "single-first", "Recovered held fictional first.", prompt_parent);
    try t.expectEqualStrings(recovered, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    try t.expectEqualStrings(registry, try tmp.dir.readFileAlloc(plain, registry_path, a, .limited(4096)));

    var untrusted_opts = opts;
    untrusted_opts.trusted = false;
    Probe.reset(true);
    var untrusted = try resources.Snapshot.load(gpa, io, cwd, profile, untrusted_opts);
    defer untrusted.deinit();
    try t.expectEqual(@as(usize, 0), untrusted.commands.len);
    try t.expectEqual(@as(usize, 0), Probe.denied);
    Probe.reset(false);
    var control_opts = opts;
    control_opts.project_package_member_filters = false;
    var control = try resources.Snapshot.load(gpa, io, cwd, profile, control_opts);
    defer control.deinit();
    try t.expectEqual(@as(usize, 2), control.commands.len);
    try t.expectEqualStrings(recovered, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));

    // Follow-on: Windows native unmarked nested child is the same exact
    // settings-base identity, never the earlier CWD compatibility fallback.
    // Keep the preceding single-component witnesses intact.
    const windows = @import("builtin").os.tag == .windows;
    const nested_held_root = "work/.pi/vendor/" ++ source;
    const nested_cwd_root = "work/vendor/" ++ source;
    try Fixture.write(tmp.dir, nested_held_root ++ "/package.json", "{\"name\":\"held-single-fixture\",\"pi\":{\"prompts\":[\"" ++ first ++ "\",\"" ++ second ++ "\"]}}");
    try Fixture.write(tmp.dir, nested_held_root ++ "/" ++ first, "Nested held first.");
    try Fixture.write(tmp.dir, nested_held_root ++ "/" ++ second, "Nested held second.");
    try Fixture.write(tmp.dir, nested_cwd_root ++ "/package.json", "Nested CWD fallback must not be probed.");
    try Fixture.write(tmp.dir, "work/.pi/vendor/unregistered-single/package.json", "Existing nested unknown root must not be probed.");
    const nested_held_path = try tmp.dir.realPathFileAlloc(plain, nested_held_root, a);
    const nested_cwd_path = try tmp.dir.realPathFileAlloc(plain, nested_cwd_root, a);
    const nested_prompt_parent = try tmp.dir.realPathFileAlloc(plain, nested_held_root ++ "/prompts", a);
    const nested_row: packages.Package = .{ .name = "held-single-fixture", .path = nested_held_path };
    const nested_cwd_row: packages.Package = .{ .name = "cwd-nested-fixture", .path = nested_cwd_path, .skills_enabled = false, .prompts_enabled = false };
    const nested_registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{nested_row}, .{ .emit_null_optional_fields = false });
    const nested_cwd_registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{nested_cwd_row}, .{ .emit_null_optional_fields = false });
    const nested_both_registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{ nested_row, nested_cwd_row }, .{ .emit_null_optional_fields = false });
    try Fixture.write(tmp.dir, registry_path, nested_registry);
    const native = "vendor\\" ++ source;
    const portable = "vendor/" ++ source;
    const active = if (windows) native else portable;
    if (comptime !windows) {
        Probe.reset(true);
        _ = try Fixture.policy(a, tmp.dir, &.{try Fixture.typed(a, native, first)});
        try t.expectError(error.UnsupportedProjectPackageMemberSource, resources.Snapshot.load(gpa, io, cwd, profile, opts));
        try t.expectEqual(@as(usize, 0), Probe.denied);
        _ = try Fixture.policy(a, tmp.dir, &.{try Fixture.plainSource(a, native)});
        try t.expectError(error.UnsupportedProjectPackageMemberSource, resources.Snapshot.load(gpa, io, cwd, profile, opts));
        try t.expectEqual(@as(usize, 0), Probe.denied);
    }

    const nested_plain_entry = try Fixture.plainSource(a, active);
    const nested_typed_entry = try Fixture.typed(a, active, first);
    Probe.reset(false);
    {
        const bytes = try Fixture.policy(a, tmp.dir, &.{nested_plain_entry});
        var nested_plain = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
        defer nested_plain.deinit();
        try t.expectEqual(@as(usize, 2), nested_plain.commands.len);
        for (nested_plain.commands) |command| try t.expectEqualStrings(nested_row.name, command.sourceInfo.source);
        try t.expectEqualStrings(bytes, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    }
    {
        const bytes = try Fixture.policy(a, tmp.dir, &.{nested_typed_entry});
        var nested_start = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
        defer nested_start.deinit();
        try Fixture.check(a, &nested_start, "single-first", "Nested held first.", nested_prompt_parent);
        try t.expectEqualStrings(bytes, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    }
    gpa.free(try applyReload(&live));
    try Fixture.check(a, &snap, "single-first", "Nested held first.", nested_prompt_parent);
    _ = try Fixture.policy(a, tmp.dir, &.{nested_plain_entry});
    gpa.free(try applyReload(&live));
    try t.expectEqual(@as(usize, 2), snap.commands.len);
    const nested_selected = try Fixture.policy(a, tmp.dir, &.{try Fixture.typed(a, active, second)});
    gpa.free(try applyReload(&live));
    try Fixture.check(a, &snap, "single-second", "Nested held second.", nested_prompt_parent);
    try t.expectEqualStrings(nested_selected, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));

    if (comptime windows) {
        // Both rows are registered, but the CWD row is disabled. The new
        // native child selects the held row; the invalid CWD manifest is
        // not made eligible by that setting.
        try Fixture.write(tmp.dir, registry_path, nested_both_registry);
        gpa.free(try applyReload(&live));
        try Fixture.check(a, &snap, "single-second", "Nested held second.", nested_prompt_parent);
    }
    const nested_last = .{ .commands = snap.commands.ptr, .system = cfg.system_prompt.ptr, .context = cfg.context_prompt.ptr };
    Probe.reset(true);
    try Fixture.write(tmp.dir, registry_path, nested_cwd_registry);
    _ = try Fixture.policy(a, tmp.dir, &.{try Fixture.typed(a, native, first)});
    try t.expectError(if (windows) error.UnregisteredProjectPackageMemberSource else error.UnsupportedProjectPackageMemberSource, applyReload(&live));
    try t.expectEqual(@as(usize, 0), Probe.denied);
    try t.expect(snap.commands.ptr == nested_last.commands and cfg.system_prompt.ptr == nested_last.system and cfg.context_prompt.ptr == nested_last.context);
    try Fixture.write(tmp.dir, registry_path, nested_both_registry);
    for ([_][]const u8{ portable, "./" ++ portable }) |old_spelling| {
        _ = try Fixture.policy(a, tmp.dir, &.{try Fixture.typed(a, old_spelling, first)});
        try t.expectError(error.AmbiguousProjectPackageMemberSource, applyReload(&live));
        try t.expectEqual(@as(usize, 0), Probe.denied);
        try t.expect(snap.commands.ptr == nested_last.commands and cfg.system_prompt.ptr == nested_last.system and cfg.context_prompt.ptr == nested_last.context);
    }
    try Fixture.write(tmp.dir, registry_path, nested_registry);
    const nested_unknown = if (windows) "vendor\\unregistered-single" else "vendor/unregistered-single";
    const nested_negatives = [_]struct { entries: []const []const u8, failure: anyerror }{
        .{ .entries = &.{try Fixture.typed(a, nested_unknown, first)}, .failure = error.UnregisteredProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.plainSource(a, nested_unknown)}, .failure = error.UnregisteredProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.typed(a, "vendor\\single-bundle/other", first)}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.typed(a, "vendor/single-bundle\\other", first)}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.typed(a, "vendor\\..\\single-bundle", first)}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.typed(a, ".\\vendor\\single-bundle", first)}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{ nested_typed_entry, try Fixture.plainSource(a, nested_held_path) }, .failure = error.DuplicateProjectPackageMemberSource },
        .{ .entries = &.{ try Fixture.typed(a, native, first), try Fixture.typed(a, portable, first) }, .failure = if (windows) error.DuplicateProjectPackageMemberSource else error.UnsupportedProjectPackageMemberSource },
    };
    for (nested_negatives) |negative| {
        const bytes = try Fixture.policy(a, tmp.dir, negative.entries);
        try t.expectError(negative.failure, applyReload(&live));
        try t.expectEqual(@as(usize, 0), Probe.denied);
        try t.expect(snap.commands.ptr == nested_last.commands and cfg.system_prompt.ptr == nested_last.system and cfg.context_prompt.ptr == nested_last.context);
        try Fixture.check(a, &snap, "single-second", "Nested held second.", nested_prompt_parent);
        try t.expectEqualStrings(bytes, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    }
    try t.expectEqualStrings(nested_registry, try tmp.dir.readFileAlloc(plain, registry_path, a, .limited(4096)));
    Probe.reset(false);
    try Fixture.write(tmp.dir, nested_held_root ++ "/" ++ first, "Recovered nested held first.");
    const nested_recovered = try Fixture.policy(a, tmp.dir, &.{nested_typed_entry});
    gpa.free(try applyReload(&live));
    try Fixture.check(a, &snap, "single-first", "Recovered nested held first.", nested_prompt_parent);
    try t.expectEqualStrings(nested_recovered, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    try t.expectEqualStrings(nested_registry, try tmp.dir.readFileAlloc(plain, registry_path, a, .limited(4096)));
    Probe.reset(true);
    var nested_untrusted = try resources.Snapshot.load(gpa, io, cwd, profile, untrusted_opts);
    defer nested_untrusted.deinit();
    try t.expectEqual(@as(usize, 0), nested_untrusted.commands.len);
    try t.expectEqual(@as(usize, 0), Probe.denied);
}

test "native Windows single parent package migration preserves held CWD startup and rollback" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = @import("packages.zig");
    const windows = @import("builtin").os.tag == .windows;
    const package = "project-local-pkg";
    const cwd_root = "work/" ++ package;
    const held_root = "work/.pi/" ++ package;
    const first = "prompts/native-parent-first.md";
    const second = "prompts/native-parent-second.md";
    const registry_path = "work/.pi/packages.json";
    const settings_path = "work/.pi/settings.json";
    const native_source = "..\\" ++ package;
    const portable_source = "../" ++ package;
    const active_source = if (windows) native_source else portable_source;
    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
            try dir.createDirPath(t.io, std.fs.path.dirname(path) orelse return error.TestUnexpectedResult);
            try dir.writeFile(t.io, .{ .sub_path = path, .data = bytes });
        }

        fn typed(alloc: std.mem.Allocator, selected: []const u8, member: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{
                .source = selected,
                .skills = [_][]const u8{},
                .prompts = [_][]const u8{member},
            }, .{});
        }

        fn plainSource(alloc: std.mem.Allocator, selected: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, selected, .{});
        }

        fn policy(alloc: std.mem.Allocator, dir: Io.Dir, entries: []const []const u8) ![]const u8 {
            const contents = try std.mem.join(alloc, ",", entries);
            const raw = try std.fmt.allocPrint(alloc, "{{\"packages\":[{s}]}}", .{contents});
            try write(dir, settings_path, raw);
            return raw;
        }

        fn check(alloc: std.mem.Allocator, snap: *const resources.Snapshot, name: []const u8, body: []const u8, parent: []const u8) !void {
            try t.expectEqual(@as(usize, 1), snap.commands.len);
            try t.expectEqualStrings(name, snap.commands[0].name);
            try t.expectEqualStrings("native-parent-fixture", snap.commands[0].sourceInfo.source);
            try t.expectEqualStrings("project", snap.commands[0].sourceInfo.scope);
            try t.expectEqualStrings(parent, std.fs.path.dirname(snap.commands[0].sourceInfo.path) orelse return error.TestUnexpectedResult);
            const slash = try std.fmt.allocPrint(alloc, "/{s}", .{name});
            const selected = (try snap.expand(alloc, slash, "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings(body, selected);
        }
    };
    const Probe = struct {
        threadlocal var block_packages = false;
        threadlocal var denied: usize = 0;

        fn reset(block_all: bool) void {
            block_packages = block_all;
            denied = 0;
        }

        fn refuses(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            const reject = std.mem.eql(u8, leaf, "unknown-local-pkg") or (block_packages and
                (std.mem.eql(u8, leaf, package) or std.mem.eql(u8, leaf, "vendor") or
                    std.mem.eql(u8, leaf, "package.json") or std.mem.eql(u8, leaf, "native-parent-first.md") or
                    std.mem.eql(u8, leaf, "native-parent-second.md")));
            if (reject) denied += 1;
            return reject;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (refuses(path)) return error.AccessDenied;
            var file = try t.io.vtable.dirOpenFile(userdata, dir, path, opts);
            const target = @import("builtin");
            if (comptime target.os.tag == .windows and std.mem.eql(u8, target.zig_version_string, "0.16.0")) {
                const native = Io.Threaded.global_single_threaded.io().vtable;
                const leaf = std.fs.path.basename(path);
                if ((std.mem.eql(u8, leaf, "package.json") or std.mem.eql(u8, leaf, "native-parent-first.md") or
                    std.mem.eql(u8, leaf, "native-parent-second.md")) and
                    opts.mode == .read_only and !opts.allow_directory and !opts.follow_symlinks and
                    t.io.vtable.dirOpenFile == native.dirOpenFile and t.io.vtable.fileReadPositional == native.fileReadPositional)
                    file.flags.nonblocking = true;
            }
            return file;
        }
    };

    try Fixture.write(tmp.dir, cwd_root ++ "/package.json", "{\"name\":\"native-parent-fixture\",\"pi\":{\"prompts\":[\"" ++ first ++ "\",\"" ++ second ++ "\"]}}");
    try Fixture.write(tmp.dir, cwd_root ++ "/" ++ first, "Native parent fictional first.");
    try Fixture.write(tmp.dir, cwd_root ++ "/" ++ second, "Native parent fictional second.");
    try Fixture.write(tmp.dir, held_root ++ "/package.json", "Nonmatching held root must not be probed.");
    try Fixture.write(tmp.dir, "work/unknown-local-pkg/package.json", "Existing unregistered root must not be probed.");
    try tmp.dir.createDirPath(plain, "profile");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const cwd_path = try tmp.dir.realPathFileAlloc(plain, cwd_root, a);
    const held_path = try tmp.dir.realPathFileAlloc(plain, held_root, a);
    const prompt_parent = try tmp.dir.realPathFileAlloc(plain, cwd_root ++ "/prompts", a);
    const cwd_row: packages.Package = .{ .name = "native-parent-fixture", .path = cwd_path };
    const held_row: packages.Package = .{ .name = "wrong-parent-fixture", .path = held_path };
    const registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{cwd_row}, .{ .emit_null_optional_fields = false });
    const wrong_registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{held_row}, .{ .emit_null_optional_fields = false });
    try Fixture.write(tmp.dir, registry_path, registry);

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const opts: resources.Options = .{
        .trusted = true,
        .project_package_member_filters = true,
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "fictional native parent migration",
    };
    Probe.reset(false);
    defer Probe.reset(false);
    if (comptime !windows) {
        // Actual non-Windows startup, not a skipped positive test.
        Probe.reset(true);
        _ = try Fixture.policy(a, tmp.dir, &.{try Fixture.typed(a, native_source, first)});
        try t.expectError(error.UnsupportedProjectPackageMemberSource, resources.Snapshot.load(gpa, io, cwd, profile, opts));
        try t.expectEqual(@as(usize, 0), Probe.denied);
        _ = try Fixture.policy(a, tmp.dir, &.{try Fixture.plainSource(a, native_source)});
        try t.expectError(error.UnsupportedProjectPackageMemberSource, resources.Snapshot.load(gpa, io, cwd, profile, opts));
        try t.expectEqual(@as(usize, 0), Probe.denied);
        Probe.reset(false);
    }
    const plain_entry = try Fixture.plainSource(a, active_source);
    const plain_bytes = try Fixture.policy(a, tmp.dir, &.{plain_entry});
    {
        var plain_snap = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
        defer plain_snap.deinit();
        try t.expectEqual(@as(usize, 2), plain_snap.commands.len);
        for (plain_snap.commands) |command| try t.expectEqualStrings(cwd_row.name, command.sourceInfo.source);
        try t.expectEqualStrings(plain_bytes, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    }
    const typed_entry = try Fixture.typed(a, active_source, first);
    const typed_bytes = try Fixture.policy(a, tmp.dir, &.{typed_entry});
    var snap = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
    defer snap.deinit();
    try Fixture.check(a, &snap, "native-parent-first", "Native parent fictional first.", prompt_parent);
    try t.expectEqualStrings(typed_bytes, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));

    var owned_system: ?[]u8 = try snap.systemPrompt(gpa, null);
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snap.context_prompt);
    defer if (owned_context) |bytes| gpa.free(bytes);
    var cfg = agent_loop.AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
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
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };
    _ = try Fixture.policy(a, tmp.dir, &.{plain_entry});
    gpa.free(try applyReload(&live));
    try t.expectEqual(@as(usize, 2), snap.commands.len);
    const selected = try Fixture.policy(a, tmp.dir, &.{try Fixture.typed(a, active_source, second)});
    gpa.free(try applyReload(&live));
    try Fixture.check(a, &snap, "native-parent-second", "Native parent fictional second.", prompt_parent);
    try t.expectEqualStrings(selected, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    const last = .{ .commands = snap.commands.ptr, .system = cfg.system_prompt.ptr, .context = cfg.context_prompt.ptr };
    Probe.reset(true);
    try Fixture.write(tmp.dir, registry_path, wrong_registry);
    try t.expectError(error.UnregisteredProjectPackageMemberSource, applyReload(&live));
    try t.expectEqual(@as(usize, 0), Probe.denied);
    try t.expect(snap.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context);
    try Fixture.write(tmp.dir, registry_path, registry);
    const unknown = if (windows) "..\\unknown-local-pkg" else "../unknown-local-pkg";
    const negatives = [_]struct { entries: []const []const u8, failure: anyerror }{
        .{ .entries = &.{try Fixture.typed(a, unknown, first)}, .failure = error.UnregisteredProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.plainSource(a, unknown)}, .failure = error.UnregisteredProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.typed(a, "..\\vendor/pkg", first)}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.typed(a, "..\\vendor\\pkg", first)}, .failure = if (windows) error.UnregisteredProjectPackageMemberSource else error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.typed(a, "..\\..\\project-local-pkg", first)}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.typed(a, "../vendor\\pkg", first)}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{ typed_entry, try Fixture.plainSource(a, cwd_path) }, .failure = error.DuplicateProjectPackageMemberSource },
        .{ .entries = &.{ try Fixture.typed(a, native_source, first), try Fixture.typed(a, portable_source, first) }, .failure = if (windows) error.DuplicateProjectPackageMemberSource else error.UnsupportedProjectPackageMemberSource },
    };
    for (negatives) |negative| {
        const bytes = try Fixture.policy(a, tmp.dir, negative.entries);
        try t.expectError(negative.failure, applyReload(&live));
        try t.expectEqual(@as(usize, 0), Probe.denied);
        try t.expect(snap.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context);
        try Fixture.check(a, &snap, "native-parent-second", "Native parent fictional second.", prompt_parent);
        try t.expectEqualStrings(bytes, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    }
    try t.expectEqualStrings(registry, try tmp.dir.readFileAlloc(plain, registry_path, a, .limited(4096)));
    Probe.reset(false);
    try Fixture.write(tmp.dir, cwd_root ++ "/" ++ first, "Recovered native parent.");
    const recovered = try Fixture.policy(a, tmp.dir, &.{typed_entry});
    gpa.free(try applyReload(&live));
    try Fixture.check(a, &snap, "native-parent-first", "Recovered native parent.", prompt_parent);
    try t.expectEqualStrings(recovered, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    try t.expectEqualStrings(registry, try tmp.dir.readFileAlloc(plain, registry_path, a, .limited(4096)));
    var untrusted_opts = opts;
    untrusted_opts.trusted = false;
    Probe.reset(true);
    var untrusted = try resources.Snapshot.load(gpa, io, cwd, profile, untrusted_opts);
    defer untrusted.deinit();
    try t.expectEqual(@as(usize, 0), untrusted.commands.len);
    try t.expectEqual(@as(usize, 0), Probe.denied);

    // The approved follow-on uses the same native parent syntax with a
    // validated nested tail. Retain all single-component witnesses above.
    const nested_cwd_root = "work/vendor/" ++ package;
    const nested_held_root = "work/.pi/vendor/" ++ package;
    try Fixture.write(tmp.dir, nested_cwd_root ++ "/package.json", "{\"name\":\"native-parent-fixture\",\"pi\":{\"prompts\":[\"" ++ first ++ "\",\"" ++ second ++ "\"]}}");
    try Fixture.write(tmp.dir, nested_cwd_root ++ "/" ++ first, "Nested native parent first.");
    try Fixture.write(tmp.dir, nested_cwd_root ++ "/" ++ second, "Nested native parent second.");
    try Fixture.write(tmp.dir, nested_held_root ++ "/package.json", "Nonmatching nested held root must not be probed.");
    try Fixture.write(tmp.dir, "work/vendor/unknown-local-pkg/package.json", "Existing nested unregistered root must not be probed.");
    const nested_path = try tmp.dir.realPathFileAlloc(plain, nested_cwd_root, a);
    const nested_held_path = try tmp.dir.realPathFileAlloc(plain, nested_held_root, a);
    const nested_prompt_parent = try tmp.dir.realPathFileAlloc(plain, nested_cwd_root ++ "/prompts", a);
    const nested_row: packages.Package = .{ .name = "native-parent-fixture", .path = nested_path };
    const nested_held_row: packages.Package = .{ .name = "wrong-nested-parent-fixture", .path = nested_held_path };
    const nested_registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{nested_row}, .{ .emit_null_optional_fields = false });
    const nested_wrong_registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{nested_held_row}, .{ .emit_null_optional_fields = false });
    try Fixture.write(tmp.dir, registry_path, nested_registry);
    const nested_native = "..\\vendor\\" ++ package;
    const nested_portable = "../vendor/" ++ package;
    const nested_active = if (windows) nested_native else nested_portable;
    if (comptime !windows) {
        Probe.reset(true);
        _ = try Fixture.policy(a, tmp.dir, &.{try Fixture.typed(a, nested_native, first)});
        try t.expectError(error.UnsupportedProjectPackageMemberSource, resources.Snapshot.load(gpa, io, cwd, profile, opts));
        try t.expectEqual(@as(usize, 0), Probe.denied);
        _ = try Fixture.policy(a, tmp.dir, &.{try Fixture.plainSource(a, nested_native)});
        try t.expectError(error.UnsupportedProjectPackageMemberSource, resources.Snapshot.load(gpa, io, cwd, profile, opts));
        try t.expectEqual(@as(usize, 0), Probe.denied);
    }
    const nested_plain_entry = try Fixture.plainSource(a, nested_active);
    const nested_typed_entry = try Fixture.typed(a, nested_active, first);
    Probe.reset(false);
    {
        const bytes = try Fixture.policy(a, tmp.dir, &.{nested_plain_entry});
        var nested_plain_snap = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
        defer nested_plain_snap.deinit();
        try t.expectEqual(@as(usize, 2), nested_plain_snap.commands.len);
        for (nested_plain_snap.commands) |command| try t.expectEqualStrings(nested_row.name, command.sourceInfo.source);
        try t.expectEqualStrings(bytes, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    }
    {
        const bytes = try Fixture.policy(a, tmp.dir, &.{nested_typed_entry});
        var nested_start = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
        defer nested_start.deinit();
        try Fixture.check(a, &nested_start, "native-parent-first", "Nested native parent first.", nested_prompt_parent);
        try t.expectEqualStrings(bytes, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    }
    gpa.free(try applyReload(&live));
    try Fixture.check(a, &snap, "native-parent-first", "Nested native parent first.", nested_prompt_parent);
    _ = try Fixture.policy(a, tmp.dir, &.{nested_plain_entry});
    gpa.free(try applyReload(&live));
    try t.expectEqual(@as(usize, 2), snap.commands.len);
    const nested_second = try Fixture.policy(a, tmp.dir, &.{try Fixture.typed(a, nested_active, second)});
    gpa.free(try applyReload(&live));
    try Fixture.check(a, &snap, "native-parent-second", "Nested native parent second.", nested_prompt_parent);
    try t.expectEqualStrings(nested_second, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    const nested_last = .{ .commands = snap.commands.ptr, .system = cfg.system_prompt.ptr, .context = cfg.context_prompt.ptr };
    Probe.reset(true);
    try Fixture.write(tmp.dir, registry_path, nested_wrong_registry);
    try t.expectError(error.UnregisteredProjectPackageMemberSource, applyReload(&live));
    try t.expectEqual(@as(usize, 0), Probe.denied);
    try t.expect(snap.commands.ptr == nested_last.commands and cfg.system_prompt.ptr == nested_last.system and cfg.context_prompt.ptr == nested_last.context);
    try Fixture.write(tmp.dir, registry_path, nested_registry);
    const nested_unknown = if (windows) "..\\vendor\\unknown-local-pkg" else "../vendor/unknown-local-pkg";
    const nested_negatives = [_]struct { entries: []const []const u8, failure: anyerror }{
        .{ .entries = &.{try Fixture.typed(a, nested_unknown, first)}, .failure = error.UnregisteredProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.plainSource(a, nested_unknown)}, .failure = error.UnregisteredProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.typed(a, "..\\vendor/project-local-pkg", first)}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.typed(a, "../vendor\\project-local-pkg", first)}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.typed(a, "..\\vendor\\..\\project-local-pkg", first)}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{try Fixture.typed(a, "..\\vendor\\\\project-local-pkg", first)}, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &.{ nested_typed_entry, try Fixture.plainSource(a, nested_path) }, .failure = error.DuplicateProjectPackageMemberSource },
        .{ .entries = &.{ try Fixture.typed(a, nested_native, first), try Fixture.typed(a, nested_portable, first) }, .failure = if (windows) error.DuplicateProjectPackageMemberSource else error.UnsupportedProjectPackageMemberSource },
    };
    for (nested_negatives) |negative| {
        const bytes = try Fixture.policy(a, tmp.dir, negative.entries);
        try t.expectError(negative.failure, applyReload(&live));
        try t.expectEqual(@as(usize, 0), Probe.denied);
        try t.expect(snap.commands.ptr == nested_last.commands and cfg.system_prompt.ptr == nested_last.system and cfg.context_prompt.ptr == nested_last.context);
        try Fixture.check(a, &snap, "native-parent-second", "Nested native parent second.", nested_prompt_parent);
        try t.expectEqualStrings(bytes, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    }
    try t.expectEqualStrings(nested_registry, try tmp.dir.readFileAlloc(plain, registry_path, a, .limited(4096)));
    Probe.reset(false);
    try Fixture.write(tmp.dir, nested_cwd_root ++ "/" ++ first, "Recovered nested parent.");
    const nested_recovered = try Fixture.policy(a, tmp.dir, &.{nested_typed_entry});
    gpa.free(try applyReload(&live));
    try Fixture.check(a, &snap, "native-parent-first", "Recovered nested parent.", nested_prompt_parent);
    try t.expectEqualStrings(nested_recovered, try tmp.dir.readFileAlloc(plain, settings_path, a, .limited(4096)));
    try t.expectEqualStrings(nested_registry, try tmp.dir.readFileAlloc(plain, registry_path, a, .limited(4096)));
    Probe.reset(true);
    var nested_untrusted = try resources.Snapshot.load(gpa, io, cwd, profile, untrusted_opts);
    defer nested_untrusted.deinit();
    try t.expectEqual(@as(usize, 0), nested_untrusted.commands.len);
    try t.expectEqual(@as(usize, 0), Probe.denied);
}
